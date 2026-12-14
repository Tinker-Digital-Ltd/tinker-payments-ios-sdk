import OSLog
import XCTest
@testable import TinkerPayments

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
    var count: Int { lock.withLock { value } }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    var value: T? { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
}

private final class GateClock: PaymentClock, @unchecked Sendable {
    private let open = ClosedFlag()
    func release() { open.set() }
    func sleep(_ seconds: TimeInterval) async throws {
        while !open.isSet { try await Task.sleep(nanoseconds: 5_000_000) }
    }
}

private final class LateTokenStore: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var loads = 0
    func load() -> String? { lock.withLock { loads += 1; return loads == 1 ? nil : "tok" } }
    func save(_ token: String?) {}
}

final class AdversarialTests: XCTestCase {
    private var recorder: Recorder!
    private var transport: StubTransport!
    private var store: FakeStore!
    private let paymentID = "4ec953c1-887c-5859-9877-a4d023f920e3"
    private let checkout = decodeMethod(#"{"method":"checkout","name":"Pay online","fields":[],"completes":"redirect"}"#)

    override func setUp() {
        recorder = Recorder()
        transport = StubTransport(recorder: recorder)
        store = FakeStore(recorder: recorder)
        transport.stub("GET client/customer", fixture: "customer")
        transport.stub("POST client/purchases", fixture: "customer_pro")
        transport.stub("POST client/purchases/restore", fixture: "customer_pro")
        transport.stub("POST client/login", fixture: "customer_pro")
        transport.stub("GET client/offerings", fixture: "offerings")
        transport.stub("POST client/store_products", fixture: "store_products")
        transport.stub("POST client/payments", status: 201, fixture: "payment_redirect")
    }

    private func finishes(_ jws: String) -> Int { recorder.all.filter { $0 == "finish \(jws)" }.count }

    func testPermanentlyInvalidPurchaseIsFinishedOnceAndNeverRetried() async throws {
        transport.stub("POST client/purchases", status: 400, fixture: "error_invalid_transaction")
        let engine = makeEngine(transport, store)
        let package = try await loadPackage("monthly", engine: engine, transport: transport)
        store.outcome = .purchased(store.transaction(jws: "bad"))
        do { _ = try await engine.purchase(package); XCTFail("expected error") } catch TinkerError.api {}
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(finishes("bad"), 1)
        XCTAssertEqual(transport.requests(to: "POST client/purchases").count, 1)
    }

    func testTransactionSettledByAnotherPathIsNotPostedOrFinishedAgainByItsRetry() async throws {
        transport.stubSequence("POST client/purchases", [.json(502, fixture("error_store_unavailable"))])
        let clock = GateClock()
        let engine = makeEngine(transport, store, clock: clock)
        let package = try await loadPackage("monthly", engine: engine, transport: transport)
        let transaction = store.transaction(jws: "tx")
        store.outcome = .purchased(transaction)
        do { _ = try await engine.purchase(package); XCTFail("expected error") } catch TinkerError.api {}
        store.unfinishedList = [transaction]
        _ = try await engine.restorePurchases()
        clock.release()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(finishes("tx"), 1)
        XCTAssertEqual(transport.requests(to: "POST client/purchases").count, 2)
    }

    func testLogOutDuringTokenRefreshStaysLoggedOut() async throws {
        let tokens = InMemoryTokenStore()
        let engine = makeEngine(transport, store, tokens: tokens)
        let counter = Counter()
        _ = try await engine.logIn(tokenProvider: {
            let n = counter.next()
            if n == 2 { await engine.logOut() }
            return "tok\(n)"
        })
        transport.stubSequence("GET client/customer", [.json(401, fixture("error_unauthorized"))])
        _ = try? await engine.customerInfo()
        let token = await engine.token
        XCTAssertNil(token)
        XCTAssertNil(tokens.load())
    }

    func testConcurrentUnauthorizedRequestsRefreshTheTokenOnce() async throws {
        let engine = makeEngine(transport, store)
        let counter = Counter()
        _ = try await engine.logIn(tokenProvider: { "tok\(counter.next())" })
        transport.stubSequence("GET client/customer", [
            .json(401, fixture("error_unauthorized")), .json(401, fixture("error_unauthorized")),
            .json(200, fixture("customer")), .json(200, fixture("customer"))
        ])
        transport.onSend = { _ in try? await Task.sleep(nanoseconds: 30_000_000) }
        async let first = engine.customerInfo()
        async let second = engine.customerInfo()
        _ = try await (first, second)
        XCTAssertEqual(counter.count, 2)
    }

    func testLogInResponseArrivingAfterLogOutDoesNotSignIn() async throws {
        let tokens = InMemoryTokenStore()
        let engine = makeEngine(transport, store, tokens: tokens)
        transport.onSend = { route in if route == "POST client/login" { await engine.logOut() } }
        _ = try? await engine.logIn(customerToken: "tok")
        let token = await engine.token
        XCTAssertNil(token)
        XCTAssertNil(tokens.load())
    }

    func testStoppedEngineCannotBeStartedAgain() async {
        let engine = makeEngine(transport, store)
        await engine.stop()
        await engine.start()
        XCTAssertEqual(store.updatesCalls, 0)
    }

    func testTokenUnreadableAtLaunchIsReadAgainOnceAvailable() async throws {
        let engine = makeEngine(transport, store, tokens: LateTokenStore())
        _ = try await engine.customerInfo()
        _ = try await engine.customerInfo()
        let last = transport.requests(to: "GET client/customer").last!
        XCTAssertEqual(last.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
    }

    func testHugeOrNonFiniteRetryAfterWhilePollingIsClamped() async throws {
        for value in ["86400", "inf", "nan", "-5"] {
            let transport = StubTransport()
            transport.stub("GET client/customer", fixture: "customer_pro")
            transport.stub("POST client/payments", status: 201, fixture: "payment_redirect")
            transport.stubSequence("GET client/payments/\(paymentID)", [
                .json(429, fixture("error_store_unavailable"), ["Retry-After": value]), .json(200, fixture("payment_success"))
            ])
            let clock = FakeClock()
            _ = try await makeEngine(transport, store, tokens: InMemoryTokenStore("tok"), clock: clock)
                .pay(body: ["product_id": "p1"], method: checkout, details: .init())
            XCTAssertTrue(clock.sleeps.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 30 }, "\(value): \(clock.sleeps)")
        }
    }

    func testPaywallTokenIsPercentEncodedInTheFragmentOnly() async throws {
        let sheet = FakeSheet()
        let engine = makeEngine(transport, store, tokens: InMemoryTokenStore("a+b/c=d.e&f"), sheet: sheet)
        let task = Task { try await engine.presentPaywall(offering: nil) }
        await eventually { !sheet.presented.isEmpty }
        let components = URLComponents(url: sheet.presented[0], resolvingAgainstBaseURL: false)!
        XCTAssertEqual(components.percentEncodedFragment, "token=a%2Bb%2Fc%3Dd.e%26f")
        XCTAssertFalse(components.percentEncodedQuery!.contains("token"))
        XCTAssertFalse(components.percentEncodedQuery!.contains("a%2Bb"))
        sheet.closeByCustomer()
        _ = try await task.value
    }

    func testPaywallOpensTheConfiguredSiteAndReturnsThere() async throws {
        let sheet = FakeSheet()
        let engine = makeEngine(transport, store, tokens: InMemoryTokenStore("tok"), sheet: sheet, paywallBaseURL: URL(string: "http://localhost:3000/"))
        let task = Task { try await engine.presentPaywall(offering: nil) }
        await eventually { !sheet.presented.isEmpty }
        let components = URLComponents(url: sheet.presented[0], resolvingAgainstBaseURL: false)!
        XCTAssertEqual(components.string?.prefix(31), "http://localhost:3000/paywall?p")
        XCTAssertEqual(components.queryItems?.first { $0.name == "return_url" }?.value, "http://localhost:3000/pay/return")
        sheet.closeByCustomer()
        _ = try await task.value
    }

    func testPaywallNeverLogsTheTokenOrTheUrl() async throws {
        let marker = "secret-\(UUID().uuidString)"
        let sheet = FakeSheet()
        let engine = makeEngine(transport, store, tokens: InMemoryTokenStore(marker), sheet: sheet, logLevel: .debug)
        Log(level: .debug).debug("probe-\(marker.count)")
        let task = Task { try await engine.presentPaywall(offering: nil) }
        await eventually { !sheet.presented.isEmpty }
        sheet.closeByCustomer()
        _ = try await task.value
        let logStore = try OSLogStore(scope: .currentProcessIdentifier)
        let entries = try logStore.getEntries().compactMap { $0 as? OSLogEntryLog }.filter { $0.subsystem == "com.tinkerpayments.sdk" }
        XCTAssertTrue(entries.contains { $0.composedMessage == "probe-\(marker.count)" })
        XCTAssertFalse(entries.contains { $0.composedMessage.contains(marker) || $0.composedMessage.contains("/paywall") })
    }

    func testPaymentWithNullEntitlementIDsStillDecodes() async throws {
        let text = String(data: fixture("payment_success"), encoding: .utf8)!
            .replacingOccurrences(of: #""entitlement_ids":\s*\[[^\]]*\]"#, with: #""entitlement_ids": null"#, options: .regularExpression)
        transport.stub("POST client/payments", .json(201, Data(text.utf8)))
        transport.stub("GET client/payments/\(paymentID)", fixture: "payment_success")
        transport.stub("GET client/customer", fixture: "customer_pro")
        let result = try await makeEngine(transport, store, tokens: InMemoryTokenStore("tok"))
            .pay(body: ["product_id": "p1"], method: checkout, details: .init())
        guard case .success = result else { return XCTFail("expected success, got \(result)") }
    }

    func testOfferingsAreReloadedAfterLoginAndLogOut() async throws {
        let engine = makeEngine(transport, store)
        _ = try await engine.offerings()
        _ = try await engine.logIn(customerToken: "tok")
        _ = try await engine.package(offering: "default", identifier: "monthly")
        await engine.logOut()
        _ = try await engine.package(offering: "default", identifier: "monthly")
        XCTAssertEqual(transport.requests(to: "GET client/offerings").count, 3)
    }

    func testAppStoreFailureDoesNotTurnEveryPackageIntoATestStorePackage() async throws {
        store.productsError = URLError(.notConnectedToInternet)
        let offerings = try await makeEngine(transport, store, publicKey: "pk_test_abc").offerings()
        XCTAssertFalse(offerings.offerings.flatMap(\.packages).contains { $0.isTestStore })
    }

    func testPackageSurvivesAnEncodeDecodeRoundTrip() async throws {
        let engine = makeEngine(transport, store)
        let offerings = try await engine.offerings()
        let decoded = try TinkerJSON.decoder.decode(CustomerOfferings.self, from: TinkerJSON.encoder.encode(offerings))
        XCTAssertEqual(decoded.offerings.flatMap(\.packages).map(\.offeringIdentifier), offerings.offerings.flatMap(\.packages).map(\.offeringIdentifier))
        XCTAssertFalse(decoded.offerings[0].packages[0].offeringIdentifier.isEmpty)
    }
}
