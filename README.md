# TinkerPayments for iOS

Sell in-app purchases with StoreKit 2. The SDK sends each purchase to Tinker Payments, which verifies it with Apple and returns the customer's entitlements. No server code needed.

Requires iOS 15+ (macOS 12+ builds too), Swift 5.9+.

## Install

Swift Package Manager: add this repository in Xcode (File > Add Package Dependencies), or in `Package.swift`:

```swift
.package(url: "https://github.com/Tinker-Digital-Ltd/tinker-payments-ios-sdk.git", from: "0.2.0")
```

CocoaPods:

```ruby
pod 'TinkerPayments', '~> 0.2'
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

A key that does not start with `pk_` is logged as an error, and every later call throws `TinkerError.notConfigured` saying the key is invalid.

`pk_test_` keys use the sandbox API, `pk_live_` keys the live API. To use a local backend: `Tinker.configure(publicKey: "pk_test_...", baseURL: URL(string: "http://localhost:8080"))`.

Show the localised price from the App Store product:

```swift
for package in offerings.current?.packages ?? [] {
    Text(package.displayPrice ?? "Unavailable")   // nil when the package cannot be bought
}
```

A package the App Store did not return is still listed, with `isAvailable == false`.

### Test store

With a `pk_test_` key, a package the App Store has no product for is bought in Tinker's test store: `purchase(_:)` shows a "Test purchase" alert (Purchase, Fail, Cancel) and no money moves. No App Store Connect setup needed, so the quick start works in a simulator. If the App Store product query itself fails, packages stay unavailable (`isAvailable == false`) instead of becoming test-store packages. A package from the test store can never be bought with a `pk_live_` key. Test-store packages report `isAvailable == true`; show `package.product.price` and `package.product.currency` instead of `storeProduct`. Sandbox only: a `pk_live_` key never uses it.

### One sheet at a time

Payment pages, the paywall and the Apple Pay sheet share one slot. Starting another while one is showing throws `TinkerError.api` with code `PRESENTATION_IN_PROGRESS`; wait for the first call to return. A sheet closed by the customer, by swiping it away or by the system ends its call. With no window to present from (no key window), the call throws `TinkerError.api` with code `PRESENTATION_UNAVAILABLE`; this includes the test-store purchase dialog.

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

`TinkerError`: `notConfigured`, `network`, `api(code:message:status:)` (backend error code, for example `INVALID_STORE_TRANSACTION`), `productUnavailable`, `unverifiedTransaction`, `store`, `loginRequired` (Tinker Pay without `logIn`), `useStoreBilling` (the product must be bought with `purchase(_:)`), `walletNotSupported` (Google Pay on iOS).

The transaction is finished only after Tinker accepted it. If sending fails it stays unfinished; the SDK retries after about 5 s, 30 s and 5 min, then again after the next successful API call and when the app returns to the foreground; `restorePurchases()` sends unfinished transactions again, and StoreKit delivers it again on the next launch. Transactions Tinker can never accept (`INVALID_STORE_TRANSACTION`, `BUNDLE_ID_MISMATCH`) are finished and the error is thrown or logged. Other permanent 4xx refusals are not retried and stay unfinished. A purchase refused because it belongs to another customer (`ACCOUNT_TOKEN_MISMATCH`, `TRANSACTION_ALREADY_CLAIMED`, `RECEIPT_ALREADY_IN_USE`) is not retried in the session; it is sent once more after the next `logIn` or `logOut` and at the next launch. `TinkerError.api` carries `requestID` (quote it to support) and `retryAfter` (whole seconds, rounded up; from a seconds or HTTP-date `Retry-After`).

React to changes (renewals, approvals, restores):

```swift
for await info in Tinker.shared.customerInfoUpdates { updateUI(info) }   // starts with the latest known info
```

`customerInfo()` and `entitlement(_:)` fall back to the last known value when offline.

## Identifying customers

Without any call the customer is anonymous, identified by an ID stored on the device for each public key. Calling `configure` again with the same key, base URL, log level and merchant ID does nothing; any change rebuilds the SDK. To tie purchases to your own users, get a customer token from your backend and call:

```swift
try await Tinker.shared.logIn(customerToken: token)   // merges the anonymous customer; token kept in the Keychain
try await Tinker.shared.logIn { try await myBackend.fetchCustomerToken() }   // or a provider
try await Tinker.shared.logOut()                     // continues as a new anonymous customer; throws notConfigured before configure
try await Tinker.shared.setAttributes(["email": "a@b.c"])   // needs logIn
```

The token is stored in the Keychain and restored at `configure`, until `logOut()`. With a provider, the SDK calls it again once and retries the request once when the backend answers 401; the provider itself is not persisted, so call `logIn` with it after each launch to keep refreshing.

## Restoring

```swift
let info = try await Tinker.shared.restorePurchases()
```

## Tinker Pay (cards, mobile money, bank)

For payments through Tinker's own gateways. Needs a signed-in customer (`logIn`); anonymous customers get `TinkerError.loginRequired`.

```swift
let methods = try await Tinker.shared.paymentMethods(currency: "KES", country: "KE")   // Apple Pay is listed when applePayMerchantID is set
let result = try await Tinker.shared.pay(package, method: methods[0], details: .init(phone: "254712345678"))   // or pay(productID:method:details:)
switch result {
case .success(let info): unlock(info)
case .pending(let paymentID): break   // still waiting; check customerInfo() later
case .cancelled: break                // the customer closed the payment page
case .failed(let status): show(status)
}
```

Starting a payment retries a 5xx, 408, 429, 202 or network error up to 5 times with the same idempotency key, waiting for `Retry-After` (1 to 30 s); the key is kept until the start succeeds or is refused, so a later `pay` for the same attempt reuses it, and `logIn` or `logOut` drops it. `method.fields` lists what to collect for `PaymentDetails`. Pages open in an in-app Safari sheet that the SDK closes when the payment finishes; mobile-money prompts are watched for about two minutes. Only `success`, `captured` and `partially_refunded` return `.success`; `authorised` (funds held, no access yet) and any status the SDK does not know count as still waiting, so a wait that ends on them returns `.pending`. `failed`, `expired`, `cancelled`, `blocked`, `refunded` and `reversed` return `.failed`. Subscriptions are followed like payments (`.pending` then carries the subscription ID); cancel at period end with `cancelSubscription(id:)` (the `paymentID` of the subscription payment). For App Store subscriptions call `showManageSubscriptions()`.

### Apple Pay

1. In the Apple Developer account create a merchant ID and add the Apple Pay capability for it to the app target in Xcode.
2. Register the same merchant ID with your Stripe account (Settings > Payment methods > Apple Pay) and upload the certificate Stripe asks for.
3. Pass it to configure; nothing else is needed, amount, currency, country and label come from the payment:

```swift
Tinker.configure(publicKey: "pk_test_...", applePayMerchantID: "merchant.com.acme.app")
let methods = try await Tinker.shared.paymentMethods(currency: "USD", country: "US")   // includes apple_pay on capable devices
let apple = methods.first { $0.method == "apple_pay" }
let result = try await Tinker.shared.pay(package, method: apple!)   // shows the Apple Pay sheet; closing it returns .cancelled
```

Without `applePayMerchantID`, `pay` with Apple Pay throws `TinkerError.notConfigured` naming it.

**`purchase` or `pay`:** App Store rules require `purchase(_:)` for digital goods and services used in the app. Use `pay` for physical goods and services, or digital products only where the merchant allowed it in Purchase rules; otherwise it throws `TinkerError.useStoreBilling`. The SDK never picks between them for you.

## Paywall

```swift
switch try await Tinker.shared.presentPaywall() {   // or presentPaywall(offering: "default")
case .purchased(let info): break    // bought; info is the refreshed customer info
case .restored(let info): break     // a restore found access this offering grants
case .dismissed: break              // closed without buying
}
```

One call shows a native sheet for the current offering (or the one you name): the offering's display name, a row per package that can be bought with its product name, the store's localised price and billing period, a Buy button for each, Restore purchases and Close. Set `title` and `subtitle` in the offering's metadata to show them above the packages. Buying runs `purchase(_:)`: the App Store sheet, or the test-store alert with a `pk_test_` key. A failure shows its message in the sheet, which stays open for a retry; cancelling the store sheet does too. A successful purchase or restore closes it. Restore closes only when the customer then has an active entitlement that one of the offering's products grants; otherwise the sheet says nothing was found. It works for anonymous customers (no `logIn` needed), uses system fonts and colours, and supports Dynamic Type and VoiceOver.

A missing or empty offering, or one with no package that can be bought, throws `TinkerError.api` with code `OFFERING_UNAVAILABLE` before anything shows.

## Logging

`Tinker.configure(publicKey:logLevel:)` takes `.off`, `.error` or `.debug`; the default `.automatic` is `.debug` in DEBUG builds and `.off` in release builds. Tokens and signed transactions are never logged.

## Wrapping the SDK (Flutter, React Native)

`CustomerInfo`, `EntitlementStatus`, `CustomerOfferings`, `Offering`, `Package`, `TinkerProduct` and `PaymentMethod` encode back to the backend's snake_case JSON with `TinkerJSON.encoder`. A `Package` also encodes `store_price` (the localised App Store price) and `is_available`. Get a package by identifier with `try await Tinker.shared.package(offering:identifier:)` (uses the last loaded offerings, loading them if needed); `PaymentMethod` and `PaymentDetails` have public initialisers.

## Testing

- Unit tests: `swift test` (no network, no App Store).
- Sample app: `Examples/TinkerSample`. Enter a public key (and a base URL for a local backend), then run it in Xcode on a simulator. It includes `Products.storekit` with two subscriptions (`com.acme.pro.monthly`, `com.acme.pro.annual`) so the purchase sheet works; map those IDs to your Tinker products or change them. If the sheet shows no products, select the file under Product > Scheme > Edit Scheme > Run > Options > StoreKit Configuration.
- **Purchases made with a local StoreKit configuration file are signed by Xcode, not Apple. The backend refuses them with `INVALID_STORE_TRANSACTION`.** For a real purchase use a sandbox Apple account on a device, with products created in App Store Connect.

## Limits (0.2.0)

- No Google Pay (not available on iOS). Apple Pay cards that need extra authentication (3-D Secure) fail.
- `setAttributes` needs a signed-in customer.
- Subscription management, plan changes and promotional offers are not included.

## Privacy

The SDK stores an anonymous ID (per public key) and the last customer info in `UserDefaults` and sends the ID and signed transactions to Tinker. `PrivacyInfo.xcprivacy` declares UserDefaults access (reason `CA92.1`), User ID, Payment Info (the Apple Pay token, sent to Stripe) and Purchase History collected for app functionality, no tracking. Update your App Store privacy answers to match.
