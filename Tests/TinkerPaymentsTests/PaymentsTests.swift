import XCTest
@testable import TinkerPayments

final class PaymentsTests: XCTestCase {
    private var transport: StubTransport!
    private var store: FakeStore!
    private var sheet: FakeSheet!
    private var clock: FakeClock!
    private var applePay: FakeApplePay!
    private let paymentID = "4ec953c1-887c-5859-9877-a4d023f920e3"
    private let checkout = decodeMethod(#"{"method":"checkout","name":"Pay online","fields":[{"name":"email","required":true}],"completes":"redirect"}"#)
    private let mobile = decodeMethod(#"{"method":"mobile_money","name":"Mobile money","fields":[{"name":"phone","required":true}],"completes":"await_customer"}"#)

    override func setUp() {
        transport = StubTransport()
        store = FakeStore()
        sheet = FakeSheet()
        clock = FakeClock()
        applePay = FakeApplePay()
        transport.stub("GET client/customer", fixture: "customer")
        transport.stub("POST client/payments", status: 201, fixture: "payment_redirect")
        transport.stub("GET client/payments/\(paymentID)", fixture: "payment_pending")
    }

    private func engine(signedIn: Bool = true, merchantID: String? = nil) -> Engine {
        makeEngine(
            transport, store, tokens: InMemoryTokenStore(signedIn ? "tok" : nil), sheet: sheet, clock: clock,
            applePay: applePay, applePayMerchantID: merchantID)
    }

    private func json(_ name: String, _ status: Int = 200) -> StubResponse { .json(status, fixture(name)) }

    private let subscriptionID = "50a26ef2-07f1-474b-8d00-7a5eec861d83"

    private func grantAfterBefore() {
        transport.stub("GET client/customer", fixture: "customer_pro")
    }

    private func assertSuccess(_ result: PaymentResult, file: StaticString = #filePath, line: UInt = #line) {
        guard case .success(let info) = result else { return XCTFail("expected success, got \(result)", file: file, line: line) }
        XCTAssertNotNil(info.entitlements.active["pro_plus"], file: file, line: line)
    }

    func testRedirectSuccessClosesTheSheet() async throws {
        grantAfterBefore()
        transport.stubSequence("GET client/payments/\(paymentID)", [json("payment_pending"), json("payment_success")])
        let result = try await engine().pay(body: ["product_id": "p1"], method: checkout, details: .init(email: "a@b.c"))
        assertSuccess(result)
        XCTAssertEqual(sheet.presented.map(\.absoluteString), ["https://checkout.example.test/session/2"])
        XCTAssertEqual(sheet.dismissals, 1)
        XCTAssertEqual(clock.sleeps.first, 2.5)
    }

    func testRequestBodyAndHeaders() async throws {
        grantAfterBefore()
        transport.stub("GET client/payments/\(paymentID)", fixture: "payment_success")
        let engine = engine()
        let package = try await loadPackage("monthly", engine: engine, transport: transport)
        _ = try await engine.pay(
            body: ["offering": package.offeringIdentifier, "package": package.identifier],
            method: checkout, details: .init(phone: "254712345678", email: "a@b.c", name: "Ada", country: "KE"))
        let request = transport.requests(to: "POST client/payments")[0]
        let body = transport.body(of: request)
        XCTAssertEqual(body["offering"] as? String, "default")
        XCTAssertEqual(body["package"] as? String, "monthly")
        XCTAssertEqual(body["method"] as? String, "checkout")
        XCTAssertEqual(body["phone"] as? String, "254712345678")
        XCTAssertEqual(body["email"] as? String, "a@b.c")
        XCTAssertEqual(body["name"] as? String, "Ada")
        XCTAssertEqual(body["country"] as? String, "KE")
        XCTAssertNil(body["return_url"])
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertNotNil(UUID(uuidString: request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""))
    }

    func testCustomerClosesTheSheetEarly() async throws {
        clock.onSleep = { [sheet] _ in sheet!.closeByCustomer() }
        let result = try await engine().pay(body: ["product_id": "p1"], method: checkout, details: .init())
        guard case .cancelled = result else { return XCTFail("expected cancelled, got \(result)") }
        XCTAssertEqual(transport.requests(to: "GET client/payments/\(paymentID)").count, 2)
        XCTAssertEqual(sheet.dismissals, 1)
    }

    func testCustomerClosesTheSheetButPaymentCompleted() async throws {
        grantAfterBefore()
        clock.onSleep = { [sheet] _ in sheet!.closeByCustomer() }
        transport.stubSequence("GET client/payments/\(paymentID)", [json("payment_pending"), json("payment_success")])
        assertSuccess(try await engine().pay(body: ["product_id": "p1"], method: checkout, details: .init()))
    }

    func testMobileMoneySuccessWithoutSheet() async throws {
        grantAfterBefore()
        let id = "0a0dac4d-4fdb-4bdb-8d44-bcd95cfb61e0"
        transport.stub("POST client/payments", status: 201, fixture: "payment_await_customer")
        transport.stubSequence("GET client/payments/\(id)", [json("payment_pending"), json("payment_pending"), json("payment_success")])
        let result = try await engine().pay(body: ["product_id": "p1"], method: mobile, details: .init(phone: "254712345678"))
        assertSuccess(result)
        XCTAssertTrue(sheet.presented.isEmpty)
        XCTAssertEqual(transport.requests(to: "GET client/payments/\(id)").count, 3)
    }

    func testMobileMoneyTimesOutAsPending() async throws {
        let id = "0a0dac4d-4fdb-4bdb-8d44-bcd95cfb61e0"
        transport.stub("POST client/payments", status: 201, fixture: "payment_await_customer")
        transport.stub("GET client/payments/\(id)", fixture: "payment_pending")
        let result = try await engine().pay(body: ["product_id": "p1"], method: mobile, details: .init())
        guard case .pending(let pendingID) = result else { return XCTFail("expected pending, got \(result)") }
        XCTAssertEqual(pendingID, "0a0dac4d-4fdb-4bdb-8d44-bcd95cfb61e0")
        XCTAssertEqual(clock.sleeps.reduce(0, +), 120, accuracy: 0.001)
    }

    func testFinalPaymentWithoutNextActionIsReadOnce() async throws {
        grantAfterBefore()
        transport.stub("POST client/payments", status: 201, fixture: "payment_success")
        transport.stub("GET client/payments/\(paymentID)", fixture: "payment_success")
        assertSuccess(try await engine().pay(body: ["product_id": "p1"], method: checkout, details: .init()))
        XCTAssertTrue(sheet.presented.isEmpty)
        XCTAssertEqual(transport.requests(to: "GET client/payments/\(paymentID)").count, 1)
    }

    func testFailedPayment() async throws {
        transport.stub("GET client/payments/\(paymentID)", fixture: "payment_failed")
        let result = try await engine().pay(body: ["product_id": "p1"], method: checkout, details: .init())
        guard case .failed(let status) = result else { return XCTFail("expected failed, got \(result)") }
        XCTAssertEqual(status, "failed")
        XCTAssertEqual(sheet.dismissals, 1)
    }

    func testIdempotencyKeyIsReusedOnNetworkErrorAndAccepted() async throws {
        grantAfterBefore()
        transport.stub("GET client/payments/\(paymentID)", fixture: "payment_success")
        transport.stubSequence("POST client/payments", [.failure(URLError(.timedOut)), json("payment_accepted", 202), json("payment_redirect", 201)])
        assertSuccess(try await engine().pay(body: ["product_id": "p1"], method: checkout, details: .init()))
        let requests = transport.requests(to: "POST client/payments")
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(Set(requests.map { $0.value(forHTTPHeaderField: "Idempotency-Key") }).count, 1)
        XCTAssertEqual(Set(requests.map { String(data: $0.httpBody!, encoding: .utf8)! }).count, 1)
    }

    func testEachPayCallUsesANewKey() async throws {
        transport.stub("GET client/payments/\(paymentID)", fixture: "payment_failed")
        let engine = engine()
        _ = try await engine.pay(body: ["product_id": "p1"], method: checkout, details: .init())
        _ = try await engine.pay(body: ["product_id": "p1"], method: checkout, details: .init())
        let keys = transport.requests(to: "POST client/payments").map { $0.value(forHTTPHeaderField: "Idempotency-Key") }
        XCTAssertEqual(Set(keys).count, 2)
    }

    func testSubscriptionSuccessPollsTheSubscriptionRoute() async throws {
        grantAfterBefore()
        transport.stub("POST client/payments", status: 201, fixture: "payment_subscription")
        transport.stub("GET client/subscriptions/\(subscriptionID)", fixture: "subscription_success")
        assertSuccess(try await engine().pay(body: ["product_id": "plan"], method: checkout, details: .init()))
        XCTAssertTrue(transport.requests(to: "GET client/payments/\(subscriptionID)").isEmpty)
    }

    func testPendingSubscriptionRedirectsThenSucceeds() async throws {
        grantAfterBefore()
        transport.stub("POST client/payments", status: 201, fixture: "subscription_pending")
        transport.stubSequence("GET client/subscriptions/\(subscriptionID)", [json("subscription_pending"), json("subscription_success")])
        assertSuccess(try await engine().pay(body: ["product_id": "plan"], method: checkout, details: .init()))
        XCTAssertEqual(sheet.presented.map(\.absoluteString), ["https://checkout.example.test/authorize/1"])
        XCTAssertEqual(sheet.dismissals, 1)
    }

    private func status(_ name: String, from fixtureName: String = "payment_pending") -> StubResponse {
        .json(200, Data(String(decoding: fixture(fixtureName), as: UTF8.self).replacingOccurrences(of: "\"pending\"", with: "\"\(name)\"").utf8))
    }

    func testAuthorisedKeepsWaitingUntilSuccess() async throws {
        grantAfterBefore()
        transport.stubSequence("GET client/payments/\(paymentID)", [status("authorised"), status("authorised"), json("payment_success")])
        assertSuccess(try await engine().pay(body: ["product_id": "p1"], method: checkout, details: .init()))
        XCTAssertEqual(transport.requests(to: "GET client/payments/\(paymentID)").count, 3)
    }

    func testAuthorisedAndUnknownStatusesTimeOutAsPending() async throws {
        let id = "0a0dac4d-4fdb-4bdb-8d44-bcd95cfb61e0"
        transport.stub("POST client/payments", status: 201, fixture: "payment_await_customer")
        for name in ["authorised", "on_hold"] {
            transport.stub("GET client/payments/\(id)", status(name))
            let result = try await engine().pay(body: ["product_id": "p1"], method: mobile, details: .init())
            guard case .pending(let pendingID) = result else { return XCTFail("\(name): expected pending, got \(result)") }
            XCTAssertEqual(pendingID, id)
        }
    }

    func testCapturedAndPartiallyRefundedArePaidAndTheOtherFinalStatusesFail() async throws {
        grantAfterBefore()
        for name in ["captured", "partially_refunded"] {
            transport.stub("GET client/payments/\(paymentID)", status(name))
            assertSuccess(try await engine().pay(body: ["product_id": "p1"], method: checkout, details: .init()))
        }
        for name in ["refunded", "reversed", "blocked", "expired", "cancelled"] {
            transport.stub("GET client/payments/\(paymentID)", status(name))
            let result = try await engine().pay(body: ["product_id": "p1"], method: checkout, details: .init())
            guard case .failed(let reported) = result else { return XCTFail("\(name): expected failed, got \(result)") }
            XCTAssertEqual(reported, name)
        }
    }

    func testAnUnexpectedSubscriptionStatusKeepsWaiting() async throws {
        transport.stub("POST client/payments", status: 201, fixture: "subscription_pending")
        transport.stub("GET client/subscriptions/\(subscriptionID)", status("paused", from: "subscription_pending"))
        let result = try await engine().pay(body: ["product_id": "plan"], method: checkout, details: .init())
        guard case .pending(let id) = result else { return XCTFail("expected pending, got \(result)") }
        XCTAssertEqual(id, subscriptionID)
    }

    private func assertNoWindow(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("expected PRESENTATION_UNAVAILABLE", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? TinkerError)?.apiCode, "PRESENTATION_UNAVAILABLE", file: file, line: line)
            XCTAssertTrue(error.localizedDescription.contains("No window is available"), file: file, line: line)
        }
    }

