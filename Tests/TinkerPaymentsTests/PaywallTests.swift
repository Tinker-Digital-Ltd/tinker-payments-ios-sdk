import XCTest
@testable import TinkerPayments

private struct Envelope<T: Decodable>: Decodable { let data: T }

@MainActor
final class PaywallModelTests: XCTestCase {
    private var offering: Offering!

    override func setUp() async throws {
        let data = try TinkerJSON.decoder.decode(Envelope<CustomerOfferings>.self, from: fixture("offerings")).data
        offering = data.offerings[0]
        for index in offering.packages.indices { offering.packages[index].offeringIdentifier = offering.identifier }
    }

    private func available(_ ids: String...) {
        for index in offering.packages.indices { offering.packages[index].isTestStore = ids.contains(offering.packages[index].identifier) }
    }

    private func customer(_ name: String, product: String? = nil) throws -> CustomerInfo {
        var text = String(decoding: fixture(name), as: UTF8.self)
        if let product { text = text.replacingOccurrences(of: "plan_monthly", with: product) }
        return try TinkerJSON.decoder.decode(Envelope<CustomerInfo>.self, from: Data(text.utf8)).data
    }

    private func model(
        purchase: @escaping @Sendable (Package) async throws -> PurchaseResult = { _ in .userCancelled },
        restore: @escaping @Sendable () async throws -> CustomerInfo = { throw URLError(.badURL) }
    ) -> PaywallModel {
        PaywallModel(offering: offering, purchase: purchase, restore: restore)
    }

    func testRowsShowNamePriceAndPeriodForAvailablePackagesOnly() {
        available("monthly", "web_only")
        let rows = model().rows
        XCTAssertEqual(rows.map(\.id), ["monthly", "web_only"])
        XCTAssertEqual(rows[0].name, "Pro monthly")
        XCTAssertEqual(rows[0].price, 9.99.formatted(.currency(code: "USD")))
        XCTAssertEqual(rows[0].period, "per month")
        XCTAssertEqual(rows[1].period, "Access for 7 days")
    }

    func testPeriodWording() {
        XCTAssertEqual(periods(["annual", "quarterly", "semi-annual", "weekly"]), ["per year", "per quarter", "per 6 months", "per week"])
        XCTAssertEqual(access("P1D"), "Access for 1 day")
        XCTAssertEqual(access("PT12H"), "Access for 12 hours")
        XCTAssertEqual(access(nil), "Lifetime access")
    }

