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

extension KeyedEncodingContainer {
    mutating func encodeNullable<T: Encodable>(_ value: T?, forKey key: Key) throws {
        if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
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

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(identifier, forKey: .identifier)
        try c.encode(isActive, forKey: .isActive)
        try c.encode(willRenew, forKey: .willRenew)
        try c.encode(periodType, forKey: .periodType)
        try c.encodeNullable(store, forKey: .store)
        try c.encodeNullable(productIdentifier, forKey: .productIdentifier)
        try c.encodeNullable(latestPurchaseDate, forKey: .latestPurchaseDate)
        try c.encodeNullable(originalPurchaseDate, forKey: .originalPurchaseDate)
        try c.encodeNullable(expirationDate, forKey: .expirationDate)
        try c.encodeNullable(gracePeriodExpirationDate, forKey: .gracePeriodExpirationDate)
        try c.encodeNullable(unsubscribeDetectedAt, forKey: .unsubscribeDetectedAt)
        try c.encodeNullable(billingIssueDetectedAt, forKey: .billingIssueDetectedAt)
        try c.encode(isSandbox, forKey: .isSandbox)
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

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(productIdentifier, forKey: .productIdentifier)
            try c.encode(purchaseDate, forKey: .purchaseDate)
            try c.encodeNullable(store, forKey: .store)
            try c.encode(isSandbox, forKey: .isSandbox)
        }
    }

    public let externalCustomerId: String
    public let aliases: [String]
    public let firstSeen: Date
    /// Always nil today.
    public let managementURL: String?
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
        case managementURL = "management_url"
        case entitlements
        case activeSubscriptions = "active_subscriptions"
        case allPurchasedProductIdentifiers = "all_purchased_product_identifiers"
        case latestExpirationDate = "latest_expiration_date"
        case nonSubscriptionTransactions = "non_subscription_transactions"
        case attributes
        case appAccountToken = "app_account_token"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(externalCustomerId, forKey: .externalCustomerId)
        try c.encode(aliases, forKey: .aliases)
        try c.encode(firstSeen, forKey: .firstSeen)
        try c.encodeNullable(managementURL, forKey: .managementURL)
        try c.encode(entitlements, forKey: .entitlements)
        try c.encode(activeSubscriptions, forKey: .activeSubscriptions)
        try c.encode(allPurchasedProductIdentifiers, forKey: .allPurchasedProductIdentifiers)
        try c.encodeNullable(latestExpirationDate, forKey: .latestExpirationDate)
        try c.encode(nonSubscriptionTransactions, forKey: .nonSubscriptionTransactions)
        try c.encode(attributes, forKey: .attributes)
        try c.encode(appAccountToken.uuidString.lowercased(), forKey: .appAccountToken)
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
    /// For one-time products, how long access lasts (`PT{n}H`, `P{n}D`, `P{n}W`); nil means it never expires.
    public let accessPeriod: String?
    /// `consumable` or `non_consumable`, for one-time products.
    public let productType: String?
    public let storeProductIDs: [String: String]
    /// Digital goods are bought with the App Store in an app unless the merchant allows Tinker Pay for them.
    public let digital: Bool
    public let isActive: Bool
    public let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id, type, name, price, currency, digital
        case accessPeriod = "access_period"
        case productType = "product_type"
        case storeProductIDs = "store_product_ids"
        case isActive = "is_active"
        case createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        type = try c.decode(String.self, forKey: .type)
        name = try c.decode(String.self, forKey: .name)
        price = try c.decode(Double.self, forKey: .price)
        currency = try c.decode(String.self, forKey: .currency)
        accessPeriod = try c.decodeIfPresent(String.self, forKey: .accessPeriod)
        productType = try c.decodeIfPresent(String.self, forKey: .productType)
        storeProductIDs = try c.decode([String: String].self, forKey: .storeProductIDs)
        digital = try c.decodeIfPresent(Bool.self, forKey: .digital) ?? true
        isActive = try c.decode(Bool.self, forKey: .isActive)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(type, forKey: .type)
        try c.encode(name, forKey: .name)
        try c.encode(price, forKey: .price)
        try c.encode(currency, forKey: .currency)
        try c.encodeNullable(accessPeriod, forKey: .accessPeriod)
        try c.encodeIfPresent(productType, forKey: .productType)
        try c.encode(storeProductIDs, forKey: .storeProductIDs)
        try c.encode(digital, forKey: .digital)
        try c.encode(isActive, forKey: .isActive)
        try c.encode(createdAt, forKey: .createdAt)
    }
}

