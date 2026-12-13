import StoreKit
import SwiftUI
import TinkerPayments

@MainActor
final class Model: ObservableObject {
    @Published var publicKey = ""
    @Published var baseURL = ""
    @Published var offerings: CustomerOfferings?
    @Published var info: CustomerInfo?
    @Published var message = ""
    private var updates: Task<Void, Never>?

    func configure() async {
        Tinker.configure(publicKey: publicKey, baseURL: URL(string: baseURL), logLevel: .debug)
        updates?.cancel()
        updates = Task { for await info in Tinker.shared.customerInfoUpdates { self.info = info } }
        await run {
            self.offerings = try await Tinker.shared.offerings()
            self.info = try await Tinker.shared.customerInfo()
            self.message = "Loaded"
        }
    }

    func buy(_ package: Package) async {
        await run {
            switch try await Tinker.shared.purchase(package) {
            case .success(let info): self.info = info; self.message = "Purchased"
            case .userCancelled: self.message = "Cancelled"
            case .pending: self.message = "Pending approval"
            }
        }
    }

    func restore() async {
        await run {
            self.info = try await Tinker.shared.restorePurchases()
            self.message = "Restored"
        }
    }

    private func run(_ work: () async throws -> Void) async {
        do { try await work() } catch { message = error.localizedDescription }
    }
}

struct ContentView: View {
    @StateObject private var model = Model()

    var body: some View {
        NavigationView {
            List {
                Section("Setup") {
                    TextField("Public key (pk_test_...)", text: $model.publicKey)
                    TextField("Base URL (optional)", text: $model.baseURL)
                    Button("Configure and load") { Task { await model.configure() } }
                        .disabled(model.publicKey.isEmpty)
                }
                if !model.message.isEmpty {
                    Section("Status") { Text(model.message).font(.footnote) }
                }
                if let offering = model.offerings?.current {
                    Section(offering.displayName) {
                        ForEach(offering.packages, id: \.identifier) { package in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(package.storeProduct?.displayName ?? package.product.name)
                                    if !package.isAvailable {
                                        Text("Not returned by the App Store").font(.caption).foregroundColor(.red)
                                    }
                                }
                                Spacer()
                                Button(package.storeProduct?.displayPrice ?? "Unavailable") {
                                    Task { await model.buy(package) }
                                }
                                .disabled(!package.isAvailable)
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                    Section { Button("Restore purchases") { Task { await model.restore() } } }
                }
                if let info = model.info {
                    Section("Active entitlements") {
                        if info.entitlements.active.isEmpty { Text("None") }
                        ForEach(info.entitlements.active.keys.sorted(), id: \.self) { Text($0) }
                    }
                }
            }
            .navigationTitle("Tinker Sample")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        }
        .navigationViewStyle(.stack)
    }
}
