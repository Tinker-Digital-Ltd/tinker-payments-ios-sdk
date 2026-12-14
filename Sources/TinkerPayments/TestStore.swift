import Foundation

enum TestStoreChoice: Sendable {
    case purchase, fail, cancel
}

protocol TestStorePrompt: Sendable {
    func ask(_ package: Package) async throws -> TestStoreChoice
}

struct TestStoreFailure: LocalizedError {
    let productName: String
    var errorDescription: String? { "The test purchase of \(productName) was failed on purpose in the Tinker test store." }
}

extension Package {
    var testStoreMessage: String {
        let price = displayPrice ?? ""
        let period = billingPeriod.map { " (\($0))" } ?? ""
        return "\(product.name) for \(price)\(period).\nThis is Tinker's test store: no money moves."
    }
}

func awaitOnce<T: Sendable>(_ body: (@escaping @Sendable (T) -> Void) -> Void) async -> T {
    await withCheckedContinuation { continuation in
        let once = ClosedFlag()
        body { value in if once.claim() { continuation.resume(returning: value) } }
    }
}

#if canImport(UIKit)
import UIKit

struct LiveTestStorePrompt: TestStorePrompt {
    func ask(_ package: Package) async throws -> TestStoreChoice {
        guard let top = await MainActor.run(body: { topViewController() }) else { throw TinkerError.noWindow }
        return await awaitOnce { resume in
            Task { @MainActor in
                let alert = UIAlertController(title: "Test purchase", message: package.testStoreMessage, preferredStyle: .alert)
                for (title, choice, style) in [("Purchase", TestStoreChoice.purchase, UIAlertAction.Style.default), ("Fail", .fail, .destructive), ("Cancel", .cancel, .cancel)] {
                    alert.addAction(UIAlertAction(title: title, style: style) { _ in resume(choice) })
                }
                top.present(alert, animated: true) { if alert.presentingViewController == nil { resume(.cancel) } }
                try? await Task.sleep(nanoseconds: 300_000_000)
                if alert.presentingViewController == nil { resume(.cancel) }
            }
        }
    }
}
#else
import AppKit

struct LiveTestStorePrompt: TestStorePrompt {
    func ask(_ package: Package) async throws -> TestStoreChoice {
        await MainActor.run {
            let alert = NSAlert()
            alert.messageText = "Test purchase"
            alert.informativeText = package.testStoreMessage
            ["Purchase", "Fail", "Cancel"].forEach { alert.addButton(withTitle: $0) }
            switch alert.runModal() {
            case .alertFirstButtonReturn: return .purchase
            case .alertSecondButtonReturn: return .fail
            default: return .cancel
            }
        }
    }
}
#endif
