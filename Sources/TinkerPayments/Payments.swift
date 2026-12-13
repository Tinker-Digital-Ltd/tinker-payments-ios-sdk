import Foundation

/// A way to pay with Tinker Pay.
public struct PaymentMethod: Decodable, Equatable, Sendable {
    public struct Field: Decodable, Equatable, Sendable {
        /// `email`, `phone`, `name` or `country`: collect it and pass it in `PaymentDetails`.
        public let name: String
        public let required: Bool
    }

    /// Value to pay with, for example `checkout`, `card`, `mobile_money` or `bank`.
    public let method: String
    /// A name to show the customer.
    public let name: String
    public let fields: [Field]
    /// `redirect` (payment page), `await_customer` (prompt on the customer's phone) or `wallet`.
    public let completes: String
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
    /// Still waiting when the SDK stopped watching. Check `customerInfo()` later.
    case pending(paymentID: String)
    /// The customer closed the payment page before it finished.
    case cancelled
    /// The payment ended unpaid, for example `failed`, `expired` or `blocked`.
    case failed(status: String)
}

protocol PaymentSheet: Sendable {
    @MainActor func present(_ url: URL, onClose: @escaping @Sendable () -> Void)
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
    var isSet: Bool { lock.withLock { value } }
}

private struct ClientPayment: Decodable, Sendable {
    struct NextAction: Decodable, Sendable {
        let type: String
        let url: String?
    }
    let id: String
    let type: String
    let status: String
    let nextAction: NextAction?

    enum CodingKeys: String, CodingKey {
        case id, type, status
        case nextAction = "next_action"
    }
}

private struct PaymentMethods: Decodable, Sendable { let methods: [PaymentMethod] }
private struct Message: Decodable, Sendable { let message: String? }

extension Engine {
    private static let pollInterval: TimeInterval = 2.5
    private static let awaitCustomerTimeout: TimeInterval = 120
    private static let redirectTimeout: TimeInterval = 600
    private static let paid: Set<String> = ["success", "captured", "authorised"]
    private static let unpaid: Set<String> = [
        "failed", "expired", "cancelled", "blocked", "refunded", "partially_refunded", "reversed"
    ]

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
        return result.methods.filter { $0.completes != "wallet" }
    }

    func cancelSubscription(id: String) async throws -> CustomerInfo {
        try requireLogin()
        let _: Message = try await send("POST", "client/subscriptions/\(Self.pathComponent(id))/cancel")
        return try await customerInfo()
    }

    func pay(body: [String: Any], method: PaymentMethod, details: PaymentDetails) async throws -> PaymentResult {
        try requireLogin()
        guard method.completes != "wallet" else { throw TinkerError.walletNotSupported }
        var body = body
        body["method"] = method.method
        for (key, value) in [("phone", details.phone), ("email", details.email), ("name", details.name), ("country", details.country)] {
            if let value { body[key] = value }
        }
        let before = fingerprint(try? await customerInfo())
        let payment = try await start(body)
        return try await follow(payment, before: before)
    }

    private func start(_ body: [String: Any]) async throws -> ClientPayment {
        let key = UUID().uuidString
        for attempt in 1... {
            do {
                return try await send("POST", "client/payments", body: body, headers: ["Idempotency-Key": key])
            } catch let error as TinkerError {
                if error.apiCode == "USE_STORE_BILLING" { throw TinkerError.useStoreBilling }
                var retryable = error.httpStatus == 202 || error.httpStatus == 503
                if case .network = error { retryable = true }
                guard retryable, attempt < 5 else { throw error }
                try await clock.sleep(1)
            }
        }
        fatalError()
    }

    private func follow(_ payment: ClientPayment, before: Set<String>) async throws -> PaymentResult {
        let isSubscription = payment.type == "subscription"
        if isSubscription {
            switch payment.status {
            case "active": return .success(try await refresh(after: before))
            case "pending": break
            default: return .failed(status: payment.status)
            }
        }
        let check: () async throws -> PaymentResult? = isSubscription
            ? { try await self.checkSubscription(before: before) }
            : { try await self.checkPayment(payment.id, before: before) }

        switch payment.nextAction?.type {
        case "redirect":
            guard let url = payment.nextAction?.url.flatMap(URL.init(string:)) else {
                throw TinkerError.api(code: "INVALID_RESPONSE", message: "The payment has no page to open", status: 200)
            }
            let closed = ClosedFlag()
            await sheet.present(url, onClose: { closed.set() })
            let result: PaymentResult?
            do {
                result = try await watch(timeout: Self.redirectTimeout, closed: closed, check: check)
            } catch {
                await sheet.dismiss()
                throw error
            }
            await sheet.dismiss()
            return result ?? (closed.isSet ? .cancelled : .pending(paymentID: payment.id))
        case "await_customer":
            let result = try await watch(timeout: Self.awaitCustomerTimeout, closed: ClosedFlag(), check: check)
            return result ?? .pending(paymentID: payment.id)
        default:
            return try await check() ?? .pending(paymentID: payment.id)
        }
    }

    private func watch(
        timeout: TimeInterval, closed: ClosedFlag, check: () async throws -> PaymentResult?
    ) async throws -> PaymentResult? {
        var waited: TimeInterval = 0
        while true {
            let wasClosed = closed.isSet
            do {
                if let result = try await check() { return result }
            } catch let error as TinkerError {
                guard case .network = error else { throw error }
            }
            if wasClosed || waited >= timeout { return nil }
            try await clock.sleep(Self.pollInterval)
            waited += Self.pollInterval
        }
    }

    private func checkPayment(_ id: String, before: Set<String>) async throws -> PaymentResult? {
        let payment: ClientPayment = try await send("GET", "client/payments/\(Self.pathComponent(id))")
        if Self.paid.contains(payment.status) { return .success(try await refresh(after: before)) }
        if Self.unpaid.contains(payment.status) { return .failed(status: payment.status) }
        return nil
    }

    private func checkSubscription(before: Set<String>) async throws -> PaymentResult? {
        let info = try await customerInfo()
        return fingerprint(info) == before ? nil : .success(info)
    }

    private func refresh(after before: Set<String>) async throws -> CustomerInfo {
        var info = try await customerInfo()
        for _ in 0..<4 where fingerprint(info) == before {
            try await clock.sleep(1)
            info = try await customerInfo()
        }
        return info
    }

    private func fingerprint(_ info: CustomerInfo?) -> Set<String> {
        guard let info else { return [] }
        return Set(info.entitlements.active.keys).union(info.activeSubscriptions).union(info.nonSubscriptionTransactions.map(\.id))
    }

    static func pathComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? value
    }
}
