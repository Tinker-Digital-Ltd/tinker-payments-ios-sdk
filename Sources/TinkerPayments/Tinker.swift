import Foundation

/// Entry point of the SDK. Call `Tinker.configure(publicKey:)` once at app start, then use `Tinker.shared`.
public final class Tinker: @unchecked Sendable {
    public static let shared = Tinker()

    private let lock = NSLock()
    private var engine: Engine?
    let updates = Broadcaster<CustomerInfo>()

    private var configurationError: String?
    private var options: [String?]?

    init() {}

    /// Starts the SDK with an anonymous customer and begins listening for App Store transactions.
    /// `baseURL` overrides the API host, for example `http://localhost:8080` for a local backend.
    /// `applePayMerchantID` turns on Apple Pay in `paymentMethods()` and `pay`.
    /// `paywallBaseURL` overrides the site that hosts the paywall (default `https://tinkerpayments.com`).
    public static func configure(publicKey: String, baseURL: URL? = nil, logLevel: LogLevel = .automatic, applePayMerchantID: String? = nil, paywallBaseURL: URL? = nil) {
        shared.configure(publicKey: publicKey, baseURL: baseURL, logLevel: logLevel, applePayMerchantID: applePayMerchantID, paywallBaseURL: paywallBaseURL)
    }

    func configure(publicKey: String, baseURL: URL?, logLevel: LogLevel, applePayMerchantID: String? = nil, paywallBaseURL: URL? = nil, store: StoreKitClient = LiveStoreKit(), tokens: TokenStore? = nil, sheet: PaymentSheet = LiveSheet(), clock: PaymentClock = LiveClock(), applePay: ApplePaySheet = LiveApplePay(), testStore: TestStorePrompt = LiveTestStorePrompt()) {
        let options = [publicKey, baseURL?.absoluteString, "\(logLevel)", applePayMerchantID, paywallBaseURL?.absoluteString]
        lock.lock()
        let unchanged = engine != nil && self.options == options
        let keyChanged = (self.options?.first ?? nil) != publicKey
        lock.unlock()
        if unchanged { return }
        if keyChanged { updates.reset() }
        guard publicKey.hasPrefix("pk_") else {
            let reason = "The Tinker public key is invalid: it must start with pk_test_ (sandbox) or pk_live_ (live). Copy it from the app's page in the Tinker dashboard."
            Log(level: logLevel).error(reason)
            lock.lock()
            let previous = self.engine
            self.engine = nil
            self.options = nil
            configurationError = reason
            lock.unlock()
            Task { await previous?.stop() }
            return
        }
        let engine = Engine(
            api: APIClient(publicKey: publicKey, baseURL: baseURL), store: store, defaults: .standard,
            tokens: tokens ?? KeychainTokenStore(account: "customer_token." + publicKey),
            sheet: sheet, clock: clock, log: Log(level: logLevel), applePay: applePay, applePayMerchantID: applePayMerchantID, paywallBaseURL: paywallBaseURL, testStore: testStore, publish: { [updates] in updates.send($0) })
        lock.lock()
        let previous = self.engine
        self.engine = engine
        self.options = options
        configurationError = nil
        lock.unlock()
        Task {
            await previous?.stop()
            await engine.start()
        }
    }

    private func current() throws -> Engine {
        lock.lock()
        defer { lock.unlock() }
        guard let engine else { throw TinkerError.notConfigured(reason: configurationError) }
        return engine
    }

    /// Emits the latest known customer info to a new subscriber, then whenever it changes: after a purchase, a restore, a renewal or a refresh.
    public var customerInfoUpdates: AsyncStream<CustomerInfo> { updates.stream() }

    /// Signs in a customer of your own backend. The customer token comes from your server; the anonymous
    /// customer's purchases are merged into it. The token is kept in the Keychain until `logOut()`.
    @discardableResult
    public func logIn(customerToken: String) async throws -> CustomerInfo {
        try await current().logIn(customerToken: customerToken)
    }

    /// Signs in with a token that is fetched from your backend when needed. On a 401 the provider is called once
    /// and the request is retried once. The provider is not persisted: call this again after every app launch.
    @discardableResult
    public func logIn(tokenProvider: @escaping @Sendable () async throws -> String) async throws -> CustomerInfo {
        try await current().logIn(tokenProvider: tokenProvider)
    }