    func testNoWindowFailsThePaymentPageAndThePaywallAndLeavesNothingStuck() async throws {
        sheet.error = TinkerError.noWindow
        let engine = engine()
        await assertNoWindow { _ = try await engine.pay(body: ["product_id": "p1"], method: checkout, details: .init()) }
        await assertNoWindow { _ = try await engine.presentPaywall(offering: nil) }
        sheet.error = nil
        grantAfterBefore()
        transport.stub("GET client/payments/\(paymentID)", fixture: "payment_success")
        assertSuccess(try await engine.pay(body: ["product_id": "p1"], method: checkout, details: .init()))
    }

    func testNoWindowFailsTheTestStorePurchase() async throws {
        transport.stub("GET client/customer", fixture: "customer_pro")
        let prompt = FakeTestStore()
        prompt.error = TinkerError.noWindow
        let engine = makeEngine(transport, store, publicKey: "pk_test_abc", testStore: prompt)
        let package = try await loadPackage("monthly", engine: engine, transport: transport)
        await assertNoWindow { _ = try await engine.purchase(package) }
        XCTAssertTrue(transport.requests(to: "POST client/purchases").isEmpty)
    }

    func testSubscriptionFailedAndExpired() async throws {
        transport.stub("POST client/payments", status: 201, fixture: "payment_subscription")
        for status in ["failed", "expired"] {
            transport.stub("GET client/subscriptions/\(subscriptionID)", fixture: "subscription_\(status)")
            let result = try await engine().pay(body: ["product_id": "plan"], method: checkout, details: .init())
            guard case .failed(let reported) = result else { return XCTFail("expected failed, got \(result)") }
            XCTAssertEqual(reported, status)
        }
    }

