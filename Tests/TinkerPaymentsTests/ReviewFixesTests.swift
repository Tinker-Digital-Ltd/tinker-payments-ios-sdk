import XCTest
@testable import TinkerPayments

final class ReviewFixesTests: XCTestCase {
    private var recorder: Recorder!
    private var transport: StubTransport!
    private var store: FakeStore!
    private let paymentID = "4ec953c1-887c-5859-9877-a4d023f920e3"
    private let checkout = decodeMethod(#"{"method":"checkout","name":"Pay online","fields":[],"completes":"redirect"}"#)

    override func setUp() {
        recorder = Recorder()
        transport = StubTransport(recorder: recorder)
        store = FakeStore(recorder: recorder)
        transport.stub("GET client/customer", fixture: "customer_pro")
        transport.stub("POST client/purchases", fixture: "customer_pro")
        transport.stub("POST client/purchases/restore", fixture: "customer_pro")
        transport.stub("POST client/payments", status: 201, fixture: "payment_redirect")
        transport.stub("GET client/offerings", fixture: "offerings")
        transport.stub("POST client/store_products", fixture: "store_products")
    }

    private func failure(_ status: Int, headers: [String: String] = [:]) -> StubResponse {
        .json(status, fixture("error_store_unavailable"), headers)
    }

    func testPollingKeepsGoingOnRateLimitAndServerErrors() async throws {
        transport.stubSequence("GET client/payments/\(paymentID)", [
            failure(503), failure(429, headers: ["Retry-After": "7"]), .json(200, fixture("payment_success"))
        ])
        let clock = FakeClock()
        let result = try await makeEngine(transport, store, tokens: InMemoryTokenStore("tok"), clock: clock)
            .pay(body: ["product_id": "p1"], method: checkout, details: .init())
        guard case .success = result else { return XCTFail("expected success, got \(result)") }
        XCTAssertEqual(clock.sleeps, [2.5, 7])
    }

    func testStartingAPaymentWaitsForRetryAfterBetweenOneAndThirtySeconds() async throws {
        transport.stubSequence("POST client/payments", [
            .json(202, fixture("error_store_unavailable"), ["Retry-After": "7"]), failure(503, headers: ["Retry-After": "0"]),
            failure(503, headers: ["Retry-After": "600"]), failure(503), .json(201, fixture("payment_success"))
        ])
        transport.stub("GET client/payments/\(paymentID)", fixture: "payment_success")
        let clock = FakeClock()
        _ = try await makeEngine(transport, store, tokens: InMemoryTokenStore("tok"), clock: clock)
            .pay(body: ["product_id": "p1"], method: checkout, details: .init())
        XCTAssertEqual(clock.sleeps.prefix(4), [7, 1, 30, 1])
    }

    func testPollingStillThrowsOnClientErrors() async throws {
        transport.stub("GET client/payments/\(paymentID)", .json(404, fixture("error_store_unavailable")))
        do {
            _ = try await makeEngine(transport, store, tokens: InMemoryTokenStore("tok")).pay(body: ["product_id": "p1"], method: checkout, details: .init())
            XCTFail("expected error")
        } catch TinkerError.api(_, _, let status, _, _) {
            XCTAssertEqual(status, 404)
        }
    }

    func testFailedPostIsRetriedInTheSameSessionThenFinished() async throws {
        let engine = makeEngine(transport, store)
        let package = try await loadPackage("monthly", engine: engine, transport: transport)
        transport.stubSequence("POST client/purchases", [failure(502), failure(502), .json(200, fixture("customer_pro"))])
        store.outcome = .purchased(store.transaction(jws: "late"))
        do { _ = try await engine.purchase(package); XCTFail("expected error") } catch TinkerError.api {}
        XCTAssertFalse(recorder.all.contains("finish late"))
        await eventually { recorder.all.contains("finish late") }
        XCTAssertEqual(transport.requests(to: "POST client/purchases").count, 3)
        let bodies = transport.requests(to: "POST client/purchases").map { transport.body(of: $0)["presented_offering_id"] as? String }
        XCTAssertEqual(bodies, ["default", "default", "default"])
    }

    func testRetriesBackOffAndGiveUp() async throws {
        transport.stub("POST client/purchases", failure(502))
        let clock = FakeClock()
        let engine = makeEngine(transport, store, clock: clock)
        await engine.start()
        store.emit(store.transaction(jws: "never"))
        await eventually { clock.sleeps.count == 3 }
        await eventually { transport.requests(to: "POST client/purchases").count == 4 }
        XCTAssertEqual(clock.sleeps, [5, 30, 300])
        XCTAssertFalse(recorder.all.contains("finish never"))
        await engine.stop()
    }

    func testLogOutStopsRetries() async throws {
        transport.stub("POST client/purchases", failure(502))
        let clock = FakeClock()
        clock.blocks = true
        let engine = makeEngine(transport, store, clock: clock)
        await engine.start()
        store.emit(store.transaction(jws: "kept"))
        await eventually { clock.sleeps.count == 1 }
        await engine.logOut()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(transport.requests(to: "POST client/purchases").count, 1)
        await engine.stop()
    }

    func testRestoreSyncsUnfinishedTransactions() async throws {
        store.unfinishedList = [store.transaction(jws: "pending-1"), store.transaction(verified: false, jws: "bad")]
        _ = try await makeEngine(transport, store).restorePurchases()
        XCTAssertEqual(transport.requests(to: "POST client/purchases").count, 1)
        XCTAssertEqual(transport.body(of: transport.requests(to: "POST client/purchases")[0])["signed_transaction"] as? String, "pending-1")
        XCTAssertTrue(recorder.all.contains("finish pending-1"))
        XCTAssertFalse(recorder.all.contains("finish bad"))
    }

    func testResponseInFlightDuringLogOutIsNotRememberedOrPublished() async throws {
        let published = Recorder()
        let engine = makeEngine(transport, store, publish: { _ in published.add("info") })
        transport.onSend = { route in
            if route == "GET client/customer" { await engine.logOut() }
        }
        _ = try await engine.customerInfo()
        XCTAssertTrue(published.all.isEmpty)
        transport.onSend = nil
        transport.stub("GET client/customer", .failure(URLError(.notConnectedToInternet)))
        do { _ = try await engine.customerInfo(); XCTFail("expected network error") } catch TinkerError.network {}
    }

    func testAnonymousIDIsPerPublicKeyAndLegacyIDGoesToTheFirstKey() async throws {
        let defaults = makeDefaults()
        defaults.set("$anonymous:legacy", forKey: "com.tinkerpayments.anonymous_id")
        for key in ["pk_test_a", "pk_live_a", "pk_test_a"] {
            _ = try await makeEngine(transport, store, defaults: defaults, publicKey: key).customerInfo()
        }
        let ids = transport.requests(to: "GET client/customer").map { $0.value(forHTTPHeaderField: "X-Anonymous-Id") }
        XCTAssertEqual(ids[0], "$anonymous:legacy")
        XCTAssertNotEqual(ids[1], ids[0])
        XCTAssertEqual(ids[2], ids[0])
        XCTAssertNil(defaults.string(forKey: "com.tinkerpayments.anonymous_id"))
    }

    func testConfigureWithSameKeyAndOptionsKeepsTheEngine() async throws {
        let tinker = Tinker()
        let first = FakeStore(), second = FakeStore()
        tinker.configure(publicKey: "pk_test_x", baseURL: nil, logLevel: .off, store: first)
        tinker.configure(publicKey: "pk_test_x", baseURL: nil, logLevel: .off, store: second)
        await eventually { first.updatesCalls == 1 }
        XCTAssertEqual(second.updatesCalls, 0)
        let third = FakeStore()
        tinker.configure(publicKey: "pk_live_x", baseURL: nil, logLevel: .off, store: third)
        await eventually { third.updatesCalls == 1 }
    }

    func testPaywallOpensHostedPageAndReturnsRefreshedInfo() async throws {
        let sheet = FakeSheet()
        let engine = makeEngine(transport, store, tokens: InMemoryTokenStore("tok"), sheet: sheet, publicKey: "pk_test_abc")
        let task = Task { try await engine.presentPaywall(offering: "default") }
        await eventually { !sheet.presented.isEmpty }
        let items = URLComponents(url: sheet.presented[0], resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(sheet.presented[0].path, "/paywall")
        XCTAssertEqual(items.first { $0.name == "pk" }?.value, "pk_test_abc")
        XCTAssertNil(items.first { $0.name == "token" })
        XCTAssertEqual(sheet.presented[0].fragment, "token=tok")
        XCTAssertEqual(sheet.presented[0].host, "tinkerpayments.com")
        XCTAssertEqual(items.first { $0.name == "offering" }?.value, "default")
        XCTAssertNotNil(items.first { $0.name == "return_url" })
        XCTAssertTrue(transport.requests(to: "GET client/customer").isEmpty)
        sheet.closeByCustomer()
        let info = try await task.value
        XCTAssertNotNil(info.entitlements.active["pro_plus"])
    }

    func testPaywallNeedsSignedInCustomer() async throws {
        do { _ = try await makeEngine(transport, store).presentPaywall(offering: nil); XCTFail("expected error") } catch TinkerError.loginRequired {}
    }
}
