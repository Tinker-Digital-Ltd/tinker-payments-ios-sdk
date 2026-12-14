import XCTest
@testable import TinkerPayments

final class EngineTests: XCTestCase {
    private var recorder: Recorder!
    private var transport: StubTransport!
    private var store: FakeStore!

    override func setUp() {
        recorder = Recorder()
        transport = StubTransport(recorder: recorder)
        store = FakeStore(recorder: recorder)
        transport.stub("GET client/customer", fixture: "customer")
        transport.stub("POST client/purchases", fixture: "customer_pro")
        transport.stub("POST client/purchases/restore", fixture: "customer_pro")
        transport.stub("POST client/login", fixture: "customer_pro")
        transport.stub("POST client/attributes", fixture: "customer_pro")
        transport.stub("GET client/offerings", fixture: "offerings")
        transport.stub("POST client/store_products", fixture: "store_products")
    }

    private func header(_ request: URLRequest, _ name: String) -> String? { request.value(forHTTPHeaderField: name) }

    func testAnonymousIDIsCreatedOnceAndPersisted() async throws {
        let defaults = makeDefaults()
        _ = try await makeEngine(transport, store, defaults: defaults).customerInfo()
        _ = try await makeEngine(transport, store, defaults: defaults).customerInfo()
        let ids = transport.requests(to: "GET client/customer").map { header($0, "X-Anonymous-Id") }
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(ids[0], ids[1])
        XCTAssertTrue(ids[0]!.hasPrefix("$anonymous:"))
        XCTAssertEqual(ids[0], ids[0]!.lowercased())
        XCTAssertNotNil(UUID(uuidString: String(ids[0]!.dropFirst("$anonymous:".count))))
    }

    func testLogInMergesThenUsesTheTokenOnly() async throws {
        let engine = makeEngine(transport, store)
        _ = try await engine.customerInfo()
        _ = try await engine.logIn(customerToken: "tok")
        _ = try await engine.customerInfo()
        let anonymous = header(transport.requests(to: "GET client/customer")[0], "X-Anonymous-Id")
        let login = transport.requests(to: "POST client/login")[0]
        XCTAssertEqual(header(login, "Authorization"), "Bearer tok")
        XCTAssertEqual(header(login, "X-Anonymous-Id"), anonymous)
        let afterLogin = transport.requests(to: "GET client/customer")[1]
        XCTAssertEqual(header(afterLogin, "Authorization"), "Bearer tok")
        XCTAssertNil(header(afterLogin, "X-Anonymous-Id"))
    }

    func testFailedLogInKeepsAnonymousIdentity() async throws {
        transport.stub("POST client/login", status: 401, fixture: "error_invalid_transaction")
        let engine = makeEngine(transport, store)
        do { _ = try await engine.logIn(customerToken: "bad"); XCTFail("expected error") } catch TinkerError.api {}
        _ = try await engine.customerInfo()
        XCTAssertNil(header(transport.requests(to: "GET client/customer")[0], "Authorization"))
    }

    func testLogOutStartsNewAnonymousCustomer() async throws {
        let engine = makeEngine(transport, store)
        _ = try await engine.customerInfo()
        _ = try await engine.logIn(customerToken: "tok")
        await engine.logOut()
        _ = try await engine.customerInfo()
        let requests = transport.requests(to: "GET client/customer")
        XCTAssertNil(header(requests[1], "Authorization"))
        XCTAssertNotNil(header(requests[1], "X-Anonymous-Id"))
        XCTAssertNotEqual(header(requests[0], "X-Anonymous-Id"), header(requests[1], "X-Anonymous-Id"))
    }

    func testCustomerInfoOfflineReturnsLastKnown() async throws {
        let engine = makeEngine(transport, store)
        let online = try await engine.customerInfo()
        transport.stub("GET client/customer", .failure(URLError(.notConnectedToInternet)))
        let offline = try await engine.customerInfo()
        XCTAssertEqual(online, offline)
    }

    func testCustomerInfoOfflineWithoutCacheThrowsNetwork() async throws {
        transport.stub("GET client/customer", .failure(URLError(.notConnectedToInternet)))
        do { _ = try await makeEngine(transport, store).customerInfo(); XCTFail("expected error") } catch TinkerError.network {}
    }