    func testPendingSubscriptionTimesOutWithTheSubscriptionID() async throws {
        transport.stub("POST client/payments", status: 201, fixture: "subscription_pending")
        transport.stub("GET client/subscriptions/\(subscriptionID)", fixture: "subscription_pending")
        let result = try await engine().pay(body: ["product_id": "plan"], method: checkout, details: .init())
        guard case .pending(let id) = result else { return XCTFail("expected pending, got \(result)") }
        XCTAssertEqual(id, subscriptionID)
        XCTAssertEqual(clock.sleeps.reduce(0, +), 600, accuracy: 0.001)
        XCTAssertEqual(sheet.dismissals, 1)
    }

    func testRepurchaseOfAnOwnedProductReturnsWithoutWaiting() async throws {
        grantAfterBefore()
        transport.stub("POST client/payments", status: 201, fixture: "payment_subscription")
        transport.stub("GET client/subscriptions/\(subscriptionID)", fixture: "subscription_success")
        assertSuccess(try await engine().pay(body: ["product_id": "plan"], method: checkout, details: .init()))
        XCTAssertTrue(clock.sleeps.isEmpty)
    }

    func testRefreshWaitsUntilTheEntitlementIsActive() async throws {
        transport.stubSequence("GET client/customer", [json("customer"), json("customer")])
        transport.stub("GET client/customer", fixture: "customer_pro")
        transport.stub("POST client/payments", status: 201, fixture: "payment_subscription")
        transport.stub("GET client/subscriptions/\(subscriptionID)", fixture: "subscription_success")
        assertSuccess(try await engine().pay(body: ["product_id": "plan"], method: checkout, details: .init()))
        XCTAssertEqual(clock.sleeps, [1, 1])
    }

