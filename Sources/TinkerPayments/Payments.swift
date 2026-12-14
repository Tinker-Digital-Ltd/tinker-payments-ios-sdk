import Foundation

/// A way to pay with Tinker Pay.
public struct PaymentMethod: Codable, Equatable, Sendable {
    public struct Field: Codable, Equatable, Sendable {
        /// `email`, `phone`, `name` or `country`: collect it and pass it in `PaymentDetails`.
        public let name: String
        public let required: Bool

        public init(name: String, required: Bool) {
            self.name = name
            self.required = required
        }
    }

    /// Value to pay with, for example `checkout`, `card`, `mobile_money` or `bank`.
    public let method: String
    /// A name to show the customer.
    public let name: String
    public let fields: [Field]
    /// `redirect` (payment page), `await_customer` (prompt on the customer's phone) or `wallet`.
    public let completes: String

    public init(method: String, name: String, fields: [Field] = [], completes: String) {
        self.method = method
        self.name = name
        self.fields = fields
        self.completes = completes
    }
}

/// What the customer enters for a method's `fields`. Missing values fall back to the customer's saved email and phone.
public struct PaymentDetails: Sendable {
    public var phone: String?
    public var email: String?
    public var name: String?
    public var country: String?

    public init(phone: String? = nil, email: String? = nil, name: String? = nil, country: String? = nil) {
        self.phone = phone
        self.email = email
        self.name = name
        self.country = country
    }
}

public enum PaymentResult: Sendable {
    /// Paid; the customer info is refreshed.
    case success(CustomerInfo)
    /// Still waiting when the SDK stopped watching. Check `customerInfo()` later. For a subscription the ID is the subscription's ID.
    case pending(paymentID: String)
    /// The customer closed the payment page before it finished.
    case cancelled
    /// The payment ended unpaid, for example `failed`, `expired` or `blocked`.
    case failed(status: String)
}

protocol PaymentSheet: Sendable {
    @MainActor func present(_ url: URL, onClose: @escaping @Sendable () -> Void) throws
    @MainActor func dismiss()
}

protocol PaymentClock: Sendable {
    func sleep(_ seconds: TimeInterval) async throws
}

struct LiveClock: PaymentClock {
    func sleep(_ seconds: TimeInterval) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

final class ClosedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    func claim() -> Bool { lock.withLock { defer { value = true }; return !value } }
    var isSet: Bool { lock.withLock { value } }
}

private struct ClientPayment: Decodable, Sendable {
    struct NextAction: Decodable, Sendable {
        let type: String
        let url: String?
        let clientSecret: String?
        let publishableKey: String?
        let country: String?
        let merchantName: String?

        enum CodingKeys: String, CodingKey {
            case type, url, country
            case clientSecret = "client_secret"
            case publishableKey = "publishable_key"
            case merchantName = "merchant_name"
        }
    }
    let id: String
    let type: String
    let status: String
    let amount: Decimal?
    let currency: String?
    let entitlementIDs: [String]
    let nextAction: NextAction?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        type = try c.decode(String.self, forKey: .type)
        status = try c.decode(String.self, forKey: .status)
        amount = try c.decodeIfPresent(Decimal.self, forKey: .amount)
        currency = try c.decodeIfPresent(String.self, forKey: .currency)
        entitlementIDs = try c.decodeIfPresent([String].self, forKey: .entitlementIDs) ?? []
        nextAction = try c.decodeIfPresent(NextAction.self, forKey: .nextAction)
    }

    enum CodingKeys: String, CodingKey {
        case id, type, status, amount, currency
        case entitlementIDs = "entitlement_ids"
        case nextAction = "next_action"
    }
}

private struct PaymentMethods: Decodable, Sendable { let methods: [PaymentMethod] }

extension Engine {
    private static let pollInterval: TimeInterval = 2.5
    private static let awaitCustomerTimeout: TimeInterval = 120
    private static let redirectTimeout: TimeInterval = 600
    private static let paid: Set<String> = ["success", "captured", "partially_refunded"]
    private static let unpaid: Set<String> = ["failed", "expired", "cancelled", "blocked", "refunded", "reversed"]

    private func requireLogin() throws {
        guard token != nil else { throw TinkerError.loginRequired }
    }