    func testCacheDoesNotLeakAcrossLogOut() async throws {
        let engine = makeEngine(transport, store)
        _ = try await engine.customerInfo()
        await engine.logOut()
        transport.stub("GET client/customer", .failure(URLError(.notConnectedToInternet)))
        do { _ = try await engine.customerInfo(); XCTFail("expected error") } catch TinkerError.network {}
    }

    func testUpdatesPublishedOnlyOnChange() async throws {
        let published = Recorder()
        let engine = makeEngine(transport, store, publish: { published.add($0.externalCustomerId) })
        _ = try await engine.customerInfo()
        _ = try await engine.customerInfo()
        XCTAssertEqual(published.all.count, 1)
        transport.stub("GET client/customer", fixture: "customer_pro")
        _ = try await engine.customerInfo()
        XCTAssertEqual(published.all, ["$anonymous:6f1c1c3e-0f4b-4d8a-9a3e-2b7f6c0d9a11", "user_42"])
    }

    func testEntitlementOfflineUsesCacheAndExpiry() async throws {
        transport.stub("GET client/customer", fixture: "customer_pro")
        let before = ISO8601DateFormatter().date(from: "2026-12-14T00:00:00Z")!
        let after = ISO8601DateFormatter().date(from: "2026-12-21T00:00:00Z")!
        let early = makeEngine(transport, store, defaults: makeDefaults(), now: { before })
        _ = try await early.customerInfo()
        for id in ["pro_plus", "other"] { transport.stub("GET client/entitlements/\(id)", .failure(URLError(.notConnectedToInternet))) }
        let active = try await early.entitlement("pro_plus")
        XCTAssertTrue(active.isActive)

        let late = makeEngine(transport, store, defaults: makeDefaults(), now: { after })
        _ = try await late.customerInfo()
        let expired = try await late.entitlement("pro_plus")
        XCTAssertFalse(expired.isActive)
        let unknown = try await late.entitlement("other")
        XCTAssertFalse(unknown.isActive)
    }

    func testEntitlementOnline() async throws {
        transport.stub("GET client/entitlements/pro plus", fixture: "entitlement")
        let status = try await makeEngine(transport, store).entitlement("pro plus")
        XCTAssertTrue(status.isActive)
    }

    func testSetAttributesBody() async throws {
        let engine = makeEngine(transport, store)
        _ = try await engine.logIn(customerToken: "tok")
        _ = try await engine.setAttributes(["email": "a@b.c", "gone": nil])
        let body = transport.body(of: transport.requests(to: "POST client/attributes")[0])["attributes"] as! [String: Any]
        XCTAssertEqual(body["email"] as? String, "a@b.c")
        XCTAssertTrue(body["gone"] is NSNull)
    }

    func testPurchasePostsBeforeFinishWithTokenAndOffering() async throws {
        let engine = makeEngine(transport, store)
        let package = try await loadPackage("monthly", engine: engine, transport: transport)
        store.outcome = .purchased(store.transaction(jws: "jws-A"))
        let result = try await engine.purchase(package)

        guard case .success(let info) = result else { return XCTFail("expected success") }
        XCTAssertTrue(info.entitlements.active.keys.contains("pro_plus"))
        let events = recorder.all.filter { $0 == "http POST client/purchases" || $0.hasPrefix("finish") }
        XCTAssertEqual(events, ["http POST client/purchases", "finish jws-A"])
        XCTAssertEqual(store.purchased[0].productID, "com.acme.pro.monthly")
        XCTAssertEqual(store.purchased[0].token, UUID(uuidString: "6f1c1c3e-0f4b-4d8a-9a3e-2b7f6c0d9a11"))
        let body = transport.body(of: transport.requests(to: "POST client/purchases")[0])
        XCTAssertEqual(body["store"] as? String, "APP_STORE")
        XCTAssertEqual(body["signed_transaction"] as? String, "jws-A")
        XCTAssertEqual(body["presented_offering_id"] as? String, "default")
    }