    func testRefreshIsBounded() async throws {
        transport.stub("POST client/payments", status: 201, fixture: "payment_subscription")
        transport.stub("GET client/subscriptions/\(subscriptionID)", fixture: "subscription_success")
        let result = try await engine().pay(body: ["product_id": "plan"], method: checkout, details: .init())
        guard case .success = result else { return XCTFail("expected success, got \(result)") }
        XCTAssertEqual(clock.sleeps.count, 4)
    }

    func testAnonymousCustomerNeedsLogIn() async throws {
        let engine = engine(signedIn: false)
        do { _ = try await engine.paymentMethods(currency: nil, country: nil); XCTFail() } catch TinkerError.loginRequired {}
        do { _ = try await engine.pay(body: [:], method: checkout, details: .init()); XCTFail() } catch TinkerError.loginRequired {}
        do { _ = try await engine.cancelSubscription(id: "s1"); XCTFail() } catch TinkerError.loginRequired {}
        XCTAssertTrue(transport.requests(to: "POST client/payments").isEmpty)
        XCTAssertTrue(TinkerError.loginRequired.localizedDescription.contains("logIn"))
    }

    func testUseStoreBillingMapping() async throws {
        transport.stub("POST client/payments", status: 409, fixture: "error_use_store_billing")
        do { _ = try await engine().pay(body: ["product_id": "p1"], method: checkout, details: .init()); XCTFail() } catch TinkerError.useStoreBilling {}
        XCTAssertTrue(TinkerError.useStoreBilling.localizedDescription.contains("purchase(_:)"))
        XCTAssertEqual(transport.requests(to: "POST client/payments").count, 1)
    }

