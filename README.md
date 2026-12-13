# TinkerPayments for iOS

Sell in-app purchases with StoreKit 2. The SDK sends each purchase to Tinker Payments, which verifies it with Apple and returns the customer's entitlements. No server code needed.

Requires iOS 15+ (macOS 12+ builds too), Swift 5.9+.

## Install

Swift Package Manager: add this repository in Xcode (File > Add Package Dependencies), or in `Package.swift`:

```swift
.package(url: "https://github.com/tinkerpayments/tinker-payments-ios-sdk.git", from: "0.1.0")
```

CocoaPods:

```ruby
pod 'TinkerPayments', '~> 0.1'
```

Add the In-App Purchase capability to your app target.

## Quick start

```swift
import TinkerPayments

Tinker.configure(publicKey: "pk_test_...")                      // app start
let offerings = try await Tinker.shared.offerings()             // show prices
let result = try await Tinker.shared.purchase(offerings.current!.packages[0])
if try await Tinker.shared.isEntitled("pro") { unlock() }
```

`pk_test_` keys use the sandbox API, `pk_live_` keys the live API. To use a local backend: `Tinker.configure(publicKey: "pk_test_...", baseURL: URL(string: "http://localhost:8080"))`.

Show the localised price from the App Store product:

```swift
for package in offerings.current?.packages ?? [] {
    Text(package.storeProduct?.displayPrice ?? "Unavailable")   // nil when the App Store did not return it
}
```

A package the App Store did not return is still listed, with `isAvailable == false`.

## Handling results and errors

```swift
do {
    switch try await Tinker.shared.purchase(package) {
    case .success(let info): unlock(info)
    case .userCancelled: break
    case .pending: showApprovalPending()   // Ask to Buy; arrives later through customerInfoUpdates
    }
} catch let error as TinkerError {
    show(error.localizedDescription)       // says what to check
}
```

`TinkerError`: `notConfigured`, `network`, `api(code:message:status:)` (backend error code, for example `INVALID_STORE_TRANSACTION`), `productUnavailable`, `unverifiedTransaction`, `store`.

The transaction is finished only after Tinker accepted it. If sending fails it stays unfinished and StoreKit delivers it again on the next launch.

React to changes (renewals, approvals, restores):

```swift
for await info in Tinker.shared.customerInfoUpdates { updateUI(info) }
```

`customerInfo()` and `entitlement(_:)` fall back to the last known value when offline.

## Identifying customers

Without any call the customer is anonymous, identified by an ID stored on the device. To tie purchases to your own users, get a customer token from your backend and call, after every app launch and right after `configure`:

```swift
try await Tinker.shared.logIn(customerToken: token)   // merges the anonymous customer
await Tinker.shared.logOut()                           // continues as a new anonymous customer
try await Tinker.shared.setAttributes(["email": "a@b.c"])   // needs logIn
```

The token is kept in memory only.

## Restoring

```swift
let info = try await Tinker.shared.restorePurchases()
```

## Testing

- Unit tests: `swift test` (no network, no App Store).
- Sample app: `Examples/TinkerSample`. Enter a public key (and a base URL for a local backend), then run it in Xcode on a simulator. It includes `Products.storekit` with two subscriptions (`com.acme.pro.monthly`, `com.acme.pro.annual`) so the purchase sheet works; map those IDs to your Tinker products or change them. If the sheet shows no products, select the file under Product > Scheme > Edit Scheme > Run > Options > StoreKit Configuration.
- **Purchases made with a local StoreKit configuration file are signed by Xcode, not Apple. The backend refuses them with `INVALID_STORE_TRANSACTION`.** For a real purchase use a sandbox Apple account on a device, with products created in App Store Connect.

## Limits (0.1.0)

- App Store only: no Tinker Pay payment methods, no paywall UI.
- Customer tokens are not persisted: call `logIn` at every launch. Until then, transactions delivered at launch are sent as the anonymous customer and may be refused; StoreKit delivers them again next launch.
- `setAttributes` needs a signed-in customer.
- Subscription management, plan changes and promotional offers are not included.

## Privacy

The SDK stores an anonymous ID and the last customer info in `UserDefaults` and sends the ID and signed transactions to Tinker. `PrivacyInfo.xcprivacy` declares UserDefaults access (reason `CA92.1`), User ID and Purchase History collected for app functionality, no tracking. Update your App Store privacy answers to match.
