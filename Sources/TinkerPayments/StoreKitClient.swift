import Foundation
import StoreKit

struct StoreTransaction: Sendable {
    let jws: String
    let isVerified: Bool
    let finish: @Sendable () async -> Void
}

enum StorePurchaseOutcome: Sendable {
    case purchased(StoreTransaction)
    case cancelled
    case pending
}

protocol StoreKitClient: Sendable {
    func products(for ids: [String]) async throws -> [Product]
    func purchase(productID: String, package: String, appAccountToken: UUID) async throws -> StorePurchaseOutcome
    func currentEntitlements() async -> [StoreTransaction]
    func unfinished() async -> [StoreTransaction]
    func updates() -> AsyncStream<StoreTransaction>
}

extension StoreTransaction {
    init(_ result: VerificationResult<Transaction>) {
        switch result {
        case .verified(let transaction), .unverified(let transaction, _):
            self.init(jws: result.jwsRepresentation, isVerified: result.isVerified) { await transaction.finish() }
        }
    }
}

extension VerificationResult {
    var isVerified: Bool {
        if case .verified = self { return true }
        return false
    }
}

struct LiveStoreKit: StoreKitClient {
    func products(for ids: [String]) async throws -> [Product] {
        try await Product.products(for: ids)
    }

    func purchase(productID: String, package: String, appAccountToken: UUID) async throws -> StorePurchaseOutcome {
        do {
            guard let product = try await Product.products(for: [productID]).first else {
                throw TinkerError.productUnavailable(productID: productID, package: package)
            }
            switch try await product.purchase(options: [.appAccountToken(appAccountToken)]) {
            case .success(let result): return .purchased(StoreTransaction(result))
            case .userCancelled: return .cancelled
            case .pending: return .pending
            @unknown default: return .pending
            }
        } catch StoreKitError.userCancelled {
            return .cancelled
        } catch let error as TinkerError {
            throw error
        } catch {
            throw TinkerError.store(underlying: error)
        }
    }

    func currentEntitlements() async -> [StoreTransaction] {
        var transactions: [StoreTransaction] = []
        for await result in Transaction.currentEntitlements { transactions.append(StoreTransaction(result)) }
        return transactions
    }

    func unfinished() async -> [StoreTransaction] {
        var transactions: [StoreTransaction] = []
        for await result in Transaction.unfinished { transactions.append(StoreTransaction(result)) }
        return transactions
    }

    func updates() -> AsyncStream<StoreTransaction> {
        AsyncStream { continuation in
            let task = Task {
                for await result in Transaction.updates { continuation.yield(StoreTransaction(result)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