    func paymentMethods(currency: String?, country: String?) async throws -> [PaymentMethod] {
        try requireLogin()
        var components = URLComponents()
        components.queryItems = [("currency", currency), ("country", country)].compactMap { name, value in
            value.map { URLQueryItem(name: name, value: $0) }
        }
        let query = components.percentEncodedQuery.map { "?" + $0 } ?? ""
        let result: PaymentMethods = try await send("GET", "client/payment_methods" + query)
        let walletReady = applePayMerchantID != nil && applePay.canMakePayments()
        return result.methods.filter { $0.completes != "wallet" || ($0.method == "apple_pay" && walletReady) }
    }

    private func requireMerchantID() throws -> String {
        guard let applePayMerchantID else {
            throw TinkerError.notConfigured(reason: "Apple Pay needs your merchant ID. Pass applePayMerchantID: \"merchant.com.yourapp\" to Tinker.configure and enable the Apple Pay capability for it in Xcode.")
        }
        return applePayMerchantID
    }

    func presentPaywall(offering: String?) async throws -> CustomerInfo {
        try requireLogin()
        var components = URLComponents(string: paywallBaseURL + "/paywall")!
        components.percentEncodedQueryItems = [
            ("pk", api.publicKey), ("return_url", paywallBaseURL + "/pay/return"), ("offering", offering)
        ].compactMap { name, value in value.map { URLQueryItem(name: name, value: Self.pathComponent($0)) } }
        components.percentEncodedFragment = "token=" + Self.pathComponent(token ?? "")
        let url = components.url!
        let sheet = sheet
        try await exclusivelyPresenting {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let once = ClosedFlag()
                Task { @MainActor in
                    do {
                        try sheet.present(url, onClose: { if once.claim() { continuation.resume() } })
                    } catch {
                        if once.claim() { continuation.resume(throwing: error) }
                    }
                }
            }
        }
        return try await customerInfo()
    }

    func cancelSubscription(id: String) async throws -> CustomerInfo {
        try requireLogin()
        return try await sendCustomer("POST", "client/subscriptions/\(Self.pathComponent(id))/cancel")
    }

    func pay(body: [String: Any], method: PaymentMethod, details: PaymentDetails) async throws -> PaymentResult {
        try requireLogin()
        if method.completes == "wallet" {
            guard method.method == "apple_pay" else { throw TinkerError.walletNotSupported }
            _ = try requireMerchantID()
        }
        var body = body
        body["method"] = method.method
        for (key, value) in [("phone", details.phone), ("email", details.email), ("name", details.name), ("country", details.country)] {
            if let value { body[key] = value }
        }
        return try await follow(try await start(body))
    }

    func exclusivelyPresenting<T>(_ body: () async throws -> T) async throws -> T {
        guard !presenting else { throw TinkerError.presentationInProgress }
        presenting = true
        defer { presenting = false }
        return try await body()
    }

    private func start(_ body: [String: Any]) async throws -> ClientPayment {
        let fingerprint = String(decoding: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]), as: UTF8.self)
        let key = startKeys[fingerprint] ?? UUID().uuidString
        startKeys[fingerprint] = key
        for attempt in 1...5 {
            do {
                let payment: ClientPayment = try await send("POST", "client/payments", body: body, headers: ["Idempotency-Key": key])
                startKeys[fingerprint] = nil
                return payment
            } catch let error as TinkerError {
                var retryable = [202, 408, 429].contains(error.httpStatus) || (error.httpStatus ?? 0) >= 500
                var wait: TimeInterval = 1
                if case .network = error { retryable = true }
                if case .api(_, _, _, _, let retryAfter?) = error { wait = min(max(1, retryAfter), 30) }
                if !retryable { startKeys[fingerprint] = nil }
                if error.apiCode == "USE_STORE_BILLING" { throw TinkerError.useStoreBilling }
                guard retryable, attempt < 5 else { throw error }
                try await clock.sleep(wait)
            }
        }
        throw TinkerError.api(code: "INVALID_RESPONSE", message: "The payment could not be started", status: 0)
    }

    private func follow(_ payment: ClientPayment) async throws -> PaymentResult {
        let route = payment.type == "subscription" ? "subscriptions" : "payments"
        let check: () async throws -> PaymentResult? = { try await self.checkStatus("client/\(route)/\(Self.pathComponent(payment.id))") }

        switch payment.nextAction?.type {
        case "redirect":
            guard let url = payment.nextAction?.url.flatMap(URL.init(string:)) else {
                throw TinkerError.api(code: "INVALID_RESPONSE", message: "The payment has no page to open", status: 200)
            }
            return try await exclusivelyPresenting {
                let closed = ClosedFlag()
                try await sheet.present(url, onClose: { closed.set() })
                let result: PaymentResult?
                do {
                    result = try await watch(timeout: Self.redirectTimeout, closed: closed, check: check)
                } catch {
                    await sheet.dismiss()
                    throw error
                }
                await sheet.dismiss()
                return result ?? (closed.isSet ? .cancelled : .pending(paymentID: payment.id))
            }
        case "await_customer":
            let result = try await watch(timeout: Self.awaitCustomerTimeout, closed: ClosedFlag(), check: check)
            return result ?? .pending(paymentID: payment.id)
        case "wallet":
            return try await payWithApplePay(payment, check: check)
        default:
            return try await check() ?? .pending(paymentID: payment.id)
        }
    }

    private func payWithApplePay(_ payment: ClientPayment, check: () async throws -> PaymentResult?) async throws -> PaymentResult {
        guard let action = payment.nextAction, let secret = action.clientSecret, let key = action.publishableKey,
              let amount = payment.amount, let currency = payment.currency else {
            throw TinkerError.api(code: "INVALID_RESPONSE", message: "The payment has no wallet details", status: 200)
        }
        let info = Bundle.main.infoDictionary
        let request = ApplePayRequest(
            merchantID: try requireMerchantID(),
            label: action.merchantName ?? info?["CFBundleDisplayName"] as? String ?? info?["CFBundleName"] as? String ?? "Total",
            amount: amount, currency: currency, country: action.country ?? Locale.current.regionCode ?? "US")
        let api = api, log = log
        let outcome = try await exclusivelyPresenting { try await applePay.authorize(request) { token in
            do {
                let paid = try await api.confirmApplePay(token, clientSecret: secret, publishableKey: key)
                if !paid { log.error("Apple Pay was not completed: the card needs further authentication, which is not supported yet") }
                return paid
            } catch {
                log.error("Apple Pay could not be confirmed: \(error.localizedDescription)")
                return false
            }
        } }
        switch outcome {
        case .cancelled: return .cancelled
        case .failed: return .failed(status: "failed")
        case .paid: return try await watch(timeout: Self.awaitCustomerTimeout, closed: ClosedFlag(), check: check) ?? .pending(paymentID: payment.id)
        }
    }

    private func watch(
        timeout: TimeInterval, closed: ClosedFlag, check: () async throws -> PaymentResult?
    ) async throws -> PaymentResult? {
        var waited: TimeInterval = 0
        while true {
            let wasClosed = closed.isSet
            var pause = Self.pollInterval
            do {
                if let result = try await check() { return result }
            } catch let error as TinkerError {
                switch error {
                case .network: break
                case .api(_, _, let status, _, let retryAfter) where status == 429 || status >= 500:
                    pause = min(retryAfter ?? pause, 30)
                default: throw error
                }
            }
            if wasClosed || waited >= timeout { return nil }
            try await clock.sleep(pause)
            waited += pause
        }
    }

    private func checkStatus(_ path: String) async throws -> PaymentResult? {
        let payment: ClientPayment = try await send("GET", path)
        if Self.paid.contains(payment.status) { return .success(try await refresh(until: payment.entitlementIDs)) }
        if Self.unpaid.contains(payment.status) { return .failed(status: payment.status) }
        return nil
    }

    private func refresh(until entitlementIDs: [String]) async throws -> CustomerInfo {
        var info = try await customerInfo()
        for _ in 0..<4 where !entitlementIDs.allSatisfy({ info.entitlements.active[$0] != nil }) {
            try await clock.sleep(1)
            info = try await customerInfo()
        }
        return info
    }

    static func pathComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? value
    }
}
