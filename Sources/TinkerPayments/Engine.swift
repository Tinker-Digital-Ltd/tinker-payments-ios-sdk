import Foundation
import StoreKit
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

typealias TokenProvider = @Sendable () async throws -> String

actor Engine {
    private static let legacyAnonymousIDKey = "com.tinkerpayments.anonymous_id"
    private static let retryDelays: [TimeInterval] = [5, 30, 300]
    private static let customerInfoKey = "com.tinkerpayments.customer_info."
    private static let serverTimeKey = "com.tinkerpayments.server_time."

    let api: APIClient
    private let store: StoreKitClient
    private let defaults: UserDefaults
    let log: Log
    private let now: @Sendable () -> Date
    private let publish: @Sendable (CustomerInfo) -> Void
    private let tokens: TokenStore
    let sheet: PaymentSheet
    let clock: PaymentClock
    let applePay: ApplePaySheet
    let applePayMerchantID: String?
    let paywall: PaywallPresenter
    private let testStore: TestStorePrompt
    private let anonymousIDKey: String
    private var anonymousID: String
    private var identity = 0
    private var retries: [String: Task<Void, Never>] = [:]
    private var loadedToken: String?
    private(set) var token: String? {
        get {
            if loadedToken == nil { loadedToken = tokens.load() }
            return loadedToken
        }
        set { loadedToken = newValue }
    }
    private var refreshing: Task<String, Error>?
    private var parked: [String: Parked] = [:]
    var startKeys: [String: String] = [:]
    var presenting = false

    private struct Parked {
        let transaction: StoreTransaction
        let offering: String?
    }
    private var stopped = false
    private var tokenProvider: TokenProvider?
    private var reportedProducts: Set<String> = []
    private var listener: Task<Void, Never>?
    private var loadedOfferings: CustomerOfferings?
    private var unsent: Set<String> = []
    private var resyncing = false
    private var foregroundObserver: NSObjectProtocol?

    init(
        api: APIClient, store: StoreKitClient, defaults: UserDefaults, tokens: TokenStore, sheet: PaymentSheet, clock: PaymentClock, log: Log,
        applePay: ApplePaySheet = LiveApplePay(), applePayMerchantID: String? = nil, paywall: PaywallPresenter = LivePaywall(),
        testStore: TestStorePrompt = LiveTestStorePrompt(),
        now: @escaping @Sendable () -> Date = { Date() }, publish: @escaping @Sendable (CustomerInfo) -> Void
    ) {
        self.api = api
        self.store = store
        self.defaults = defaults
        self.log = log
        self.now = now
        self.publish = publish
        self.tokens = tokens
        self.sheet = sheet
        self.clock = clock
        self.applePay = applePay
        self.applePayMerchantID = applePayMerchantID
        self.paywall = paywall
        self.testStore = testStore
        anonymousIDKey = Self.legacyAnonymousIDKey + "." + api.publicKey
        if let scoped = defaults.string(forKey: anonymousIDKey) {
            anonymousID = scoped
        } else if let legacy = defaults.string(forKey: Self.legacyAnonymousIDKey) {
            anonymousID = legacy
            defaults.removeObject(forKey: Self.legacyAnonymousIDKey)
        } else {
            anonymousID = Self.newAnonymousID()
        }
        defaults.set(anonymousID, forKey: anonymousIDKey)
    }

    #if canImport(UIKit)
    static let foreground = UIApplication.willEnterForegroundNotification
    #else
    static let foreground = NSApplication.didBecomeActiveNotification
    #endif

    private static func newAnonymousID() -> String { "$anonymous:" + UUID().uuidString.lowercased() }

    func start() {
        guard listener == nil, !stopped else { return }
        let updates = store.updates()
        listener = Task { [weak self] in
            for await transaction in updates { await self?.handleUpdate(transaction) }
        }
        foregroundObserver = NotificationCenter.default.addObserver(forName: Self.foreground, object: nil, queue: nil) { [weak self] _ in
            Task { await self?.resync() }
        }
    }

    private func resync() async {
        guard !resyncing, !stopped else { return }
        resyncing = true
        defer { resyncing = false }
        for transaction in await store.unfinished() where retries[transaction.jws] == nil { await handleUpdate(transaction) }
    }

    func stop() {
        stopped = true
        listener?.cancel()
        listener = nil
        foregroundObserver.map(NotificationCenter.default.removeObserver)
        foregroundObserver = nil
        cancelRetries()
    }

    private func cancelRetries() {
        retries.values.forEach { $0.cancel() }
        retries = [:]
    }

    func logIn(customerToken: String) async throws -> CustomerInfo {
        let info = try await performLogIn(customerToken)
        tokenProvider = nil
        return info
    }

    func logIn(tokenProvider provider: @escaping TokenProvider) async throws -> CustomerInfo {
        let info: CustomerInfo
        do {
            info = try await performLogIn(try await provider())
        } catch let error as TinkerError where error.httpStatus == 401 {
            info = try await performLogIn(try await provider())
        }
        tokenProvider = provider
        return info
    }

    private func performLogIn(_ customerToken: String) async throws -> CustomerInfo {
        let started = identity
        let info: CustomerInfo = try await api.request(
            "POST", "client/login", token: customerToken, anonymousID: anonymousID)
        guard started == identity else { throw CancellationError() }
        token = customerToken
        identity += 1
        loadedOfferings = nil
        tokens.save(customerToken)
        let remembered = remember(info)
        identityChanged()
        return remembered
    }

    func logOut() {
        defaults.removeObject(forKey: Self.customerInfoKey + anonymousID)
        defaults.removeObject(forKey: Self.serverTimeKey + anonymousID)
        token = nil
        tokenProvider = nil
        tokens.save(nil)
        identity += 1
        loadedOfferings = nil
        cancelRetries()
        anonymousID = Self.newAnonymousID()
        defaults.set(anonymousID, forKey: anonymousIDKey)
        identityChanged()
    }

    private func identityChanged() {
        startKeys = [:]
        let items = parked.values
        parked = [:]
        guard !items.isEmpty else { return }
        Task { for item in items { _ = await sync(item.transaction, offering: item.offering) } }
    }

    func customerInfo() async throws -> CustomerInfo {
        do {
            return try await sendCustomer("GET", "client/customer")
        } catch let error as TinkerError {
            guard case .network = error, let cached = cachedCustomerInfo() else { throw error }
            log.debug("Offline: returning the last known customer info")
            return cached
        }
    }

    func entitlement(_ identifier: String) async throws -> EntitlementStatus {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let encoded = identifier.addingPercentEncoding(withAllowedCharacters: allowed) ?? identifier
        do {
            return try await send("GET", "client/entitlements/\(encoded)")
        } catch let error as TinkerError {
            guard case .network = error, let cached = cachedCustomerInfo() else { throw error }
            log.debug("Offline: answering from the last known customer info")
            return cachedEntitlement(identifier, in: cached)
        }
    }

    func setAttributes(_ attributes: [String: String?]) async throws -> CustomerInfo {
        let values = attributes.mapValues { $0 as Any? ?? NSNull() }
        return try await sendCustomer("POST", "client/attributes", body: ["attributes": values])
    }

    func offerings() async throws -> CustomerOfferings {
        let started = identity
        let loaded = try await loadOfferings()
        if started == identity { loadedOfferings = loaded }
        return loaded
    }

    private func loadOfferings() async throws -> CustomerOfferings {
        var result: CustomerOfferings = try await send("GET", "client/offerings")
        var ids: [String] = []
        for case let id? in result.offerings.flatMap(\.packages).map(\.storeProductID) where !ids.contains(id) {
            ids.append(id)
        }
        guard !ids.isEmpty else { return attach([:], to: result) }

        let products: [Product]
        do {
            products = try await store.products(for: ids)
        } catch {
            log.error("The App Store could not be queried for products: \(error.localizedDescription)")
            return attach([:], to: result, appStoreReachable: false)
        }
        let found = Dictionary(products.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        result = attach(found, to: result)
        let missing = ids.filter { found[$0] == nil }
        for package in result.offerings.flatMap(\.packages) where package.storeProductID != nil && package.storeProduct == nil && !package.isTestStore {
            log.error(TinkerError.productUnavailable(productID: package.storeProductID, package: package.identifier).localizedDescription)
        }
        report(found: ids.filter { found[$0] != nil }, missing: missing)
        return result
    }

    func package(offering: String, identifier: String) async throws -> Package? {
        func find(in offerings: CustomerOfferings?) -> Package? {
            offerings?.offerings.first { $0.identifier == offering }?.packages.first { $0.identifier == identifier }
        }
        if let package = find(in: loadedOfferings) { return package }
        return find(in: try await self.offerings())
    }

    func purchase(_ package: Package) async throws -> PurchaseResult {
        if package.isTestStore {
            guard api.publicKey.hasPrefix("pk_test_") else {
                throw TinkerError.productUnavailable(productID: package.storeProductID, package: package.identifier)
            }
            return try await purchaseWithTestStore(package)
        }
        guard let productID = package.storeProductID else {
            throw TinkerError.productUnavailable(productID: nil, package: package.identifier)
        }
        let info: CustomerInfo
        if let cached = cachedCustomerInfo() { info = cached } else { info = try await customerInfo() }
        let accountToken = info.appAccountToken
        switch try await store.purchase(productID: productID, package: package.identifier, appAccountToken: accountToken) {
        case .cancelled:
            return .userCancelled
        case .pending:
            return .pending
        case .purchased(let transaction):
            guard transaction.isVerified else { throw TinkerError.unverifiedTransaction }
            let info: CustomerInfo
            do {
                info = try await post(transaction, offering: package.offeringIdentifier)
            } catch {
                if Self.isIdentityBound(error) {
                    parked[transaction.jws] = Parked(transaction: transaction, offering: package.offeringIdentifier)
                } else if !Self.isRefused(error) {
                    retryLater(transaction, offering: package.offeringIdentifier)
                }
                throw error
            }
            await finish(transaction)
            return .success(info)
        }
    }

    private func purchaseWithTestStore(_ package: Package) async throws -> PurchaseResult {
        log.debug("No App Store product for package \(package.identifier): using the Tinker test store")
        switch try await testStore.ask(package) {
        case .cancel:
            return .userCancelled
        case .fail:
            throw TinkerError.store(underlying: TestStoreFailure(productName: package.product.name))
        case .purchase:
            let body: [String: Any] = [
                "store": "TEST_STORE", "offering": package.offeringIdentifier, "package": package.identifier,
                "presented_offering_id": package.offeringIdentifier
            ]
            return .success(try await sendCustomer("POST", "client/purchases", body: body))
        }
    }

    func presentPaywall(offering identifier: String?) async throws -> PaywallResult {
        try await exclusivelyPresenting {
            let all = try await offerings()
            guard let offering = identifier == nil ? all.current : all.offerings.first(where: { $0.identifier == identifier }) else {
                throw TinkerError.offeringUnavailable(identifier.map { "There is no offering \"\($0)\"." } ?? "There is no current offering.")
            }
            let paywall = paywall
            return try await withCheckedThrowingContinuation { continuation in
                Task { @MainActor in
                    let model = PaywallModel(
                        offering: offering, purchase: { try await self.purchase($0) }, restore: { try await self.restorePurchases() })
                    guard !model.rows.isEmpty else {
                        continuation.resume(throwing: TinkerError.offeringUnavailable("Offering \"\(offering.identifier)\" has no package that can be bought."))
                        return
                    }
                    do {
                        try paywall.present(model) { continuation.resume(returning: $0) }
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    func restorePurchases() async throws -> CustomerInfo {
        for transaction in await store.unfinished() { await handleUpdate(transaction) }
        let signed = await store.currentEntitlements().filter(\.isVerified).map(\.jws)
        guard !signed.isEmpty else { return try await customerInfo() }
        var info: CustomerInfo?
        for start in stride(from: 0, to: signed.count, by: 100) {
            let chunk = Array(signed[start..<min(start + 100, signed.count)])
            info = try await sendCustomer(
                "POST", "client/purchases/restore", body: ["store": "APP_STORE", "signed_transactions": chunk])
        }
        return info!
    }

    private func handleUpdate(_ transaction: StoreTransaction) async {
        guard transaction.isVerified else {
            log.error("Ignoring a transaction update StoreKit could not verify")
            return
        }
        if await sync(transaction, offering: nil) == .retry { retryLater(transaction, offering: nil) }
    }

    private enum SyncResult { case done, retry, parked }

    private func sync(_ transaction: StoreTransaction, offering: String?) async -> SyncResult {
        do {
            _ = try await post(transaction, offering: offering)
            await finish(transaction)
            return .done
        } catch {
            if Self.isRefused(error) && !Self.isIdentityBound(error) {
                unsent.remove(transaction.jws)
                return .done
            }
            if Self.isIdentityBound(error) {
                unsent.remove(transaction.jws)
                log.error("A transaction belongs to another customer; it is sent again after the next sign-in or launch: \(error.localizedDescription)")
                parked[transaction.jws] = Parked(transaction: transaction, offering: offering)
                return .parked
            }
            log.error("Could not send a transaction to Tinker; it is retried: \(error.localizedDescription)")
            return .retry
        }
    }

    private func retryLater(_ transaction: StoreTransaction, offering: String?) {
        let key = transaction.jws
        unsent.insert(key)
        guard retries[key] == nil else { return }
        retries[key] = Task {
            for delay in Self.retryDelays {
                do { try await clock.sleep(delay) } catch { return }
                if Task.isCancelled { break }
                if await sync(transaction, offering: offering) != .retry { break }
            }
            if !Task.isCancelled { retries[key] = nil }
        }
    }

    private static let permanentlyInvalid: Set<String> = ["INVALID_STORE_TRANSACTION", "BUNDLE_ID_MISMATCH"]

    private static let identityBound: Set<String> = ["ACCOUNT_TOKEN_MISMATCH", "TRANSACTION_ALREADY_CLAIMED", "RECEIPT_ALREADY_IN_USE"]

    private static func isIdentityBound(_ error: Error) -> Bool {
        (error as? TinkerError)?.apiCode.map(identityBound.contains) == true
    }

    private static func isPermanent(_ error: Error) -> Bool {
        (error as? TinkerError)?.apiCode.map(permanentlyInvalid.contains) == true
    }

    private static func isRefused(_ error: Error) -> Bool {
        guard !isPermanent(error), let status = (error as? TinkerError)?.httpStatus else { return isPermanent(error) }
        return (400..<500).contains(status) && status != 408 && status != 429
    }

    private func finish(_ transaction: StoreTransaction) async {
        retries.removeValue(forKey: transaction.jws)?.cancel()
        unsent.remove(transaction.jws)
        parked[transaction.jws] = nil
        await transaction.finish()
    }

    private func post(_ transaction: StoreTransaction, offering: String?) async throws -> CustomerInfo {
        var body: [String: Any] = ["store": "APP_STORE", "signed_transaction": transaction.jws]
        if let offering, !offering.isEmpty { body["presented_offering_id"] = offering }
        do {
            return try await sendCustomer("POST", "client/purchases", body: body)
        } catch {
            if Self.isPermanent(error) {
                log.error("Finishing a transaction Tinker will never accept: \(error.localizedDescription)")
                await finish(transaction)
            }
            throw error
        }
    }

    func sendCustomer(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> CustomerInfo {
        let started = identity
        let info: CustomerInfo = try await send(method, path, body: body)
        return started == identity ? remember(info) : info
    }

    func send<T: Decodable & Sendable>(
        _ method: String, _ path: String, body: [String: Any]? = nil, headers: [String: String] = [:]
    ) async throws -> T {
        let started = identity
        let used = token
        do {
            let result: T = try await api.request(method, path, body: body, headers: headers, token: used, anonymousID: used == nil ? anonymousID : nil)
            if !unsent.isEmpty && path != "client/purchases" { Task { await resync() } }
            return result
        } catch let error as TinkerError where error.httpStatus == 401 && used != nil && tokenProvider != nil {
            let fresh = try await refreshedToken(replacing: used!)
            guard started == identity else { throw CancellationError() }
            return try await api.request(method, path, body: body, headers: headers, token: fresh, anonymousID: nil)
        }
    }

    private func refreshedToken(replacing stale: String) async throws -> String {
        if let current = token, current != stale { return current }
        if let refreshing { return try await refreshing.value }
        let started = identity
        let provider = tokenProvider!
        let task = Task { try await provider() }
        refreshing = task
        defer { refreshing = nil }
        let fresh = try await task.value
        guard started == identity else { throw CancellationError() }
        token = fresh
        tokens.save(fresh)
        return fresh
    }

    private func attach(_ products: [String: Product], to offerings: CustomerOfferings, appStoreReachable: Bool = true) -> CustomerOfferings {
        var offerings = offerings
        offerings.offerings = offerings.offerings.map { offering in
            var offering = offering
            offering.packages = offering.packages.map { package in
                var package = package
                package.offeringIdentifier = offering.identifier
                package.storeProduct = package.storeProductID.flatMap { products[$0] }
                package.isTestStore = appStoreReachable && api.publicKey.hasPrefix("pk_test_") && package.storeProduct == nil
                return package
            }
            return offering
        }
        return offerings
    }

    private func report(found: [String], missing: [String]) {
        guard !(found.isEmpty && missing.isEmpty) else { return }
        let key = found.sorted().joined(separator: ",") + "|" + missing.sorted().joined(separator: ",")
        guard reportedProducts.insert(key).inserted else { return }
        let body: [String: Any] = ["store": "APP_STORE", "found": Array(found.prefix(100)), "missing": Array(missing.prefix(100))]
        Task {
            do {
                let _: Received = try await send("POST", "client/store_products", body: body)
            } catch {
                reportedProducts.remove(key)
                log.debug("Could not report store products: \(error.localizedDescription)")
            }
        }
    }

    private struct Received: Decodable { let received: Bool }

    func remember(_ info: CustomerInfo) -> CustomerInfo {
        let previous = cachedCustomerInfo()
        if let data = try? TinkerJSON.encoder.encode(info) {
            defaults.set(data, forKey: Self.customerInfoKey + anonymousID)
        }
        let seen = api.serverClock.latest
        if seen > .distantPast { defaults.set(max(serverTimeFloor(), seen).timeIntervalSince1970, forKey: Self.serverTimeKey + anonymousID) }
        if previous != info { publish(info) }
        return info
    }

    private func cachedCustomerInfo() -> CustomerInfo? {
        defaults.data(forKey: Self.customerInfoKey + anonymousID).flatMap { try? TinkerJSON.decoder.decode(CustomerInfo.self, from: $0) }
    }

    private func serverTimeFloor() -> Date {
        let seconds = defaults.double(forKey: Self.serverTimeKey + anonymousID)
        return seconds > 0 ? Date(timeIntervalSince1970: seconds) : .distantPast
    }

    private func cachedEntitlement(_ identifier: String, in info: CustomerInfo) -> EntitlementStatus {
        guard let status = info.entitlements.all[identifier] else { return Self.inactive(identifier) }
        let current = max(now(), serverTimeFloor())
        defaults.set(current.timeIntervalSince1970, forKey: Self.serverTimeKey + anonymousID)
        let end = [status.expirationDate, status.gracePeriodExpirationDate].compactMap { $0 }.max()
        let stillActive = status.isActive && end.map { $0 > current } != false
        return stillActive ? status : Self.inactive(identifier, from: status)
    }

    private static func inactive(_ identifier: String, from status: EntitlementStatus? = nil) -> EntitlementStatus {
        EntitlementStatus(
            identifier: identifier, isActive: false, willRenew: false, periodType: status?.periodType ?? "NORMAL",
            store: status?.store, productIdentifier: status?.productIdentifier,
            latestPurchaseDate: status?.latestPurchaseDate, originalPurchaseDate: status?.originalPurchaseDate,
            expirationDate: status?.expirationDate, gracePeriodExpirationDate: status?.gracePeriodExpirationDate,
            unsubscribeDetectedAt: status?.unsubscribeDetectedAt, billingIssueDetectedAt: status?.billingIssueDetectedAt,
            isSandbox: status?.isSandbox ?? false)
    }
}