    func testPurchaseNotFinishedWhenBackendRefuses() async throws {
        transport.stub("POST client/purchases", status: 409, fixture: "error_account_mismatch")
        let engine = makeEngine(transport, store)
        let package = try await loadPackage("monthly", engine: engine, transport: transport)
        store.outcome = .purchased(store.transaction())
        do {
            _ = try await engine.purchase(package)
            XCTFail("expected error")
        } catch TinkerError.api(let code, _, _, let requestID, _) {
            XCTAssertEqual(code, "ACCOUNT_TOKEN_MISMATCH")
            XCTAssertEqual(requestID, "req_456")
        }
        XCTAssertFalse(recorder.all.contains { $0.hasPrefix("finish") })
    }

    func testPermanentlyInvalidTransactionsAreFinished() async throws {
        for (status, name) in [(400, "error_invalid_transaction"), (400, "error_bundle_mismatch")] {
            let recorder = Recorder()
            let transport = StubTransport(recorder: recorder)
            let store = FakeStore(recorder: recorder)
            transport.stub("GET client/customer", fixture: "customer")
            transport.stub("POST client/purchases", status: status, fixture: name)
            let engine = makeEngine(transport, store)
            let package = try await loadPackage("monthly", engine: engine, transport: transport)
            store.outcome = .purchased(store.transaction(jws: name))
            do { _ = try await engine.purchase(package); XCTFail("expected error") } catch TinkerError.api {}
            XCTAssertTrue(recorder.all.contains("finish \(name)"), name)
        }
    }

    func testRetryableAndOtherCustomerRefusalsStayUnfinished() async throws {
        for (status, name) in [(502, "error_store_unavailable"), (409, "error_account_mismatch")] {
            transport.stub("POST client/purchases", status: status, fixture: name)
            let engine = makeEngine(transport, store)
            await engine.start()
            store.emit(store.transaction(jws: name))
            await eventually { transport.requests(to: "POST client/purchases").count >= 1 }
            try await Task.sleep(nanoseconds: 100_000_000)
            await engine.stop()
        }
        XCTAssertFalse(recorder.all.contains { $0.hasPrefix("finish") })
    }

    func testListenerFinishesPermanentlyInvalidTransaction() async throws {
        transport.stub("POST client/purchases", status: 400, fixture: "error_invalid_transaction")
        let engine = makeEngine(transport, store)
        await engine.start()
        store.emit(store.transaction(jws: "never-valid"))
        await eventually { recorder.all.contains("finish never-valid") }
        await engine.stop()
    }

    func testTokenSurvivesRelaunchAndLogOutClearsIt() async throws {
        let tokens = InMemoryTokenStore()
        let defaults = makeDefaults()
        _ = try await makeEngine(transport, store, defaults: defaults, tokens: tokens).logIn(customerToken: "tok")
        XCTAssertEqual(tokens.load(), "tok")

        let relaunched = makeEngine(transport, store, defaults: defaults, tokens: tokens)
        _ = try await relaunched.customerInfo()
        let request = transport.requests(to: "GET client/customer")[0]
        XCTAssertEqual(header(request, "Authorization"), "Bearer tok")
        XCTAssertNil(header(request, "X-Anonymous-Id"))

        await relaunched.logOut()
        XCTAssertNil(tokens.load())
        _ = try await relaunched.customerInfo()
        XCTAssertNil(header(transport.requests(to: "GET client/customer")[1], "Authorization"))
    }

    func testListenerAtLaunchUsesRestoredToken() async throws {
        let engine = makeEngine(transport, store, tokens: InMemoryTokenStore("tok"))
        await engine.start()
        store.emit(store.transaction(jws: "launch"))
        await eventually { recorder.all.contains("finish launch") }
        XCTAssertEqual(header(transport.requests(to: "POST client/purchases")[0], "Authorization"), "Bearer tok")
        await engine.stop()
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
        var count: Int { lock.withLock { value } }
    }

    func testTokenProviderIsCalledOnceAndRequestRetriedOnce() async throws {
        let counter = Counter()
        let engine = makeEngine(transport, store)
        _ = try await engine.logIn(tokenProvider: { "tok\(counter.next())" })
        transport.stubSequence("GET client/customer", [.json(401, fixture("error_unauthorized"))])
        _ = try await engine.customerInfo()
        let requests = transport.requests(to: "GET client/customer")
        XCTAssertEqual(requests.map { header($0, "Authorization") }, ["Bearer tok1", "Bearer tok2"])
        XCTAssertEqual(counter.count, 2)
    }

