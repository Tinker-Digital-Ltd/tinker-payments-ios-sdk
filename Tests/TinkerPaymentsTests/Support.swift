import Foundation
import StoreKit
import XCTest
@testable import TinkerPayments

func fixture(_ name: String) -> Data {
    let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")!
    return try! Data(contentsOf: url)
}

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    func add(_ item: String) {
        lock.lock(); items.append(item); lock.unlock()
    }

    var all: [String] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
}

func eventually(timeout: TimeInterval = 2, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
    XCTAssertTrue(condition(), "condition not met in time", file: file, line: line)
}

enum StubResponse {
    case json(Int, Data, [String: String] = [:])
    case failure(Error)
}

final class StubTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var routes: [String: StubResponse] = [:]
    private var queues: [String: [StubResponse]] = [:]
    private(set) var requests: [URLRequest] = []
    let recorder: Recorder
    var onSend: (@Sendable (String) async -> Void)?

    init(recorder: Recorder = Recorder()) { self.recorder = recorder }

    func stub(_ route: String, _ response: StubResponse) {
        lock.lock(); routes[route] = response; lock.unlock()
    }

    func stubSequence(_ route: String, _ responses: [StubResponse]) {
        lock.withLock { queues[route] = responses }
    }

    func stub(_ route: String, status: Int = 200, fixture name: String) {
        stub(route, .json(status, fixture(name)))
    }

    func requests(to route: String) -> [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return requests.filter { Self.route($0) == route }
    }

    func body(of request: URLRequest) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
    }

    static func route(_ request: URLRequest) -> String {
        "\(request.httpMethod ?? "GET") \(request.url!.path.replacingOccurrences(of: "/v1/", with: ""))"
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let route = Self.route(request)
        let response: StubResponse? = lock.withLock {
            requests.append(request)
            if var queue = queues[route], !queue.isEmpty {
                let next = queue.removeFirst()
                queues[route] = queue
                return next
            }
            return routes[route]
        }
        recorder.add("http \(route)")
        await onSend?(route)
        switch response {
        case .json(let status, let data, let headers)?:
            return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
        case .failure(let error)?:
            throw error
        case nil:
            XCTFail("Unstubbed request \(route)")
            throw URLError(.badServerResponse)
        }
    }
}

final class FakeStore: StoreKitClient, @unchecked Sendable {
    private let lock = NSLock()
    var outcome: StorePurchaseOutcome = .cancelled
    var entitlements: [StoreTransaction] = []
    var unfinishedList: [StoreTransaction] = []
    var productList: [Product] = []
    var productsError: Error?
    private(set) var purchased: [(productID: String, token: UUID)] = []
    private var continuation: AsyncStream<StoreTransaction>.Continuation?
    let recorder: Recorder

    init(recorder: Recorder = Recorder()) { self.recorder = recorder }

    func transaction(verified: Bool = true, jws: String = "jws-1") -> StoreTransaction {
        StoreTransaction(jws: jws, isVerified: verified) { [recorder] in recorder.add("finish \(jws)") }
    }

    func emit(_ transaction: StoreTransaction) { continuation?.yield(transaction) }

    func products(for ids: [String]) async throws -> [Product] {
        if let productsError { throw productsError }
        return productList
    }

    func purchase(productID: String, package: String, appAccountToken: UUID) async throws -> StorePurchaseOutcome {
        lock.withLock { purchased.append((productID, appAccountToken)) }
        return outcome
    }

    func currentEntitlements() async -> [StoreTransaction] { entitlements }

    func unfinished() async -> [StoreTransaction] { unfinishedList }

    private(set) var updatesCalls = 0

    func updates() -> AsyncStream<StoreTransaction> {
        lock.withLock { updatesCalls += 1 }
        return AsyncStream { continuation = $0 }
    }
}

final class InMemoryTokenStore: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?

    init(_ token: String? = nil) { self.token = token }
    func load() -> String? { lock.withLock { token } }
    func save(_ token: String?) { lock.withLock { self.token = token } }
}

