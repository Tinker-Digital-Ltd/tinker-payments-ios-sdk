import XCTest
@testable import TinkerPayments

final class ModelShapeTests: XCTestCase {
    private struct Methods: Codable { let methods: [PaymentMethod] }

    private func examples() -> [URL] {
        Bundle.module.urls(forResourcesWithExtension: "json", subdirectory: "Fixtures/examples") ?? []
    }

    private func assertKept(_ original: Any, _ encoded: Any, path: String, file: StaticString = #filePath, line: UInt = #line) {
        switch original {
        case let dict as [String: Any]:
            guard let other = encoded as? [String: Any] else { return XCTFail("\(path) is not an object", file: file, line: line) }
            for (key, value) in dict {
                guard let kept = other[key] else { XCTFail("backend field \(path).\(key) is dropped", file: file, line: line); continue }
                assertKept(value, kept, path: "\(path).\(key)", file: file, line: line)
            }
        case let array as [Any]:
            guard let other = encoded as? [Any], other.count == array.count else { return XCTFail("\(path) array differs", file: file, line: line) }
            for (index, value) in array.enumerated() { assertKept(value, other[index], path: "\(path)[\(index)]", file: file, line: line) }
        case is NSNull:
            XCTAssertTrue(encoded is NSNull, "\(path) should stay null", file: file, line: line)
        default:
            break
        }
    }

    private func roundTrip<T: Codable>(_ type: T.Type, _ file: URL, _ data: Any) throws {
        let payload = try JSONSerialization.data(withJSONObject: data)
        let model = try TinkerJSON.decoder.decode(T.self, from: payload)
        let encoded = try JSONSerialization.jsonObject(with: try TinkerJSON.encoder.encode(model))
        assertKept(data, encoded, path: file.lastPathComponent)
    }

    func testNoBackendFieldIsDroppedForAnyExample() throws {
        var checked = 0
        for file in examples() {
            let name = file.lastPathComponent
            let root = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
            let data = root["data"] as Any
            switch true {
            case name.hasPrefix("offerings__"): try roundTrip(CustomerOfferings.self, file, data)
            case name.hasPrefix("entitlements-identifier__"): try roundTrip(EntitlementStatus.self, file, data)
            case name.hasPrefix("payment-methods__"): try roundTrip(Methods.self, file, data)
            case ["customer__", "login__", "attributes__", "purchases-restore__", "purchases__", "subscriptions-id-cancel__"].contains(where: name.hasPrefix):
                try roundTrip(CustomerInfo.self, file, data)
            default: continue
            }
            checked += 1
        }
        XCTAssertGreaterThanOrEqual(checked, 12)
    }

    func testProductExposesEveryField() throws {
        let data = try Data(contentsOf: Bundle.module.url(forResource: "offerings__get_200_offerings", withExtension: "json", subdirectory: "Fixtures/examples")!)
        let offerings: CustomerOfferings = try APIClient.decode(data, status: 200)
        let monthly = offerings.current!.packages[0].product
        let lifetime = offerings.current!.packages[1].product
        XCTAssertNil(monthly.accessPeriod)
        XCTAssertNil(monthly.productType)
        XCTAssertEqual(lifetime.productType, "non_consumable")
        XCTAssertEqual(lifetime.storeProductIDs["APP_STORE"], "com.acme.lifetime")
        XCTAssertTrue(lifetime.digital)
        XCTAssertEqual(lifetime.createdAt.timeIntervalSince1970, 1_764_579_600)
    }

    func testCustomerInfoExposesManagementURL() throws {
        let info: CustomerInfo = try APIClient.decode(fixture("customer"), status: 200)
        XCTAssertNil(info.managementURL)
        let json = #"{"success":true,"data":{"external_customer_id":"u","aliases":[],"first_seen":"2026-01-01T00:00:00Z","management_url":"https://x.test/m","entitlements":{"active":{},"all":{}},"active_subscriptions":[],"all_purchased_product_identifiers":[],"latest_expiration_date":null,"non_subscription_transactions":[],"attributes":{},"app_account_token":"6f1c1c3e-0f4b-4d8a-9a3e-2b7f6c0d9a11"}}"#
        let withURL: CustomerInfo = try APIClient.decode(Data(json.utf8), status: 200)
        XCTAssertEqual(withURL.managementURL, "https://x.test/m")
    }

