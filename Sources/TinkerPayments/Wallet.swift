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
    @MainActor private var continuation: CheckedContinuation<ApplePayOutcome, Error>?
    @MainActor private var outcome = ApplePayOutcome.cancelled

    func canMakePayments() -> Bool { PKPaymentAuthorizationController.canMakePayments() }

    @MainActor func authorize(_ request: ApplePayRequest, confirm: @escaping @Sendable (ApplePayToken) async -> Bool) async throws -> ApplePayOutcome {
        let payment = PKPaymentRequest()
        payment.merchantIdentifier = request.merchantID
        payment.countryCode = request.country
        payment.currencyCode = request.currency
        payment.supportedNetworks = [.visa, .masterCard, .amex, .discover]
        payment.merchantCapabilities = .threeDSecure
        payment.paymentSummaryItems = [PKPaymentSummaryItem(label: request.label, amount: NSDecimalNumber(decimal: request.amount))]
        let controller = PKPaymentAuthorizationController(paymentRequest: payment)
        controller.delegate = self
        self.controller = controller
        self.confirm = confirm
        outcome = .cancelled
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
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
        continuation?.resume(with: result)
        continuation = nil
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
        let stripeToken = try await stripe("tokens", tokenFields, key: publishableKey)
        let method = try await stripe("payment_methods", [("type", "card"), ("card[token]", stripeToken)], key: publishableKey)
        let intentID = clientSecret.components(separatedBy: "_secret_")[0]
        let status = try await stripe(
            "payment_intents/\(Engine.pathComponent(intentID))/confirm", [("client_secret", clientSecret), ("payment_method", method)],
            key: publishableKey, field: "status")
        return ["succeeded", "requires_capture", "processing"].contains(status)
    }

    private func stripe(_ path: String, _ fields: [(String, String)], key: String, field: String = "id") async throws -> String {
        var request = URLRequest(url: URL(string: "https://api.stripe.com/v1/" + path)!)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = fields.map { "\(Engine.pathComponent($0.0))=\(Engine.pathComponent($0.1))" }.joined(separator: "&").data(using: .utf8)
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