final class FakeSheet: PaymentSheet, @unchecked Sendable {
    private let lock = NSLock()
    private var onClose: (@Sendable () -> Void)?
    private(set) var presented: [URL] = []
    private(set) var dismissals = 0
    var error: Error?

    @MainActor func present(_ url: URL, onClose: @escaping @Sendable () -> Void) throws {
        if let error { throw error }
        lock.withLock { presented.append(url); self.onClose = onClose }
    }

    @MainActor func dismiss() { lock.withLock { dismissals += 1 } }

    func closeByCustomer() { lock.withLock { onClose }?() }
}

final class FakePaywall: PaywallPresenter, @unchecked Sendable {
    private let lock = NSLock()
    private var models: [PaywallModel] = []
    var error: Error?

    var model: PaywallModel? { lock.withLock { models.last } }
    var shown: Int { lock.withLock { models.count } }

    @MainActor func present(_ model: PaywallModel, onClosed: @escaping @Sendable (PaywallResult) -> Void) throws {
        if let error { throw error }
        model.onClose = onClosed
        lock.withLock { models.append(model) }
    }
}

final class FakeApplePay: ApplePaySheet, @unchecked Sendable {
    var available = true
    var cancels = false
    private let lock = NSLock()
    private(set) var requests: [ApplePayRequest] = []
    private(set) var completedWith: Bool?

    func canMakePayments() -> Bool { available }

    @MainActor func authorize(_ request: ApplePayRequest, confirm: @escaping @Sendable (ApplePayToken) async -> Bool) async throws -> ApplePayOutcome {
        lock.withLock { requests.append(request) }
        if cancels { return .cancelled }
        let paid = await confirm(ApplePayToken(paymentData: Data("{\"data\":1}".utf8), instrumentName: "Visa 1111", network: "Visa", transactionID: "tx1"))
        lock.withLock { completedWith = paid }
        return paid ? .paid : .failed
    }
}

final class FakeClock: PaymentClock, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var sleeps: [TimeInterval] = []
    var onSleep: (@Sendable (Int) -> Void)?
    var blocks = false

    func sleep(_ seconds: TimeInterval) async throws {
        let count = lock.withLock { () -> Int in sleeps.append(seconds); return sleeps.count }
        onSleep?(count)
        if blocks { try await Task.sleep(nanoseconds: 3_600_000_000_000) }
    }
}

final class FakeTestStore: TestStorePrompt, @unchecked Sendable {
    private let lock = NSLock()
    var choice: TestStoreChoice = .cancel
    var error: Error?
    private(set) var asked: [Package] = []

    func ask(_ package: Package) async throws -> TestStoreChoice {
        if let error { throw error }
        return lock.withLock { asked.append(package); return choice }
    }
}

func makeDefaults() -> UserDefaults {
    let name = "tinker-tests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

func makeEngine(
    _ transport: StubTransport, _ store: FakeStore, defaults: UserDefaults = makeDefaults(), tokens: TokenStore = InMemoryTokenStore(), sheet: PaymentSheet = FakeSheet(), clock: PaymentClock = FakeClock(),
    applePay: ApplePaySheet = FakeApplePay(), applePayMerchantID: String? = nil, paywall: PaywallPresenter = FakePaywall(),
    publicKey: String = "pk_live_abc", logLevel: LogLevel = .off, testStore: TestStorePrompt = FakeTestStore(),
    now: @escaping @Sendable () -> Date = { Date() }, publish: @escaping @Sendable (CustomerInfo) -> Void = { _ in }
) -> Engine {
    Engine(
        api: APIClient(publicKey: publicKey, baseURL: nil, transport: transport), store: store, defaults: defaults, tokens: tokens, sheet: sheet, clock: clock,
        log: Log(level: logLevel), applePay: applePay, applePayMerchantID: applePayMerchantID, paywall: paywall, testStore: testStore, now: now, publish: publish)
}

func loadPackage(_ identifier: String, engine: Engine, transport: StubTransport) async throws -> Package {
    transport.stub("GET client/offerings", fixture: "offerings")
    transport.stub("POST client/store_products", fixture: "store_products")
    let offerings = try await engine.offerings()
    return offerings.offerings[0].packages.first { $0.identifier == identifier }!
}
