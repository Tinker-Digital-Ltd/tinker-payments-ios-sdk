import Foundation

/// Every error the SDK throws. User cancel and pending purchases are `PurchaseResult` cases, not errors.
public enum TinkerError: Error, LocalizedError {
    /// `Tinker.configure(publicKey:)` was not called, or the key is invalid; `reason` says which.
    case notConfigured(reason: String? = nil)
    /// The request did not reach the Tinker backend.
    case network(underlying: Error)
    /// The backend answered with an error. `code` is the backend error code, for example `INVALID_STORE_TRANSACTION`.
    /// Quote `requestID` to support. `retryAfter` is the `Retry-After` header in seconds.
    case api(code: String?, message: String, status: Int, requestID: String? = nil, retryAfter: TimeInterval? = nil)
    /// The App Store did not return the product, or the package has no App Store product ID.
    case productUnavailable(productID: String?, package: String)
    /// StoreKit could not verify the transaction. It was not sent to Tinker and not finished.
    case unverifiedTransaction
    /// StoreKit failed.
    case store(underlying: Error)
    /// Tinker Pay needs a signed-in customer.
    case loginRequired
    /// The product must be bought with the App Store.
    case useStoreBilling
    /// Google Pay is not available on iOS.
    case walletNotSupported

    public var errorDescription: String? {
        switch self {
        case .notConfigured(let reason):
            return reason ?? "Tinker is not configured. Call Tinker.configure(publicKey:) with a pk_test_ or pk_live_ key at app start."
        case .network(let error):
            return "Could not reach Tinker: \(error.localizedDescription). Check the connection and the base URL."
        case .api(let code, let message, let status, let requestID, _):
            let hint = code.flatMap { Self.hints[$0] } ?? (status == 429 ? Self.hints["RATE_LIMIT_EXCEEDED"] : nil)
            return [message, hint.map { "To fix: \($0)" }, "(HTTP \(status)\(code.map { ", \($0)" } ?? "")\(requestID.map { ", request ID \($0)" } ?? ""))"]
                .compactMap { $0 }.joined(separator: " ")
        case .productUnavailable(let productID?, let package):
            return "The App Store did not return product \(productID) (package \(package)). Check that the product status is Ready to Submit, that its ID is spelled exactly like this, that the app's bundle ID matches the App Store Connect app, and that the Paid Apps agreement is active."
        case .productUnavailable(nil, let package):
            return "Package \(package) has no App Store product ID. Add one under the product's store product IDs in the Tinker dashboard."
        case .unverifiedTransaction:
            return "StoreKit could not verify this transaction, so it was not sent to Tinker. Try again or restore purchases."
        case .loginRequired:
            return "Tinker Pay needs a signed-in customer. Call Tinker.shared.logIn(customerToken:) first."
        case .useStoreBilling:
            return "This product must be bought with purchase(_:) inside the app, or the merchant must allow Tinker Pay for digital products in Purchase rules in the Tinker dashboard."
        case .walletNotSupported:
            return "Google Pay is not available on iOS. Use a method from paymentMethods(), which leaves it out."
        case .store(let error as TestStoreFailure):
            return error.localizedDescription
        case .store(let error):
            return "StoreKit failed: \(error.localizedDescription)"
        }
    }

    static var presentationInProgress: TinkerError {
        .api(code: "PRESENTATION_IN_PROGRESS", message: "Another Tinker sheet is already showing. Wait for it to close before opening another.", status: 0)
    }

    static func offeringUnavailable(_ message: String) -> TinkerError {
        .api(code: "OFFERING_UNAVAILABLE", message: message, status: 0)
    }

    static var noWindow: TinkerError {
        .api(code: "PRESENTATION_UNAVAILABLE", message: "No window is available to present from. Call this while the app has a visible window.", status: 0)
    }

    var apiCode: String? {
        if case .api(let code, _, _, _, _) = self { return code }
        return nil
    }

    var httpStatus: Int? {
        if case .api(_, _, let status, _, _) = self { return status }
        return nil
    }

    private static let hints: [String: String] = [
        "INVALID_STORE_TRANSACTION": "Tinker only accepts purchases signed by Apple. Purchases made with a local StoreKit configuration file are signed by Xcode; use a sandbox Apple account on a device.",
        "BUNDLE_ID_MISMATCH": "The app's bundle ID differs from the one saved for the App Store in Tinker.",
        "STORE_PRODUCT_NOT_FOUND": "Add this App Store product ID to a Tinker product's store product IDs.",
        "STORE_PRODUCT_MISMATCH": "The purchased product does not match the Tinker product. Check its store product ID and type.",
        "STORE_NOT_CONFIGURED": "Save the App Store credentials for this app in the Tinker dashboard.",
        "ACCOUNT_TOKEN_MISMATCH": "The purchase was made for another Tinker customer. Check logIn and logOut calls.",
        "TRANSACTION_ALREADY_CLAIMED": "This purchase belongs to another customer. Call restorePurchases().",
        "RECEIPT_ALREADY_IN_USE": "This purchase belongs to another customer and your restore behavior keeps it there.",
        "STORE_UNAVAILABLE": "Apple could not be reached or refused the saved credentials. Check the credentials and retry; the purchase is retried on next launch.",
        "PAYMENT_METHOD_NOT_AVAILABLE": "Call paymentMethods(currency:country:) and pay with a method it lists.",
        "STORE_BILLED_SUBSCRIPTION": "This subscription is billed by the App Store. Call showManageSubscriptions().",
        "RATE_LIMIT_EXCEEDED": "Too many requests. Wait a minute and retry."
    ]
}
