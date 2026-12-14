import PassKit
import XCTest
@testable import TinkerPayments

private final class FakeKeychain: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    var updateStatus: OSStatus = errSecSuccess
    var addStatus: OSStatus = errSecSuccess
    var deleteStatus: OSStatus = errSecSuccess
    private(set) var calls: [String] = []
    private(set) var lastUpdate: [String: Any] = [:]
    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus { lock.withLock { calls.append("update"); lastUpdate = attributes; return updateStatus } }
    func add(_ item: [String: Any]) -> OSStatus { lock.withLock { calls.append("add"); return addStatus } }
    func delete(_ query: [String: Any]) -> OSStatus { lock.withLock { calls.append("delete"); return deleteStatus } }
}

final class PresentationCoreTests: XCTestCase {
    @MainActor func testSheetSlotAllowsOneSheetAndClosesOnce() {
        let slot = SheetSlot()
        let closes = Counter()
        XCTAssertTrue(slot.take { closes.bump() })
        XCTAssertFalse(slot.take { closes.bump() })
        slot.release()
        slot.release()
        XCTAssertEqual(closes.count, 1)
        XCTAssertTrue(slot.take { closes.bump() })
        slot.discard()
        slot.release()
        XCTAssertEqual(closes.count, 1)
    }

    @MainActor func testContinuationSlotRejectsASecondWaiterAndResumesTheFirstOnce() async throws {
        let slot = ContinuationSlot<Int>()
        let first = Task { @MainActor in try await slot.wait {} }
        while !slot.isBusy { await Task.yield() }
        do { _ = try await slot.wait {}; XCTFail("expected error") } catch { XCTAssertEqual((error as? TinkerError)?.apiCode, "PRESENTATION_IN_PROGRESS") }
        slot.resume(.success(1))
        slot.resume(.success(2))
        let value = try await first.value
        XCTAssertEqual(value, 1)
    }

    func testAwaitOnceResumesOnceWhateverTheBodyDoes() async {
        let value: Int = await awaitOnce { resume in resume(1); resume(2); resume(3) }
        XCTAssertEqual(value, 1)
    }

    func testKeychainUpdatesInPlaceAndKeepsTheOldTokenOnFailure() {
        let backend = FakeKeychain()
        let store = KeychainTokenStore(account: "a", backend: backend)
        store.save("new")
        XCTAssertEqual(backend.calls, ["update"])
        backend.updateStatus = errSecInteractionNotAllowed
        store.save("newer")
        XCTAssertEqual(backend.calls, ["update", "update"])
        backend.updateStatus = errSecItemNotFound
        store.save("first")
        XCTAssertEqual(backend.calls, ["update", "update", "update", "add"])
        store.save(nil)
        XCTAssertEqual(backend.calls.last, "delete")
    }

    func testAFailedDeleteOnLogOutOverwritesTheTokenSoItIsNotUsed() {
        let backend = FakeKeychain()
        backend.deleteStatus = errSecInteractionNotAllowed
        KeychainTokenStore(account: "a", backend: backend).save(nil)
        XCTAssertEqual(backend.calls, ["delete", "update"])
        XCTAssertEqual(backend.lastUpdate[kSecValueData as String] as? Data, Data())
    }

    func testApplePaySummaryAmountFollowsTheCurrencyDigits() {
        func amount(_ value: Decimal, _ currency: String) -> String {
            let request = ApplePayRequest(merchantID: "m", label: "L", amount: value, currency: currency, country: "US").paymentRequest()
            return request.paymentSummaryItems[0].amount.stringValue
        }
        XCTAssertEqual(amount(1000, "JPY"), "1000")
        XCTAssertEqual(amount(Decimal(string: "1000.5")!, "JPY"), "1001")
        XCTAssertEqual(amount(Decimal(string: "1.234")!, "KWD"), "1.234")
        XCTAssertEqual(amount(Decimal(string: "19.999")!, "USD"), "20")
        XCTAssertEqual(amount(Decimal(string: "19.99")!, "USD"), "19.99")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}
