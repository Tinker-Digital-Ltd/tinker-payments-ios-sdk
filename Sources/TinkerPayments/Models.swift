import Foundation
import StoreKit

/// Result of `Tinker.shared.purchase(_:)`.
public enum PurchaseResult: Sendable {
    case success(CustomerInfo)
    case userCancelled
    /// Waiting for approval (Ask to Buy, SCA). Approved purchases arrive through `customerInfoUpdates`.
    case pending
}

/// Any JSON value, used for attributes and metadata.
public enum JSONValue: Codable, Equatable, Sendable {
    case string(String), number(Double), bool(Bool), array([JSONValue]), object([String: JSONValue]), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
}

/// A customer's access to one entitlement.
public struct EntitlementStatus: Codable, Equatable, Sendable {
    public let identifier: String
    public let isActive: Bool
    public let willRenew: Bool
    /// `NORMAL`, `TRIAL`, `INTRO` or `PROMOTIONAL`.
    public let periodType: String
    /// For example `APP_STORE`.
    public let store: String?
    public let productIdentifier: String?
    public let latestPurchaseDate: Date?
    public let originalPurchaseDate: Date?
    public let expirationDate: Date?
    public let gracePeriodExpirationDate: Date?
    public let unsubscribeDetectedAt: Date?
    public let billingIssueDetectedAt: Date?
    public let isSandbox: Bool

    enum CodingKeys: String, CodingKey {
        case identifier
        case isActive = "is_active"
        case willRenew = "will_renew"
        case periodType = "period_type"
        case store
        case productIdentifier = "product_identifier"
        case latestPurchaseDate = "latest_purchase_date"
        case originalPurchaseDate = "original_purchase_date"
        case expirationDate = "expiration_date"
        case gracePeriodExpirationDate = "grace_period_expiration_date"
        case unsubscribeDetectedAt = "unsubscribe_detected_at"
        case billingIssueDetectedAt = "billing_issue_detected_at"
        case isSandbox = "is_sandbox"
    }
}

/// What a customer has and has bought.
public struct CustomerInfo: Codable, Equatable, Sendable {
    public struct Entitlements: Codable, Equatable, Sendable {
        public let active: [String: EntitlementStatus]
        public let all: [String: EntitlementStatus]
    }

    public struct NonSubscriptionTransaction: Codable, Equatable, Sendable {
        public let id: String
        public let productIdentifier: String
        public let purchaseDate: Date
        public let store: String?
        public let isSandbox: Bool

        enum CodingKeys: String, CodingKey {
            case id
            case productIdentifier = "product_identifier"
            case purchaseDate = "purchase_date"
            case store
            case isSandbox = "is_sandbox"
        }
    }

    public let externalCustomerId: String
    public let aliases: [String]
    public let firstSeen: Date
    public let entitlements: Entitlements
    public let activeSubscriptions: [String]
    public let allPurchasedProductIdentifiers: [String]
    public let latestExpirationDate: Date?
    public let nonSubscriptionTransactions: [NonSubscriptionTransaction]
    public let attributes: [String: JSONValue]
    /// Passed to StoreKit as the `appAccountToken` of every purchase.
    public let appAccountToken: UUID

    enum CodingKeys: String, CodingKey {
        case externalCustomerId = "external_customer_id"
        case aliases
        case firstSeen = "first_seen"
        case entitlements
        case activeSubscriptions = "active_subscriptions"
        case allPurchasedProductIdentifiers = "all_purchased_product_identifiers"
        case latestExpirationDate = "latest_expiration_date"
        case nonSubscriptionTransactions = "non_subscription_transactions"
        case attributes
        case appAccountToken = "app_account_token"
    }
}

/// A product as configured in Tinker.
public struct TinkerProduct: Codable, Equatable, Sendable {
    public let id: String
    /// `subscription` or `one_time`.
    public let type: String
    public let name: String
    public let price: Double
    public let currency: String
    public let storeProductIDs: [String: String]
    public let isActive: Bool

    enum CodingKeys: String, CodingKey {
        case id, type, name, price, currency
        case storeProductIDs = "store_product_ids"
        case isActive = "is_active"
    }
}

/// One thing to sell in an offering.
public struct Package: Decodable, Sendable {
    public let identifier: String
    public let billingPeriod: String?
    public let product: TinkerProduct
    /// Identifier of the offering this package belongs to.
    public internal(set) var offeringIdentifier = ""
    /// The App Store product, with the localised price. Nil when the App Store did not return it.
    public internal(set) var storeProduct: Product?

    /// False when the App Store did not return the product; the package cannot be bought.
    public var isAvailable: Bool { storeProduct != nil }
    public var storeProductID: String? { product.storeProductIDs["APP_STORE"] }

    enum CodingKeys: String, CodingKey {
        case identifier
        case billingPeriod = "billing_period"
        case product
    }
}

public struct Offering: Decodable, Sendable {
    public let identifier: String
    public let displayName: String
    public let metadata: [String: JSONValue]?
    public internal(set) var packages: [Package]

    enum CodingKeys: String, CodingKey {
        case identifier
        case displayName = "display_name"
        case metadata, packages
    }
}

public struct CustomerOfferings: Decodable, Sendable {
    public struct Experiment: Decodable, Equatable, Sendable {
        public let id: String
        public let variant: String
    }

    public let currentOfferingIdentifier: String?
    public internal(set) var offerings: [Offering]
    public let experiment: Experiment?

    public var current: Offering? { offerings.first { $0.identifier == currentOfferingIdentifier } }

    enum CodingKeys: String, CodingKey {
        case currentOfferingIdentifier = "current_offering_identifier"
        case offerings, experiment
    }
}