    func testSecondUnauthorizedIsNotRetried() async throws {
        let counter = Counter()
        let engine = makeEngine(transport, store)
        _ = try await engine.logIn(tokenProvider: { "tok\(counter.next())" })
        transport.stub("GET client/customer", status: 401, fixture: "error_unauthorized")
        do { _ = try await engine.customerInfo(); XCTFail("expected error") } catch TinkerError.api(_, _, let status, _, _) {
            XCTAssertEqual(status, 401)
        }
        XCTAssertEqual(transport.requests(to: "GET client/customer").count, 2)
        XCTAssertEqual(counter.count, 2)
    }

    func testFixedTokenIsNotRefreshed() async throws {
        let engine = makeEngine(transport, store)
        _ = try await engine.logIn(customerToken: "tok")
        transport.stub("GET client/customer", status: 401, fixture: "error_unauthorized")
        do { _ = try await engine.customerInfo(); XCTFail("expected error") } catch TinkerError.api {}
        XCTAssertEqual(transport.requests(to: "GET client/customer").count, 1)
    }

    func testAnonymousUnauthorizedIsNotRetried() async throws {
        transport.stub("GET client/customer", status: 401, fixture: "error_unauthorized")
        do { _ = try await makeEngine(transport, store).customerInfo(); XCTFail("expected error") } catch TinkerError.api {}
        XCTAssertEqual(transport.requests(to: "GET client/customer").count, 1)
    }

    func testLogInProviderRetriesLoginOnce() async throws {
        let counter = Counter()
        transport.stubSequence("POST client/login", [.json(401, fixture("error_unauthorized"))])
        let engine = makeEngine(transport, store)
        _ = try await engine.logIn(tokenProvider: { "tok\(counter.next())" })
        XCTAssertEqual(transport.requests(to: "POST client/login").map { header($0, "Authorization") }, ["Bearer tok1", "Bearer tok2"])
    }

    func testPurchaseCancelledAndPendingSendNothing() async throws {
        let engine = makeEngine(transport, store)
        let package = try await loadPackage("monthly", engine: engine, transport: transport)
        store.outcome = .cancelled
        guard case .userCancelled = try await engine.purchase(package) else { return XCTFail("expected cancel") }
        store.outcome = .pending
        guard case .pending = try await engine.purchase(package) else { return XCTFail("expected pending") }
        XCTAssertTrue(transport.requests(to: "POST client/purchases").isEmpty)
    }

    func testUnverifiedPurchaseIsRejectedAndNotFinished() async throws {
        let engine = makeEngine(transport, store)
        let package = try await loadPackage("monthly", engine: engine, transport: transport)
        store.outcome = .purchased(store.transaction(verified: false))
        do { _ = try await engine.purchase(package); XCTFail("expected error") } catch TinkerError.unverifiedTransaction {}
        XCTAssertTrue(transport.requests(to: "POST client/purchases").isEmpty)
        XCTAssertFalse(recorder.all.contains { $0.hasPrefix("finish") })
    }

    func testPackageWithoutAppStoreProductIsUnavailable() async throws {
        let engine = makeEngine(transport, store)
        let package = try await loadPackage("web_only", engine: engine, transport: transport)
        XCTAssertFalse(package.isAvailable)
        do { _ = try await engine.purchase(package); XCTFail("expected error") } catch TinkerError.productUnavailable(let id, let name) {
            XCTAssertNil(id)
            XCTAssertEqual(name, "web_only")
        }
    }

    func testRestorePostsOnlyVerifiedTransactions() async throws {
        store.entitlements = [store.transaction(jws: "ok-1"), store.transaction(verified: false, jws: "bad"), store.transaction(jws: "ok-2")]
        let info = try await makeEngine(transport, store).restorePurchases()
        XCTAssertEqual(info.externalCustomerId, "user_42")
        let body = transport.body(of: transport.requests(to: "POST client/purchases/restore")[0])
        XCTAssertEqual(body["store"] as? String, "APP_STORE")
        XCTAssertEqual(body["signed_transactions"] as? [String], ["ok-1", "ok-2"])
        XCTAssertFalse(recorder.all.contains { $0.hasPrefix("finish") })
    }