    func testWalletMethodsAreFilteredAndRejected() async throws {
        transport.stub("GET client/payment_methods", fixture: "payment_methods_usd")
        let methods = try await engine().paymentMethods(currency: "USD", country: "KE")
        XCTAssertEqual(methods.map(\.method), ["checkout", "bnpl"])
        let query = transport.requests(to: "GET client/payment_methods")[0].url!.query
        XCTAssertEqual(query, "currency=USD&country=KE")

        let google = decodeMethod(#"{"method":"google_pay","name":"Google Pay","fields":[],"completes":"wallet"}"#)
        do { _ = try await engine(merchantID: "merchant.test").pay(body: ["product_id": "p1"], method: google, details: .init()); XCTFail() } catch TinkerError.walletNotSupported {}
    }

    func testApplePayListedOnlyWithMerchantIDAndCapableDevice() async throws {
        transport.stub("GET client/payment_methods", fixture: "payment_methods_usd")
        let listed = try await engine(merchantID: "merchant.test").paymentMethods(currency: nil, country: nil)
        XCTAssertEqual(listed.map(\.method), ["checkout", "apple_pay", "bnpl"])
        applePay.available = false
        let unavailable = try await engine(merchantID: "merchant.test").paymentMethods(currency: nil, country: nil)
        XCTAssertEqual(unavailable.map(\.method), ["checkout", "bnpl"])
    }

    func testApplePayWithoutMerchantIDExplainsWhatToSet() async throws {
        do { _ = try await engine().pay(body: ["product_id": "p1"], method: applePayMethod, details: .init()); XCTFail() } catch let error as TinkerError {
            XCTAssertTrue(error.localizedDescription.contains("applePayMerchantID"))
        }
        XCTAssertTrue(transport.requests(to: "POST client/payments").isEmpty)
    }

    private let applePayMethod = decodeMethod(#"{"method":"apple_pay","name":"Apple Pay","fields":[],"completes":"wallet"}"#)

    private func stubStripe(intentStatus: String = "succeeded") {
        transport.stub("POST client/payments", status: 201, fixture: "payment_wallet")
        transport.stub("POST tokens", .json(200, Data(#"{"id":"tok_1"}"#.utf8)))
        transport.stub("POST payment_methods", .json(200, Data(#"{"id":"pm_1"}"#.utf8)))
        transport.stub("GET payment_intents/pi_3Abc", .json(200, Data(#"{"id":"pi_3Abc","status":"requires_payment_method"}"#.utf8)))
        transport.stub("POST payment_intents/pi_3Abc/confirm", .json(200, Data(#"{"id":"pi_3Abc","status":"\#(intentStatus)"}"#.utf8)))
    }

    func testApplePaySuccess() async throws {
        grantAfterBefore()
        stubStripe()
        transport.stub("GET client/payments/\(paymentID)", fixture: "payment_success")
        assertSuccess(try await engine(merchantID: "merchant.test").pay(body: ["product_id": "p1"], method: applePayMethod, details: .init()))
        let request = applePay.requests[0]
        XCTAssertEqual([request.merchantID, request.label, request.currency, request.country], ["merchant.test", "Acme", "USD", "DE"])
        XCTAssertEqual(request.amount, 25)
        XCTAssertEqual(applePay.completedWith, true)
        let token = String(data: transport.requests(to: "POST tokens")[0].httpBody!, encoding: .utf8)!
        XCTAssertTrue(token.contains("pk_token_transaction_id=tx1") && token.contains("pk_token_payment_network=Visa"))
        XCTAssertEqual(transport.requests(to: "POST tokens")[0].value(forHTTPHeaderField: "Authorization"), "Bearer pk_test_stripe")
        let confirm = String(data: transport.requests(to: "POST payment_intents/pi_3Abc/confirm")[0].httpBody!, encoding: .utf8)!
        XCTAssertEqual(confirm, "client_secret=pi_3Abc_secret_xyz&payment_method=pm_1")
        XCTAssertEqual(transport.body(of: transport.requests(to: "POST client/payments")[0])["method"] as? String, "apple_pay")
    }

    func testApplePayProcessingIsLeftToTheBackendPoll() async throws {
        grantAfterBefore()
        stubStripe(intentStatus: "processing")
        transport.stub("GET client/payments/\(paymentID)", fixture: "payment_success")
        assertSuccess(try await engine(merchantID: "merchant.test").pay(body: ["product_id": "p1"], method: applePayMethod, details: .init()))
        XCTAssertEqual(applePay.completedWith, true)
    }

    func testApplePayCancelled() async throws {
        stubStripe()
        applePay.cancels = true
        let result = try await engine(merchantID: "merchant.test").pay(body: ["product_id": "p1"], method: applePayMethod, details: .init())
        guard case .cancelled = result else { return XCTFail("expected cancelled, got \(result)") }
        XCTAssertTrue(transport.requests(to: "POST tokens").isEmpty)
    }

    func testApplePayConfirmFailure() async throws {
        stubStripe()
        transport.stub("POST payment_methods", .json(402, Data(#"{"error":{"code":"card_declined","message":"Declined"}}"#.utf8)))
        let result = try await engine(merchantID: "merchant.test").pay(body: ["product_id": "p1"], method: applePayMethod, details: .init())
        guard case .failed = result else { return XCTFail("expected failed, got \(result)") }
        XCTAssertEqual(applePay.completedWith, false)
        XCTAssertTrue(transport.requests(to: "POST payment_intents/pi_3Abc/confirm").isEmpty)
    }

    func testApplePayRequiresActionFails() async throws {
        stubStripe(intentStatus: "requires_action")
        let result = try await engine(merchantID: "merchant.test").pay(body: ["product_id": "p1"], method: applePayMethod, details: .init())
        guard case .failed = result else { return XCTFail("expected failed, got \(result)") }
        XCTAssertEqual(applePay.completedWith, false)
    }

    func testMobileMoneyMethodsDecode() async throws {
        transport.stub("GET client/payment_methods", fixture: "payment_methods_kes")
        let methods = try await engine().paymentMethods(currency: "KES", country: nil)
        XCTAssertEqual(methods.first?.fields, [.init(name: "phone", required: true)])
        XCTAssertEqual(methods.first?.completes, "await_customer")
    }

    func testCancelSubscriptionUsesTheResponseBody() async throws {
        transport.stub("POST client/subscriptions/50a26ef2/cancel", fixture: "cancel_ok")
        let info = try await engine().cancelSubscription(id: "50a26ef2")
        XCTAssertEqual(info.externalCustomerId, "user_1")
        XCTAssertEqual(info.entitlements.active["pro"]?.willRenew, false)
        XCTAssertTrue(transport.requests(to: "GET client/customer").isEmpty)
    }

    func testCancelStoreBilledSubscription() async throws {
        transport.stub("POST client/subscriptions/s1/cancel", status: 409, fixture: "error_store_billed_subscription")
        do { _ = try await engine().cancelSubscription(id: "s1"); XCTFail() } catch let error as TinkerError {
            XCTAssertEqual(error.apiCode, "STORE_BILLED_SUBSCRIPTION")
            XCTAssertTrue(error.localizedDescription.contains("showManageSubscriptions"))
        }
    }
}

func decodeMethod(_ json: String) -> PaymentMethod {
    try! JSONDecoder().decode(PaymentMethod.self, from: Data(json.utf8))
}
