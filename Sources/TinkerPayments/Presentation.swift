import Foundation
import StoreKit

@MainActor final class SheetSlot {
    private var onClose: (@Sendable () -> Void)?
    var isBusy: Bool { onClose != nil }

    func take(_ onClose: @escaping @Sendable () -> Void) -> Bool {
        guard self.onClose == nil else { return false }
        self.onClose = onClose
        return true
    }

    func release() {
        let pending = onClose
        onClose = nil
        pending?()
    }

    func discard() { onClose = nil }
}

#if canImport(UIKit)
import SafariServices
import UIKit

@MainActor func topViewController() -> UIViewController? {
    var top = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        .flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController
    while let presented = top?.presentedViewController { top = presented }
    return top
}

final class SafariController: SFSafariViewController {
    var onGone: (@MainActor () -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || isMovingFromParent || presentingViewController == nil { onGone?() }
    }
}

final class LiveSheet: NSObject, PaymentSheet, SFSafariViewControllerDelegate, UIAdaptivePresentationControllerDelegate, @unchecked Sendable {
    @MainActor private var controller: SafariController?
    @MainActor private let slot = SheetSlot()

    @MainActor func present(_ url: URL, onClose: @escaping @Sendable () -> Void) throws {
        guard slot.take(onClose) else { throw TinkerError.presentationInProgress }
        guard let top = topViewController() else {
            slot.discard()
            throw TinkerError.noWindow
        }
        let controller = SafariController(url: url)
        controller.delegate = self
        controller.onGone = { [weak self] in self?.closed() }
        self.controller = controller
        top.present(controller, animated: true)
        controller.presentationController?.delegate = self
    }

    @MainActor func dismiss() {
        slot.discard()
        controller?.onGone = nil
        controller?.dismiss(animated: true)
        controller = nil
    }

    @MainActor private func closed() {
        controller = nil
        slot.release()
    }

    @MainActor func safariViewControllerDidFinish(_ controller: SFSafariViewController) { closed() }

    @MainActor func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { closed() }
}
#else
import AppKit

struct LiveSheet: PaymentSheet {
    @MainActor func present(_ url: URL, onClose: @escaping @Sendable () -> Void) throws { NSWorkspace.shared.open(url) }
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
