import Foundation
import PassKit
#if os(macOS)
import AppKit
#endif

struct ApplePayRequest: Sendable {
    let merchantID: String
    let label: String
    let amount: Decimal
    let currency: String
    let country: String
}

struct ApplePayToken: Sendable {
    let paymentData: Data
    let instrumentName: String?
    let network: String?
    let transactionID: String
}

extension ApplePayRequest {
    var summaryAmount: NSDecimalNumber {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = currency
        let rounding = NSDecimalNumberHandler(
            roundingMode: .plain, scale: Int16(formatter.maximumFractionDigits), raiseOnExactness: false,
            raiseOnOverflow: false, raiseOnUnderflow: false, raiseOnDivideByZero: false)
        return NSDecimalNumber(decimal: amount).rounding(accordingToBehavior: rounding)
    }

    func paymentRequest() -> PKPaymentRequest {
        let payment = PKPaymentRequest()
        payment.merchantIdentifier = merchantID
        payment.countryCode = country
        payment.currencyCode = currency
        payment.supportedNetworks = [.visa, .masterCard, .amex, .discover]
        payment.merchantCapabilities = .threeDSecure
        payment.paymentSummaryItems = [PKPaymentSummaryItem(label: label, amount: summaryAmount)]
        return payment
    }
}

@MainActor final class ContinuationSlot<T: Sendable> {
    private var continuation: CheckedContinuation<T, Error>?
    var isBusy: Bool { continuation != nil }

    func wait(_ start: () -> Void) async throws -> T {
        guard continuation == nil else { throw TinkerError.presentationInProgress }
        return try await withCheckedThrowingContinuation {
            continuation = $0
            start()
        }
    }

    func resume(_ result: Result<T, Error>) {
        let pending = continuation
        continuation = nil
        pending?.resume(with: result)
    }
}

enum ApplePayOutcome: Sendable {
    case cancelled, paid, failed
}

protocol ApplePaySheet: Sendable {
    func canMakePayments() -> Bool
    @MainActor func authorize(_ request: ApplePayRequest, confirm: @escaping @Sendable (ApplePayToken) async -> Bool) async throws -> ApplePayOutcome
}

final class LiveApplePay: NSObject, ApplePaySheet, PKPaymentAuthorizationControllerDelegate, @unchecked Sendable {
    @MainActor private var controller: PKPaymentAuthorizationController?
    @MainActor private var confirm: (@Sendable (ApplePayToken) async -> Bool)?
    @MainActor private let slot = ContinuationSlot<ApplePayOutcome>()
    @MainActor private var outcome = ApplePayOutcome.cancelled

    func canMakePayments() -> Bool { PKPaymentAuthorizationController.canMakePayments() }

    @MainActor func authorize(_ request: ApplePayRequest, confirm: @escaping @Sendable (ApplePayToken) async -> Bool) async throws -> ApplePayOutcome {
        guard !slot.isBusy else { throw TinkerError.presentationInProgress }
        let controller = PKPaymentAuthorizationController(paymentRequest: request.paymentRequest())
        controller.delegate = self
        self.controller = controller
        self.confirm = confirm
        outcome = .cancelled
        return try await slot.wait {
            Task { @MainActor in
                guard await controller.present() else {
                    self.finish(.failure(TinkerError.api(code: "APPLE_PAY_UNAVAILABLE", message: "The Apple Pay sheet could not be shown. Check that the device has a card in Wallet and that the app has the Apple Pay capability for the merchant ID.", status: 0)))
                    return
                }
            }
        }
    }

    @MainActor private func finish(_ result: Result<ApplePayOutcome, Error>) {
        controller = nil
        confirm = nil
        slot.resume(result)
    }

    func paymentAuthorizationController(
        _ controller: PKPaymentAuthorizationController, didAuthorizePayment payment: PKPayment,
        handler completion: @escaping (PKPaymentAuthorizationResult) -> Void
    ) {
        Task { @MainActor in
            let token = ApplePayToken(
                paymentData: payment.token.paymentData, instrumentName: payment.token.paymentMethod.displayName,
                network: payment.token.paymentMethod.network?.rawValue, transactionID: payment.token.transactionIdentifier)
            let paid = await confirm?(token) ?? false
            outcome = paid ? .paid : .failed
            completion(PKPaymentAuthorizationResult(status: paid ? .success : .failure, errors: nil))
        }
    }

    #if os(macOS)
    func presentationWindow(for controller: PKPaymentAuthorizationController) -> NSWindow? { NSApp.keyWindow }
    #endif

    func paymentAuthorizationControllerDidFinish(_ controller: PKPaymentAuthorizationController) {
        Task { @MainActor in
            await controller.dismiss()
            finish(.success(outcome))
        }
    }
}

extension APIClient {
    func confirmApplePay(_ token: ApplePayToken, clientSecret: String, publishableKey: String) async throws -> Bool {
        var tokenFields = [("pk_token", String(data: token.paymentData, encoding: .utf8) ?? ""), ("pk_token_transaction_id", token.transactionID)]
        if let name = token.instrumentName { tokenFields.append(("pk_token_instrument_name", name)) }
        if let network = token.network { tokenFields.append(("pk_token_payment_network", network)) }
        let intentPath = "payment_intents/\(Engine.pathComponent(clientSecret.components(separatedBy: "_secret_")[0]))"
        let paidStates: Set<String> = ["succeeded", "requires_capture", "processing"]
        func alreadyPaid() async -> Bool {
            let status = try? await stripe(intentPath, [("client_secret", clientSecret)], key: publishableKey, field: "status", method: "GET")
            return status.map(paidStates.contains) == true
        }
        if await alreadyPaid() { return true }
        let stripeToken = try await stripe("tokens", tokenFields, key: publishableKey)
        let method = try await stripe("payment_methods", [("type", "card"), ("card[token]", stripeToken)], key: publishableKey)
        do {
            let status = try await stripe(
                intentPath + "/confirm", [("client_secret", clientSecret), ("payment_method", method)], key: publishableKey, field: "status")
            return paidStates.contains(status)
        } catch {
            if await alreadyPaid() { return true }
            throw error
        }
    }

    private func stripe(_ path: String, _ fields: [(String, String)], key: String, field: String = "id", method: String = "POST") async throws -> String {
        let form = fields.map { "\(Engine.pathComponent($0.0))=\(Engine.pathComponent($0.1))" }.joined(separator: "&")
        var request = URLRequest(url: URL(string: "https://api.stripe.com/v1/" + path + (method == "GET" ? "?" + form : ""))!)
        request.httpMethod = method
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        if method == "POST" {
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = form.data(using: .utf8)
        }
        let data: Data, response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TinkerError.network(underlying: error)
        }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if response.statusCode >= 400 || object?[field] == nil {
            let failure = object?["error"] as? [String: Any]
            throw TinkerError.api(
                code: failure?["code"] as? String, message: failure?["message"] as? String ?? "Apple Pay could not be confirmed",
                status: response.statusCode)
        }
        return object?[field] as? String ?? ""
    }
}