    /// Forgets the signed-in customer and continues as a new anonymous customer. Throws `notConfigured` before `configure`.
    public func logOut() async throws {
        try await current().logOut()
        updates.reset()
    }

    /// Fetches the customer info; offline it returns the last known value.
    public func customerInfo() async throws -> CustomerInfo {
        try await current().customerInfo()
    }

    public func entitlement(_ identifier: String) async throws -> EntitlementStatus {
        try await current().entitlement(identifier)
    }

    public func isEntitled(_ identifier: String) async throws -> Bool {
        try await entitlement(identifier).isActive
    }

    /// Finds a package in the last loaded offerings, loading them if needed. Nil when there is no such package.
    public func package(offering: String, identifier: String) async throws -> Package? {
        try await current().package(offering: offering, identifier: identifier)
    }

    /// Loads the offerings and the App Store products behind them. Packages whose product the App Store
    /// did not return are included with `isAvailable == false`.
    public func offerings() async throws -> CustomerOfferings {
        try await current().offerings()
    }

    /// Sets customer attributes; `nil` deletes one. Needs a signed-in customer (`logIn`).
    @discardableResult
    public func setAttributes(_ attributes: [String: String?]) async throws -> CustomerInfo {
        try await current().setAttributes(attributes)
    }

    /// The Tinker Pay methods (card, mobile money, bank...) available for a currency and country.
    /// `apple_pay` is included when `applePayMerchantID` is set and the device can pay with it; `google_pay` is always left out.
    /// Needs a signed-in customer.
    public func paymentMethods(currency: String? = nil, country: String? = nil) async throws -> [PaymentMethod] {
        try await current().paymentMethods(currency: currency, country: country)
    }

    /// Pays for a package with Tinker Pay. Needs a signed-in customer. Use `purchase(_:)` for digital goods in the app.
    public func pay(_ package: Package, method: PaymentMethod, details: PaymentDetails = .init()) async throws -> PaymentResult {
        try await current().pay(
            body: ["offering": package.offeringIdentifier, "package": package.identifier],
            method: method, details: details)
    }

    /// Opens Tinker's hosted paywall for an offering (`nil`: the current one) in an in-app browser sheet and returns the
    /// refreshed customer info when the customer closes it. Needs a signed-in customer.
    public func presentPaywall(offering: String? = nil) async throws -> CustomerInfo {
        try await current().presentPaywall(offering: offering)
    }

    /// Pays for a Tinker product with Tinker Pay. Needs a signed-in customer.
    public func pay(productID: String, method: PaymentMethod, details: PaymentDetails = .init()) async throws -> PaymentResult {
        try await current().pay(body: ["product_id": productID], method: method, details: details)
    }

    /// Cancels a Tinker-billed subscription at the end of the period. `id` is the `paymentID` of a subscription payment.
    @discardableResult
    public func cancelSubscription(id: String) async throws -> CustomerInfo {
        try await current().cancelSubscription(id: id)
    }

    /// Buys a package: shows the App Store sheet (or, with a `pk_test_` key and no App Store product, the Tinker test store alert), sends the transaction to Tinker, then finishes it.
    public func purchase(_ package: Package) async throws -> PurchaseResult {
        try await current().purchase(package)
    }

    /// Sends the purchases the App Store lists for the user to Tinker.
    @discardableResult
    public func restorePurchases() async throws -> CustomerInfo {
        try await current().restorePurchases()
    }
}

final class Broadcaster<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Value>.Continuation] = [:]
    private var latest: Value?

    func stream() -> AsyncStream<Value> {
        AsyncStream { continuation in
            let id = UUID()
            lock.lock()
            continuations[id] = continuation
            if let latest { continuation.yield(latest) }
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                self?.lock.lock()
                self?.continuations[id] = nil
                self?.lock.unlock()
            }
        }
    }

    func reset() { lock.withLock { latest = nil } }

    func send(_ value: Value) {
        lock.lock()
        latest = value
        let all = Array(continuations.values)
        lock.unlock()
        all.forEach { $0.yield(value) }
    }
}