/// One thing to sell in an offering.
public struct Package: Codable, Sendable {
    public let identifier: String
    public let billingPeriod: String?
    public let product: TinkerProduct
    var price: Double?
    var currency: String?
    /// Identifier of the offering this package belongs to.
    public internal(set) var offeringIdentifier = ""
    /// The App Store product, with the localised price. Nil when the App Store did not return it.
    public internal(set) var storeProduct: Product?

    /// False when neither the App Store nor the test store can sell the package.
    public var isAvailable: Bool { storeProduct != nil || isTestStore }
    /// True when the sandbox test store sells this package: a `pk_test_` key and no App Store product.
    public internal(set) var isTestStore = false
    public var storeProductID: String? { product.storeProductIDs["APP_STORE"] }
    /// The price to show: the App Store's localised price, or Tinker's price for a test store package. Nil when unavailable.
    public var displayPrice: String? {
        storeProduct?.displayPrice ?? (isTestStore ? (price ?? product.price).formatted(.currency(code: currency ?? product.currency)) : nil)
    }

    enum CodingKeys: String, CodingKey {
        case identifier
        case billingPeriod = "billing_period"
        case product, price, currency
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: EncodingKeys.self)
        identifier = try c.decode(String.self, forKey: .identifier)
        billingPeriod = try c.decodeIfPresent(String.self, forKey: .billingPeriod)
        product = try c.decode(TinkerProduct.self, forKey: .product)
        price = try c.decodeIfPresent(Double.self, forKey: .price)
        currency = try c.decodeIfPresent(String.self, forKey: .currency)
        offeringIdentifier = try c.decodeIfPresent(String.self, forKey: .offeringIdentifier) ?? ""
    }

    private enum EncodingKeys: String, CodingKey {
        case identifier, product, price, currency
        case billingPeriod = "billing_period"
        case storePrice = "store_price"
        case isAvailable = "is_available"
        case offeringIdentifier = "offering_identifier"
    }

    /// Encodes the backend shape plus `offering_identifier`, `store_price` (`displayPrice`, or null) and `is_available`.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: EncodingKeys.self)
        try c.encode(identifier, forKey: .identifier)
        try c.encodeNullable(billingPeriod, forKey: .billingPeriod)
        try c.encode(product, forKey: .product)
        try c.encodeNullable(displayPrice, forKey: .storePrice)
        try c.encode(isAvailable, forKey: .isAvailable)
        try c.encode(offeringIdentifier, forKey: .offeringIdentifier)
    }
}

public struct Offering: Codable, Sendable {
    public let identifier: String
    public let displayName: String
    public let metadata: [String: JSONValue]?
    public internal(set) var packages: [Package]

    enum CodingKeys: String, CodingKey {
        case identifier
        case displayName = "display_name"
        case metadata, packages
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(identifier, forKey: .identifier)
        try c.encode(displayName, forKey: .displayName)
        try c.encodeNullable(metadata, forKey: .metadata)
        try c.encode(packages, forKey: .packages)
    }
}

public struct CustomerOfferings: Codable, Sendable {
    public struct Experiment: Codable, Equatable, Sendable {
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

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeNullable(currentOfferingIdentifier, forKey: .currentOfferingIdentifier)
        try c.encode(offerings, forKey: .offerings)
        try c.encodeNullable(experiment, forKey: .experiment)
    }
}
