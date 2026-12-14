import XCTest
@testable import TinkerPayments

final class ParityTests: XCTestCase {
    private var recorder: Recorder!
    private var transport: StubTransport!
    private var store: FakeStore!

    override func setUp() {
        recorder = Recorder()
        transport = StubTransport(recorder: recorder)
        store = FakeStore(recorder: recorder)
        transport.stub("GET client/customer", fixture: "customer")
        transport.stub("POST client/purchases", fixture: "customer_pro")
        transport.stub("GET client/offerings", fixture: "offerings")
        transport.stub("POST client/store_products", fixture: "store_products")
    }

    private func refusal(_ status: Int, _ code: String) -> StubResponse {
        .json(status, Data(#"{"success":false,"error":{"code":"\#(code)","message":"no"}}"#.utf8))
    }

    func testANewSubscriberGetsTheLatestValueAndResetForgetsIt() async {
        let broadcaster = Broadcaster<Int>()
        broadcaster.send(1)
        broadcaster.send(2)
        var first = broadcaster.stream().makeAsyncIterator()
        let replayed = await first.next()
        XCTAssertEqual(replayed, 2)
        broadcaster.reset()
        var second = broadcaster.stream().makeAsyncIterator()
        broadcaster.send(3)
        let next = await second.next()
        XCTAssertEqual(next, 3)
    }

    func testLogOutForgetsTheReplayedCustomerInfo() async throws {
        let tinker = Tinker()
        tinker.configure(publicKey: "pk_test_x", baseURL: nil, logLevel: .off, store: store, tokens: InMemoryTokenStore())
        let before: CustomerInfo = try APIClient.decode(fixture("customer"), status: 200)
        let after: CustomerInfo = try APIClient.decode(fixture("customer_pro"), status: 200)
        tinker.updates.send(before)
        try await tinker.logOut()
        var stream = tinker.customerInfoUpdates.makeAsyncIterator()
        tinker.updates.send(after)
        let received = await stream.next()
        XCTAssertEqual(received?.externalCustomerId, "user_42")
    }

    func testLogOutBeforeConfigureThrowsNotConfigured() async {
        do {
            try await Tinker().logOut()
            XCTFail("expected notConfigured")
        } catch TinkerError.notConfigured {
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testRetryAfterIsWholeSecondsRoundedUpAndHonoursTheHTTPDate() {
        let now = Date(timeIntervalSince1970: 1_445_412_480)
        XCTAssertEqual(APIClient.retryAfterSeconds("1.2", now: now), 2)
        XCTAssertEqual(APIClient.retryAfterSeconds(" 7 ", now: now), 7)
        XCTAssertEqual(APIClient.retryAfterSeconds("0", now: now), 0)
        XCTAssertEqual(APIClient.retryAfterSeconds("Wed, 21 Oct 2015 07:28:10 GMT", now: now), 10)
        XCTAssertNil(APIClient.retryAfterSeconds("Wed, 21 Oct 2015 07:27:00 GMT", now: now))
        for bad in ["-1", "nan", "inf", "1e999", "soon", ""] { XCTAssertNil(APIClient.retryAfterSeconds(bad, now: now), bad) }
        XCTAssertNil(APIClient.retryAfterSeconds(nil, now: now))
    }

    func testTheRetryAfterHeaderOfAnErrorIsRoundedUp() async throws {
        transport.stub("GET client/customer", .json(503, fixture("error_store_unavailable"), ["Retry-After": "1.2"]))
        do { _ = try await makeEngine(transport, store).customerInfo(); XCTFail("expected error") } catch let error as TinkerError {
            guard case .api(_, _, _, _, let retryAfter) = error else { return XCTFail("expected api error") }
            XCTAssertEqual(retryAfter, 2)
        }
    }

    func testAnotherDefinitiveRefusalIsNeitherRetriedNorFinished() async throws {
        transport.stub("POST client/purchases", refusal(400, "STORE_NOT_CONFIGURED"))
        let clock = FakeClock()
        let engine = makeEngine(transport, store, clock: clock)
        await engine.start()
        store.emit(store.transaction(jws: "refused"))
        await eventually { transport.requests(to: "POST client/purchases").count == 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(clock.sleeps.isEmpty)
        XCTAssertEqual(transport.requests(to: "POST client/purchases").count, 1)
        XCTAssertFalse(recorder.all.contains("finish refused"))
        await engine.stop()
    }

    func testAStaleTestStorePackageCannotBeBoughtWithALiveKey() async throws {
        let sandbox = makeEngine(transport, store, publicKey: "pk_test_abc")
        let package = try await loadPackage("monthly", engine: sandbox, transport: transport)
        XCTAssertTrue(package.isTestStore)
        let prompt = FakeTestStore()
        prompt.choice = .purchase
        let live = makeEngine(transport, store, publicKey: "pk_live_abc", testStore: prompt)
        do { _ = try await live.purchase(package); XCTFail("expected error") } catch TinkerError.productUnavailable {}
        XCTAssertTrue(prompt.asked.isEmpty)
        XCTAssertTrue(transport.requests(to: "POST client/purchases").isEmpty)
        XCTAssertTrue(store.purchased.isEmpty)
    }

    func testAnUnsentTransactionIsSentAfterTheNextSuccessfulCallEvenWhenRetriesAreSpent() async throws {
        let transaction = store.transaction(jws: "stuck")
        store.unfinishedList = [transaction]
        transport.stub("POST client/purchases", .json(502, fixture("error_store_unavailable")))
        let engine = makeEngine(transport, store)
        await engine.start()
        store.emit(transaction)
        await eventually { transport.requests(to: "POST client/purchases").count == 4 }
        try await Task.sleep(nanoseconds: 100_000_000)
        transport.stub("POST client/purchases", fixture: "customer_pro")
        _ = try await engine.customerInfo()
        await eventually { recorder.all.contains("finish stuck") }
        await engine.stop()
    }

    func testComingBackToTheForegroundSendsUnfinishedTransactions() async throws {
        store.unfinishedList = [store.transaction(jws: "waiting")]
        let engine = makeEngine(transport, store)
        await engine.start()
        NotificationCenter.default.post(name: Engine.foreground, object: nil)
        await eventually { recorder.all.contains("finish waiting") }
        await engine.stop()
    }
}
