import Combine
import Foundation

/// What `Tinker.shared.presentPaywall` ended with.
public enum PaywallResult: Equatable, Sendable {
    case purchased(CustomerInfo)
    /// A restore found an entitlement that the offering's products grant.
    case restored(CustomerInfo)
    /// The customer closed the paywall without buying.
    case dismissed
}

struct PaywallRow: Identifiable, Equatable {
    let id: String
    let name: String
    let price: String
    let period: String
}

protocol PaywallPresenter: Sendable {
    @MainActor func present(_ model: PaywallModel, onClosed: @escaping @Sendable (PaywallResult) -> Void) throws
}

@MainActor final class PaywallModel: ObservableObject {
    enum State: Equatable {
        case idle, purchasing(String), restoring, failed(String), closed(PaywallResult)
    }

    @Published private(set) var state = State.idle
    let name: String
    let title: String?
    let subtitle: String?
    let rows: [PaywallRow]
    var onClose: (@Sendable (PaywallResult) -> Void)?
    private let packages: [Package]
    private let granting: Set<String>
    private let purchase: @Sendable (Package) async throws -> PurchaseResult
    private let restore: @Sendable () async throws -> CustomerInfo

    init(
        offering: Offering, purchase: @escaping @Sendable (Package) async throws -> PurchaseResult,
        restore: @escaping @Sendable () async throws -> CustomerInfo
    ) {
        name = offering.displayName
        title = offering.metadata?["title"]?.text
        subtitle = offering.metadata?["subtitle"]?.text
        packages = offering.packages.filter(\.isAvailable)
        rows = packages.map {
            PaywallRow(id: $0.identifier, name: $0.product.name, price: $0.displayPrice ?? "", period: $0.periodDescription)
        }
        granting = Set(offering.packages.flatMap { [$0.product.id] + $0.product.storeProductIDs.values })
        self.purchase = purchase
        self.restore = restore
    }

    var isBusy: Bool {
        switch state {
        case .purchasing, .restoring: return true
        default: return false
        }
    }

    var message: String? {
        if case .failed(let message) = state { return message }
        return nil
    }

    func buy(_ id: String) async {
        guard !isBusy, !isClosed, let package = packages.first(where: { $0.identifier == id }) else { return }
        state = .purchasing(id)
        do {
            switch try await purchase(package) {
            case .success(let info): close(.purchased(info))
            case .userCancelled: reopen(.idle)
            case .pending: reopen(.failed("Your purchase is waiting for approval. It will unlock once it is approved."))
            }
        } catch {
            reopen(.failed(error.localizedDescription))
        }
    }

    func restorePurchases() async {
        guard !isBusy, !isClosed else { return }
        state = .restoring
        do {
            let info = try await restore()
            if info.entitlements.active.values.contains(where: { $0.productIdentifier.map(granting.contains) ?? false }) {
                close(.restored(info))
            } else {
                reopen(.failed("No purchases to restore were found."))
            }
        } catch {
            reopen(.failed(error.localizedDescription))
        }
    }

    func dismiss() { close(.dismissed) }

    private var isClosed: Bool {
        if case .closed = state { return true }
        return false
    }

    private func reopen(_ next: State) {
        if !isClosed { state = next }
    }

    private func close(_ result: PaywallResult) {
        guard !isClosed else { return }
        state = .closed(result)
        let notify = onClose
        onClose = nil
        notify?(result)
    }
}

private extension JSONValue {
    var text: String? {
        if case .string(let value) = self, !value.isEmpty { return value }
        return nil
    }
}

extension Package {
    var periodDescription: String {
        guard let billingPeriod else {
            return product.accessPeriod == nil && product.productType == "consumable" ? "" : Self.accessDescription(product.accessPeriod)
        }
        let words = ["weekly": "week", "monthly": "month", "quarterly": "quarter", "semi-annual": "6 months", "annual": "year"]
        return "per " + (words[billingPeriod] ?? billingPeriod)
    }

    private static func accessDescription(_ period: String?) -> String {
        let units = ["H": "hour", "D": "day", "W": "week"]
        guard let period, let match = try? NSRegularExpression(pattern: "^P(?:(\\d+)([DW])|T(\\d+)(H))$").firstMatch(in: period, range: NSRange(period.startIndex..., in: period))
        else { return "Lifetime access" }
        let groups = (1...4).map { Range(match.range(at: $0), in: period).map { String(period[$0]) } }
        guard let count = groups[0] ?? groups[2], let unit = (groups[1] ?? groups[3]).flatMap({ units[$0] }) else { return "Lifetime access" }
        return "Access for \(count) \(unit)\(count == "1" ? "" : "s")"
    }
}
