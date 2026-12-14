import Foundation
import StoreKit

#if canImport(UIKit)
import SafariServices
import UIKit

@MainActor func topViewController() -> UIViewController? {
    var top = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        .flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController
    while let presented = top?.presentedViewController { top = presented }
    return top
}

final class LiveSheet: NSObject, PaymentSheet, SFSafariViewControllerDelegate, @unchecked Sendable {
    @MainActor private var controller: SFSafariViewController?
    @MainActor private var onClose: (@Sendable () -> Void)?

    @MainActor func present(_ url: URL, onClose: @escaping @Sendable () -> Void) {
        guard let top = topViewController() else {
            onClose()
            return
        }
        let controller = SFSafariViewController(url: url)
        controller.delegate = self
        self.controller = controller
        self.onClose = onClose
        top.present(controller, animated: true)
    }

    @MainActor func dismiss() {
        onClose = nil
        controller?.dismiss(animated: true)
        controller = nil
    }

    @MainActor func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        let close = onClose
        onClose = nil
        self.controller = nil
        close?()
    }
}
#else
import AppKit

struct LiveSheet: PaymentSheet {
    @MainActor func present(_ url: URL, onClose: @escaping @Sendable () -> Void) { NSWorkspace.shared.open(url) }
    @MainActor func dismiss() {}
}
#endif

extension Tinker {
    /// Opens the App Store's subscription management, where store-billed subscriptions are changed or cancelled.
    @MainActor public func showManageSubscriptions() async throws {
        #if canImport(UIKit)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        do {
            if let scene {
                try await AppStore.showManageSubscriptions(in: scene)
            } else {
                await UIApplication.shared.open(URL(string: "https://apps.apple.com/account/subscriptions")!)
            }
        } catch {
            throw TinkerError.store(underlying: error)
        }
        #else
        NSWorkspace.shared.open(URL(string: "https://apps.apple.com/account/subscriptions")!)
        #endif
    }
}