    func testPackageEncodesStorePriceAndAvailability() async throws {
        let transport = StubTransport()
        transport.stub("GET client/offerings", fixture: "offerings")
        transport.stub("POST client/store_products", fixture: "store_products")
        let offerings = try await makeEngine(transport, FakeStore()).offerings()
        let json = try JSONSerialization.jsonObject(with: try TinkerJSON.encoder.encode(offerings.current!.packages[0])) as! [String: Any]
        XCTAssertEqual(Set(json.keys), ["identifier", "billing_period", "product", "store_price", "is_available", "offering_identifier"])
        XCTAssertTrue(json["store_price"] is NSNull)
        XCTAssertEqual(json["is_available"] as? Bool, false)
        let product = json["product"] as! [String: Any]
        XCTAssertEqual(product["digital"] as? Bool, true)
        XCTAssertNotNil(product["store_product_ids"] as? [String: String])
    }

    func testPaymentMethodMemberwiseInitRoundTrips() throws {
        let method = PaymentMethod(method: "mobile_money", name: "Mobile money", fields: [.init(name: "phone", required: true)], completes: "await_customer")
        let json = try JSONSerialization.jsonObject(with: try TinkerJSON.encoder.encode(method)) as! [String: Any]
        XCTAssertEqual(json["method"] as? String, "mobile_money")
        XCTAssertEqual((json["fields"] as? [[String: Any]])?.first?["name"] as? String, "phone")
        XCTAssertEqual(try TinkerJSON.decoder.decode(PaymentMethod.self, from: TinkerJSON.encoder.encode(method)), method)
        XCTAssertEqual(PaymentDetails(phone: "1").phone, "1")
    }

    func testPackageLookupLoadsOnceAndReturnsNilForUnknown() async throws {
        let transport = StubTransport()
        transport.stub("GET client/offerings", fixture: "offerings")
        transport.stub("POST client/store_products", fixture: "store_products")
        let engine = makeEngine(transport, FakeStore())
        let package = try await engine.package(offering: "default", identifier: "annual")
        XCTAssertEqual(package?.offeringIdentifier, "default")
        XCTAssertEqual(package?.storeProductID, "com.acme.pro.annual")
        let again = try await engine.package(offering: "default", identifier: "monthly")
        XCTAssertNotNil(again)
        XCTAssertEqual(transport.requests(to: "GET client/offerings").count, 1)
        let missing = try await engine.package(offering: "default", identifier: "nope")
        XCTAssertNil(missing)
        XCTAssertEqual(transport.requests(to: "GET client/offerings").count, 2)
    }

    func testInvalidPublicKeyMakesEveryCallThrowAnExplainedError() async throws {
        let tinker = Tinker()
        tinker.configure(publicKey: "sk_live_wrong", baseURL: nil, logLevel: .off)
        for call in [
            { _ = try await tinker.customerInfo() },
            { _ = try await tinker.offerings() },
            { _ = try await tinker.paymentMethods() },
            { _ = try await tinker.package(offering: "a", identifier: "b") }
        ] as [() async throws -> Void] {
            do { try await call(); XCTFail("expected error") } catch let error as TinkerError {
                guard case .notConfigured(let reason?) = error else { return XCTFail("expected notConfigured, got \(error)") }
                XCTAssertTrue(reason.contains("invalid"))
                XCTAssertTrue(error.localizedDescription.contains("pk_test_") && error.localizedDescription.contains("pk_live_"))
            }
        }
    }

    func testUnconfiguredErrorKeepsDefaultMessage() async throws {
        do { _ = try await Tinker().customerInfo(); XCTFail() } catch let error as TinkerError {
            XCTAssertTrue(error.localizedDescription.contains("Tinker.configure(publicKey:)"))
        }
    }
}