    func testRestoreWithNothingToRestoreJustRefreshes() async throws {
        _ = try await makeEngine(transport, store).restorePurchases()
        XCTAssertTrue(transport.requests(to: "POST client/purchases/restore").isEmpty)
        XCTAssertEqual(transport.requests(to: "GET client/customer").count, 1)
    }

    func testRestoreSendsAtMost100PerRequest() async throws {
        store.entitlements = (0..<150).map { store.transaction(jws: "t\($0)") }
        _ = try await makeEngine(transport, store).restorePurchases()
        let sizes = transport.requests(to: "POST client/purchases/restore").map { (transport.body(of: $0)["signed_transactions"] as! [String]).count }
        XCTAssertEqual(sizes, [100, 50])
    }

    func testListenerPostsThenFinishesUpdates() async throws {
        let engine = makeEngine(transport, store)
        await engine.start()
        store.emit(store.transaction(jws: "renewal"))
        await eventually { recorder.all.contains("finish renewal") }
        let events = recorder.all.filter { $0 == "http POST client/purchases" || $0.hasPrefix("finish") }
        XCTAssertEqual(events, ["http POST client/purchases", "finish renewal"])
        XCTAssertNil(transport.body(of: transport.requests(to: "POST client/purchases")[0])["presented_offering_id"])
        await engine.stop()
    }