    private func periods(_ values: [String]) -> [String] {
        values.map { value in
            try! TinkerJSON.decoder.decode(Package.self, from: Data(#"{"identifier":"x","billing_period":"\#(value)","product":\#(productJSON(nil))}"#.utf8)).periodDescription
        }
    }

    private func access(_ period: String?, type: String? = nil) -> String {
        try! TinkerJSON.decoder.decode(Package.self, from: Data(#"{"identifier":"x","product":\#(productJSON(period, type))}"#.utf8)).periodDescription
    }

    private func productJSON(_ period: String?, _ type: String? = nil) -> String {
        #"{"id":"p","type":"one_time","name":"P","price":1,"currency":"USD","access_period":\#(period.map { "\"\($0)\"" } ?? "null"),"product_type":\#(type.map { "\"\($0)\"" } ?? "null"),"store_product_ids":{},"is_active":true,"created_at":"2026-12-01T09:30:00Z"}"#
    }

    func testConsumableWithoutAccessPeriodShowsThePriceAloneAndOthersKeepTheirWording() {
        XCTAssertEqual(access(nil, type: "consumable"), "")
        XCTAssertEqual(access(nil, type: "non_consumable"), "Lifetime access")
        XCTAssertEqual(access("P7D", type: "consumable"), "Access for 7 days")
    }

    func testTitleAndSubtitleComeFromMetadataOnly() throws {
        available("monthly")
        XCTAssertEqual(model().name, "Default")
        XCTAssertNil(model().title)
        let withMeta = try TinkerJSON.decoder.decode(Offering.self, from: Data(#"{"identifier":"d","display_name":"Default","metadata":{"title":"Go Pro","subtitle":"Everything unlocked"},"packages":[]}"#.utf8))
        let shown = PaywallModel(offering: withMeta, purchase: { _ in .userCancelled }, restore: { throw URLError(.badURL) })
        XCTAssertEqual(shown.title, "Go Pro")
        XCTAssertEqual(shown.subtitle, "Everything unlocked")
    }

    func testPurchaseClosesWithTheCustomerInfo() async throws {
        available("monthly")
        let info = try customer("customer_pro")
        let model = model(purchase: { _ in .success(info) })
        let box = ResultBox()
        model.onClose = { box.add($0) }
        await model.buy("monthly")
        XCTAssertEqual(model.state, .closed(.purchased(info)))
        XCTAssertEqual(box.all, [.purchased(info)])
    }

    func testBuyingPassesThePackageToThePurchaseFlowAndShowsProgress() async throws {
        available("monthly")
        let seen = ResultBox()
        let model = model(purchase: { _ in
            seen.add(.dismissed)
            try await Task.sleep(nanoseconds: 100_000_000)
            return .userCancelled
        })
        let task = Task { await model.buy("monthly") }
        await eventually { seen.all.count == 1 }
        XCTAssertEqual(model.state, .purchasing("monthly"))
        XCTAssertTrue(model.isBusy)
        await model.buy("monthly")
        XCTAssertEqual(seen.all.count, 1)
        await task.value
        XCTAssertEqual(model.state, .idle)
    }

    func testUserCancelKeepsThePaywallOpen() async {
        available("monthly")
        let model = model(purchase: { _ in .userCancelled })
        await model.buy("monthly")
        XCTAssertEqual(model.state, .idle)
        XCTAssertNil(model.message)
    }

    func testFailureShowsTheMessageAndAllowsRetry() async throws {
        available("monthly")
        let info = try customer("customer_pro")
        let attempts = ResultBox()
        let model = model(purchase: { _ in
            attempts.add(.dismissed)
            if attempts.all.count == 1 { throw TinkerError.unverifiedTransaction }
            return .success(info)
        })
        await model.buy("monthly")
        XCTAssertEqual(model.state, .failed(TinkerError.unverifiedTransaction.localizedDescription))
        XCTAssertEqual(model.message, TinkerError.unverifiedTransaction.localizedDescription)
        await model.buy("monthly")
        XCTAssertEqual(model.state, .closed(.purchased(info)))
    }

    func testPendingPurchaseStaysOpenWithAMessage() async {
        available("monthly")
        let model = model(purchase: { _ in .pending })
        await model.buy("monthly")
        XCTAssertNotNil(model.message)
        XCTAssertFalse(model.isBusy)
    }

    func testRestoreWithAnEntitlementTheOfferingGrantsCloses() async throws {
        available("monthly")
        let info = try customer("customer_pro", product: "com.acme.pro.monthly")
        let model = model(restore: { info })
        await model.restorePurchases()
        XCTAssertEqual(model.state, .closed(.restored(info)))
    }

    func testRestoreWithoutAnEntitlementSaysNothingWasFound() async throws {
        available("monthly")
        let unrelated = try customer("customer_pro")
        for info in [unrelated, try customer("customer")] {
            let model = model(restore: { info })
            await model.restorePurchases()
            XCTAssertEqual(model.state, .failed("No purchases to restore were found."))
        }
    }

    func testRestoreFailureShowsTheMessage() async {
        available("monthly")
        let model = model(restore: { throw TinkerError.unverifiedTransaction })
        await model.restorePurchases()
        XCTAssertEqual(model.message, TinkerError.unverifiedTransaction.localizedDescription)
    }

    func testDismissClosesOnceWithDismissed() {
        available("monthly")
        let model = model()
        let box = ResultBox()
        model.onClose = { box.add($0) }
        model.dismiss()
        model.dismiss()
        XCTAssertEqual(model.state, .closed(.dismissed))
        XCTAssertEqual(box.all, [.dismissed])
    }

    func testAPurchaseFinishingAfterDismissDoesNotReopen() async throws {
        available("monthly")
        let model = model(purchase: { _ in try await Task.sleep(nanoseconds: 100_000_000); return .userCancelled })
        let task = Task { await model.buy("monthly") }
        await eventually { model.isBusy }
        model.dismiss()
        await task.value
        XCTAssertEqual(model.state, .closed(.dismissed))
    }
}

final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [PaywallResult] = []
    func add(_ item: PaywallResult) { lock.withLock { items.append(item) } }
    var all: [PaywallResult] { lock.withLock { items } }
}

final class PaywallEngineTests: XCTestCase {
    private var transport: StubTransport!
    private var store: FakeStore!
    private var paywall: FakePaywall!
    private var testStore: FakeTestStore!

    override func setUp() {
        transport = StubTransport()
        store = FakeStore()
        paywall = FakePaywall()
        testStore = FakeTestStore()
        transport.stub("GET client/customer", fixture: "customer")
        transport.stub("GET client/offerings", fixture: "offerings")
        transport.stub("POST client/store_products", fixture: "store_products")
        transport.stub("POST client/purchases", fixture: "customer_pro")
        transport.stub("POST client/purchases/restore", fixture: "customer_pro")
    }

    private func engine(key: String = "pk_test_abc") -> Engine {
        makeEngine(transport, store, paywall: paywall, publicKey: key, testStore: testStore)
    }

    private func code(_ error: Error) -> String? { (error as? TinkerError)?.apiCode }

    func testAnonymousCustomerBuysATestStorePackageAndThePaywallReturnsPurchased() async throws {
        testStore.choice = .purchase
        let engine = engine()
        let task = Task { try await engine.presentPaywall(offering: nil) }
        await eventually { self.paywall.shown == 1 }
        let model = await paywall.model!
        let rows = await model.rows
        XCTAssertEqual(rows.map(\.id), ["monthly", "annual", "web_only"])
        await model.buy("monthly")
        guard case .purchased(let info) = try await task.value else { return XCTFail("expected purchased") }
        XCTAssertNotNil(info.entitlements.active["pro_plus"])
        XCTAssertEqual(testStore.asked.map(\.identifier), ["monthly"])
        XCTAssertEqual(transport.body(of: transport.requests(to: "POST client/purchases")[0])["package"] as? String, "monthly")
    }

    func testTestStoreFailureReadsWithoutTheStoreKitPrefixAndRealFailuresKeepIt() async throws {
        testStore.choice = .fail
        let engine = engine()
        let package = try await loadPackage("monthly", engine: engine, transport: transport)
        do { _ = try await engine.purchase(package); XCTFail("expected error") } catch {
            XCTAssertEqual(error.localizedDescription, "The test purchase of Pro monthly was failed on purpose in the Tinker test store.")
        }
        XCTAssertTrue(TinkerError.store(underlying: URLError(.badURL)).localizedDescription.hasPrefix("StoreKit failed: "))
    }

    func testUnavailablePackagesAreNotBuyable() async throws {
        let engine = engine(key: "pk_live_abc")
        do { _ = try await engine.presentPaywall(offering: nil); XCTFail("expected error") } catch { XCTAssertEqual(code(error), "OFFERING_UNAVAILABLE") }
        XCTAssertEqual(paywall.shown, 0)
    }

    func testMissingOfferingFailsBeforeShowingAnything() async throws {
        let engine = engine()
        do { _ = try await engine.presentPaywall(offering: "nope"); XCTFail("expected error") } catch {
            XCTAssertEqual(code(error), "OFFERING_UNAVAILABLE")
            XCTAssertTrue(error.localizedDescription.contains("nope"))
        }
        transport.stub("GET client/offerings", .json(200, Data(#"{"success":true,"data":{"current_offering_identifier":null,"offerings":[]}}"#.utf8)))
        let fresh = self.engine()
        do { _ = try await fresh.presentPaywall(offering: nil); XCTFail("expected error") } catch { XCTAssertEqual(code(error), "OFFERING_UNAVAILABLE") }
        XCTAssertEqual(paywall.shown, 0)
    }

    func testDismissReturnsDismissedAndFreesTheSlot() async throws {
        let engine = engine()
        let task = Task { try await engine.presentPaywall(offering: "default") }
        await eventually { self.paywall.shown == 1 }
        await paywall.model!.dismiss()
        let result = try await task.value
        XCTAssertEqual(result, .dismissed)
        let again = Task { try await engine.presentPaywall(offering: nil) }
        await eventually { self.paywall.shown == 2 }
        await paywall.model!.dismiss()
        _ = try await again.value
    }

    func testSecondPaywallWhileOneIsShowingFailsWithPresentationInProgress() async throws {
        let engine = engine()
        let first = Task { try await engine.presentPaywall(offering: nil) }
        await eventually { self.paywall.shown == 1 }
        do { _ = try await engine.presentPaywall(offering: nil); XCTFail("expected error") } catch { XCTAssertEqual(code(error), "PRESENTATION_IN_PROGRESS") }
        await paywall.model!.dismiss()
        _ = try await first.value
    }

    func testNoWindowFailsWithPresentationUnavailableAndLeavesNothingStuck() async throws {
        paywall.error = TinkerError.noWindow
        let engine = engine()
        do { _ = try await engine.presentPaywall(offering: nil); XCTFail("expected error") } catch { XCTAssertEqual(code(error), "PRESENTATION_UNAVAILABLE") }
        paywall.error = nil
        let task = Task { try await engine.presentPaywall(offering: nil) }
        await eventually { self.paywall.shown == 1 }
        await paywall.model!.dismiss()
        _ = try await task.value
    }
}
