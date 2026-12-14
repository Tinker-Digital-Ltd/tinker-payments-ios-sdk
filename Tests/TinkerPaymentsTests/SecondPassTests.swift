import XCTest
@testable import TinkerPayments

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(_ date: Date) { self.date = date }
    var now: Date { get { lock.withLock { date } } set { lock.withLock { date = newValue } } }
}

final class SecondPassTests: XCTestCase {
    private var recorder: Recorder!
    private var transport: StubTransport!
    private var store: FakeStore!
    private let paymentID = "4ec953c1-887c-5859-9877-a4d023f920e3"
    private let checkout = decodeMethod(#"{"method":"checkout","name":"Pay online","fields":[],"completes":"redirect"}"#)
    private let applePayMethod = decodeMethod(#"{"method":"apple_pay","name":"Apple Pay","fields":[],"completes":"wallet"}"#)
    private let iso = ISO8601DateFormatter()

    override func setUp() {
        recorder = Recorder()
        transport = StubTransport(recorder: recorder)
        store = FakeStore(recorder: recorder)
        transport.stub("GET client/customer", fixture: "customer_pro")
        transport.stub("POST client/purchases", fixture: "customer_pro")
        transport.stub("POST client/login", fixture: "customer_pro")
        transport.stub("POST client/payments", status: 201, fixture: "payment_redirect")
        transport.stub("GET client/payments/\(paymentID)", fixture: "payment_success")
    }

    private func failure(_ status: Int) -> StubResponse { .json(status, fixture("error_store_unavailable")) }
    private func keys() -> [String?] { transport.requests(to: "POST client/payments").map { $0.value(forHTTPHeaderField: "Idempotency-Key") } }
    private func pay(_ engine: Engine, _ method: PaymentMethod? = nil) async throws -> PaymentResult {
        try await engine.pay(body: ["product_id": "p1"], method: method ?? checkout, details: .init())
    }

    private func code(_ error: Error) -> String? { (error as? TinkerError)?.apiCode }

    func testSecondSheetWhileOneIsUpFailsFastAndTheFirstStillResumes() async throws {
        let sheet = FakeSheet()
        let applePay = FakeApplePay()
        let engine = makeEngine(transport, store, tokens: InMemoryTokenStore("tok"), sheet: sheet, applePay: applePay, applePayMerchantID: "merchant.test")
        transport.stub("POST client/payments", status: 201, fixture: "payment_wallet")
        let first = Task { try await engine.presentPaywall(offering: nil) }
        await eventually { !sheet.presented.isEmpty }
        do { _ = try await engine.presentPaywall(offering: nil); XCTFail("expected error") } catch { XCTAssertEqual(code(error), "PRESENTATION_IN_PROGRESS") }
        do { _ = try await pay(engine, applePayMethod); XCTFail("expected error") } catch { XCTAssertEqual(code(error), "PRESENTATION_IN_PROGRESS") }
        XCTAssertTrue(applePay.requests.isEmpty)
        sheet.closeByCustomer()
        _ = try await first.value
        let again = Task { try await engine.presentPaywall(offering: nil) }
        await eventually { sheet.presented.count == 2 }
        sheet.closeByCustomer()
        _ = try await again.value
    }

    func testServerErrorsOnPaymentStartRetryWithTheSameKey() async throws {
        transport.stubSequence("POST client/payments", [failure(502), failure(504), failure(500), .json(201, fixture("payment_success"))])
        _ = try await pay(makeEngine(transport, store, tokens: InMemoryTokenStore("tok")))
        XCTAssertEqual(keys().count, 4)
        XCTAssertEqual(Set(keys()).count, 1)
    }

    func testALaterPayForTheSameAttemptAfterAnUnknownOutcomeReusesTheKey() async throws {
        transport.stubSequence("POST client/payments", Array(repeating: failure(502), count: 5) + [.json(201, fixture("payment_success"))])
        let engine = makeEngine(transport, store, tokens: InMemoryTokenStore("tok"))
        do { _ = try await pay(engine); XCTFail("expected error") } catch {}
        _ = try await pay(engine)
        XCTAssertEqual(keys().count, 6)
        XCTAssertEqual(Set(keys()).count, 1)
        _ = try await pay(engine)
        XCTAssertEqual(Set(keys()).count, 2)
    }

    func testADefinitiveRefusalEndsTheAttemptSoTheNextOneGetsANewKey() async throws {
        transport.stubSequence("POST client/payments", Array(repeating: failure(502), count: 5) + [.json(422, fixture("error_method_not_available")), .json(201, fixture("payment_success"))])
        let engine = makeEngine(transport, store, tokens: InMemoryTokenStore("tok"))
        _ = try? await pay(engine)
        _ = try? await pay(engine)
        _ = try await pay(engine)
        let all = keys()
        XCTAssertEqual(Set(all.prefix(6)).count, 1)
        XCTAssertNotEqual(all[5], all[6])
    }

    func testSigningInAsAnotherCustomerDoesNotReuseTheOpenAttemptKey() async throws {
        transport.stubSequence("POST client/payments", Array(repeating: failure(502), count: 5) + [.json(201, fixture("payment_success"))])
        let engine = makeEngine(transport, store, tokens: InMemoryTokenStore("tok"))
        _ = try? await pay(engine)
        _ = try await engine.logIn(customerToken: "other")
        _ = try await pay(engine)
        let all = keys()
        XCTAssertNotEqual(all[0], all[5])
    }

    private func stubStripe(_ transport: StubTransport, intent: [StubResponse]) {
        transport.stub("POST client/payments", status: 201, fixture: "payment_wallet")
        transport.stub("POST tokens", .json(200, Data(#"{"id":"tok_1"}"#.utf8)))
        transport.stub("POST payment_methods", .json(200, Data(#"{"id":"pm_1"}"#.utf8)))
        transport.stubSequence("GET payment_intents/pi_3Abc", intent)
    }

    private func intent(_ status: String) -> StubResponse { .json(200, Data(#"{"id":"pi_3Abc","status":"\#(status)"}"#.utf8)) }

    func testAnAlreadyConfirmedIntentIsNotConfirmedAgain() async throws {
        stubStripe(transport, intent: [intent("succeeded")])
        let result = try await pay(makeEngine(transport, store, tokens: InMemoryTokenStore("tok"), applePayMerchantID: "merchant.test"), applePayMethod)
        guard case .success = result else { return XCTFail("expected success, got \(result)") }
        XCTAssertTrue(transport.requests(to: "POST tokens").isEmpty)
        XCTAssertTrue(transport.requests(to: "POST payment_intents/pi_3Abc/confirm").isEmpty)
    }

    func testALostConfirmResponseIsResolvedByReadingTheIntent() async throws {
        stubStripe(transport, intent: [intent("requires_payment_method"), intent("succeeded")])
        transport.stub("POST payment_intents/pi_3Abc/confirm", .failure(URLError(.networkConnectionLost)))
        let applePay = FakeApplePay()
        let result = try await pay(makeEngine(transport, store, tokens: InMemoryTokenStore("tok"), applePay: applePay, applePayMerchantID: "merchant.test"), applePayMethod)
        guard case .success = result else { return XCTFail("expected success, got \(result)") }
        XCTAssertEqual(applePay.completedWith, true)
    }

    private func customer(at time: String) -> Data {
        var object = try! JSONSerialization.jsonObject(with: fixture("customer_pro")) as! [String: Any]
        object["meta"] = ["timestamp": time]
        return try! JSONSerialization.data(withJSONObject: object)
    }

    func testARolledBackDeviceClockCannotExtendAnOfflineEntitlement() async throws {
        transport.stub("GET client/customer", .json(200, customer(at: "2026-12-21T00:00:00Z")))
        let engine = makeEngine(transport, store, now: { [iso] in iso.date(from: "2026-12-14T00:00:00Z")! })
        _ = try await engine.customerInfo()
        transport.stub("GET client/entitlements/pro_plus", .failure(URLError(.notConnectedToInternet)))
        let status = try await engine.entitlement("pro_plus")
        XCTAssertFalse(status.isActive)
    }

    func testTheLatestTimeSeenOfflineIsNeverGoneBackFrom() async throws {
        let clock = Clock(iso.date(from: "2026-12-14T00:00:00Z")!)
        let defaults = makeDefaults()
        let engine = makeEngine(transport, store, defaults: defaults, now: { clock.now })
        _ = try await engine.customerInfo()
        transport.stub("GET client/entitlements/pro_plus", .failure(URLError(.notConnectedToInternet)))
        let before = try await engine.entitlement("pro_plus")
        XCTAssertTrue(before.isActive)
        clock.now = iso.date(from: "2026-12-21T00:00:00Z")!
        let expired = try await engine.entitlement("pro_plus")
        XCTAssertFalse(expired.isActive)
        clock.now = iso.date(from: "2026-12-14T00:00:00Z")!
        let rolledBack = try await engine.entitlement("pro_plus")
        XCTAssertFalse(rolledBack.isActive)
    }

    func testAnotherCustomersTransactionIsNotRetriedInTheSessionButAfterSignIn() async throws {
        transport.stub("POST client/purchases", status: 409, fixture: "error_account_mismatch")
        let clock = FakeClock()
        let engine = makeEngine(transport, store, clock: clock)
        await engine.start()
        store.emit(store.transaction(jws: "theirs"))
        await eventually { transport.requests(to: "POST client/purchases").count == 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(clock.sleeps.isEmpty)
        XCTAssertFalse(recorder.all.contains("finish theirs"))
        transport.stub("POST client/purchases", fixture: "customer_pro")
        _ = try await engine.logIn(customerToken: "tok")
        await eventually { recorder.all.contains("finish theirs") }
        XCTAssertEqual(transport.requests(to: "POST client/purchases").count, 2)
        await engine.stop()
    }
}