    func testListenerLeavesFailedAndUnverifiedUnfinished() async throws {
        transport.stub("POST client/purchases", status: 409, fixture: "error_account_mismatch")
        let engine = makeEngine(transport, store)
        await engine.start()
        store.emit(store.transaction(verified: false, jws: "unverified"))
        store.emit(store.transaction(jws: "refused"))
        await eventually { transport.requests(to: "POST client/purchases").count == 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(transport.requests(to: "POST client/purchases").count, 1)
        XCTAssertFalse(recorder.all.contains { $0.hasPrefix("finish") })
        await engine.stop()
    }

    func testOfferingsFlagMissingProductsAndReportThemOncePerLaunch() async throws {
        let engine = makeEngine(transport, store)
        let offerings = try await engine.offerings()
        let packages = offerings.current!.packages
        XCTAssertEqual(packages.map(\.identifier), ["monthly", "annual", "web_only"])
        XCTAssertEqual(packages.map(\.isAvailable), [false, false, false])
        XCTAssertEqual(packages.map(\.offeringIdentifier), ["default", "default", "default"])
        XCTAssertEqual(offerings.current?.metadata?["headline"], .string("Go Pro"))
        await eventually { transport.requests(to: "POST client/store_products").count == 1 }
        let body = transport.body(of: transport.requests(to: "POST client/store_products")[0])
        XCTAssertEqual(body["store"] as? String, "APP_STORE")
        XCTAssertEqual(body["found"] as? [String], [])
        XCTAssertEqual(body["missing"] as? [String], ["com.acme.pro.monthly", "com.acme.pro.annual"])

        _ = try await engine.offerings()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(transport.requests(to: "POST client/store_products").count, 1)
    }

    func testProductReportFailureDoesNotFailOfferingsAndIsRetried() async throws {
        transport.stub("POST client/store_products", status: 429, fixture: "error_invalid_transaction")
        let engine = makeEngine(transport, store)
        _ = try await engine.offerings()
        await eventually { transport.requests(to: "POST client/store_products").count == 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        _ = try await engine.offerings()
        await eventually { transport.requests(to: "POST client/store_products").count == 2 }
    }
}

final class TestStoreTests: XCTestCase {
    var transport: StubTransport!
    var store: FakeStore!
    var prompt: FakeTestStore!

    override func setUp() {
        transport = StubTransport()
        store = FakeStore()
        prompt = FakeTestStore()
        transport.stub("GET client/customer", fixture: "customer_pro")
        transport.stub("POST client/purchases", fixture: "customer_pro")
    }

    private func engine(key: String = "pk_test_abc") -> Engine {
        makeEngine(transport, store, publicKey: key, testStore: prompt)
    }

    func testPackageWithoutStoreProductIsAvailableAndTestStore() async throws {
        let package = try await loadPackage("monthly", engine: engine(), transport: transport)
        XCTAssertTrue(package.isTestStore)
        XCTAssertTrue(package.isAvailable)
        XCTAssertEqual(package.price, 9.99)
        XCTAssertTrue(package.testStoreMessage.replacingOccurrences(of: ",", with: ".").contains("9.99"))
        XCTAssertTrue(package.testStoreMessage.contains("Pro monthly"))
        XCTAssertTrue(package.testStoreMessage.contains("monthly"))
    }

    func testLiveKeyNeverUsesTestStore() async throws {
        let live = engine(key: "pk_live_abc")
        let package = try await loadPackage("monthly", engine: live, transport: transport)
        XCTAssertFalse(package.isTestStore)
        XCTAssertFalse(package.isAvailable)
        prompt.choice = .purchase
        guard case .userCancelled = try await live.purchase(package) else { return XCTFail("expected cancel") }
        XCTAssertEqual(store.purchased.count, 1)
        XCTAssertTrue(prompt.asked.isEmpty)
        XCTAssertTrue(transport.requests(to: "POST client/purchases").isEmpty)
    }

    func testStoreKitProductNeverUsesTestStore() async throws {
        var package = try await loadPackage("monthly", engine: engine(), transport: transport)
        package.isTestStore = false
        store.outcome = .cancelled
        let result = try await engine().purchase(package)
        guard case .userCancelled = result else { return XCTFail("expected cancel") }
        XCTAssertEqual(store.purchased.count, 1)
        XCTAssertTrue(prompt.asked.isEmpty)
    }

    func testPurchasePostsTestStoreBody() async throws {
        let engine = engine()
        let package = try await loadPackage("monthly", engine: engine, transport: transport)
        prompt.choice = .purchase
        guard case .success(let info) = try await engine.purchase(package) else { return XCTFail("expected success") }
        XCTAssertTrue(info.entitlements.active.keys.contains("pro_plus"))
        let body = transport.body(of: transport.requests(to: "POST client/purchases")[0])
        XCTAssertEqual(body["store"] as? String, "TEST_STORE")
        XCTAssertEqual(body["offering"] as? String, "default")
        XCTAssertEqual(body["package"] as? String, "monthly")
        XCTAssertEqual(body["presented_offering_id"] as? String, "default")
        XCTAssertNil(body["product_id"])
        XCTAssertNil(body["signed_transaction"])
        XCTAssertTrue(store.purchased.isEmpty)
    }

    func testWithoutOfferingSendsProductIDAndFallsBackToProductPrice() async throws {
        let engine = engine()
        var package = try await loadPackage("annual", engine: engine, transport: transport)
        package.offeringIdentifier = ""
        package.price = nil
        package.currency = nil
        XCTAssertTrue(package.testStoreMessage.replacingOccurrences(of: ",", with: ".").contains("79.99"))
        prompt.choice = .purchase
        _ = try await engine.purchase(package)
        let body = transport.body(of: transport.requests(to: "POST client/purchases")[0])
        XCTAssertEqual(body["product_id"] as? String, package.product.id)
        XCTAssertNil(body["offering"])
    }

    func testFailThrowsStoreError() async throws {
        let engine = engine()
        let package = try await loadPackage("monthly", engine: engine, transport: transport)
        prompt.choice = .fail
        do { _ = try await engine.purchase(package); XCTFail("expected error") } catch TinkerError.store {}
        XCTAssertTrue(transport.requests(to: "POST client/purchases").isEmpty)
    }

    func testCancelReturnsUserCancelled() async throws {
        let engine = engine()
        let package = try await loadPackage("monthly", engine: engine, transport: transport)
        prompt.choice = .cancel
        guard case .userCancelled = try await engine.purchase(package) else { return XCTFail("expected cancel") }
        XCTAssertTrue(transport.requests(to: "POST client/purchases").isEmpty)
    }
}
