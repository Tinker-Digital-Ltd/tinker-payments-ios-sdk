import Foundation

#if canImport(UIKit)
import SwiftUI
import UIKit

struct PaywallView: View {
    @ObservedObject var model: PaywallModel

    var body: some View {
        NavigationView {
            List {
                if model.title != nil || model.subtitle != nil {
                    Section {
                        if let title = model.title { Text(title).font(.title2.bold()) }
                        if let subtitle = model.subtitle { Text(subtitle).foregroundColor(.secondary) }
                    }
                }
                Section {
                    ForEach(model.rows) { row in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(row.name).font(.headline)
                            Text([row.price, row.period].filter { !$0.isEmpty }.joined(separator: " ")).foregroundColor(.secondary)
                            Button("Buy") { Task { await model.buy(row.id) } }
                                .buttonStyle(.borderedProminent)
                                .disabled(model.isBusy)
                                .accessibilityLabel("Buy \(row.name), \([row.price, row.period].filter { !$0.isEmpty }.joined(separator: " "))")
                        }
                        .padding(.vertical, 4)
                    }
                }
                Section {
                    if model.isBusy { ProgressView().accessibilityLabel("Working") }
                    if let message = model.message { Text(message).foregroundColor(.red) }
                    Button("Restore purchases") { Task { await model.restorePurchases() } }
                        .disabled(model.isBusy)
                        .accessibilityLabel("Restore purchases")
                }
            }
            .navigationTitle(model.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { model.dismiss() }
                        .disabled(model.isBusy)
                        .accessibilityLabel("Close")
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

final class PaywallController: UIHostingController<PaywallView> {
    var onGone: (@MainActor () -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { onGone?() }
    }
}

struct LivePaywall: PaywallPresenter {
    @MainActor func present(_ model: PaywallModel, onClosed: @escaping @Sendable (PaywallResult) -> Void) throws {
        guard let top = topViewController() else { throw TinkerError.noWindow }
        let controller = PaywallController(rootView: PaywallView(model: model))
        controller.isModalInPresentation = true
        controller.onGone = { model.dismiss() }
        model.onClose = { [weak controller] result in
            Task { @MainActor in
                guard let controller, controller.presentingViewController != nil else { return onClosed(result) }
                controller.onGone = nil
                controller.dismiss(animated: true) { onClosed(result) }
            }
        }
        top.present(controller, animated: true)
    }
}
#else
struct LivePaywall: PaywallPresenter {
    @MainActor func present(_ model: PaywallModel, onClosed: @escaping @Sendable (PaywallResult) -> Void) throws {
        throw TinkerError.noWindow
    }
}
#endif
