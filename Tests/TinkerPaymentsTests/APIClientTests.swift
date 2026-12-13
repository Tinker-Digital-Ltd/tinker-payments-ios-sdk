import XCTest
@testable import TinkerPayments

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
    nonisolated(unsafe) static var failure: Error?
    nonisolated(unsafe) static var headers: [String: String] = [:]
    nonisolated(unsafe) static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var request = self.request
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            request.httpBody = data
        }
        Self.lastRequest = request
        if let failure = Self.failure {
            client?.urlProtocol(self, didFailWithError: failure)
            return
        }
        let (status, data) = Self.handler!(request)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: Self.headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class APIClientTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        session = URLSession(configuration: configuration)
        StubURLProtocol.failure = nil
        StubURLProtocol.headers = [:]
        StubURLProtocol.handler = { _ in (200, fixture("customer")) }
    }

    private func client(_ key: String = "pk_test_abc", baseURL: URL? = nil) -> APIClient {
        APIClient(publicKey: key, baseURL: baseURL, transport: session)
    }

    func testBaseURLPerKey() {
        XCTAssertEqual(APIClient.resolveBaseURL(publicKey: "pk_live_x", override: nil), "https://api.tinkerpayments.com/v1/")
        XCTAssertEqual(APIClient.resolveBaseURL(publicKey: "pk_test_x", override: nil), "https://sandbox-api.tinkerpayments.com/v1/")
        XCTAssertEqual(APIClient.resolveBaseURL(publicKey: "pk_test_x", override: URL(string: "http://localhost:8080/")), "http://localhost:8080/v1/")
        XCTAssertEqual(APIClient.resolveBaseURL(publicKey: "pk_live_x", override: URL(string: "http://localhost:8080/v1")), "http://localhost:8080/v1/")
    }

    func testAnonymousRequestHeaders() async throws {
        let _: CustomerInfo = try await client().request("GET", "client/customer", token: nil, anonymousID: "$anonymous:abc")
        let request = StubURLProtocol.lastRequest!
        XCTAssertEqual(request.url?.absoluteString, "https://sandbox-api.tinkerpayments.com/v1/client/customer")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Public-Key"), "pk_test_abc")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Tinker-SDK"), "ios/0.1.0")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Anonymous-Id"), "$anonymous:abc")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testIdentifiedRequestHeaders() async throws {
        let _: CustomerInfo = try await client().request("GET", "client/customer", token: "tok", anonymousID: nil)
        let request = StubURLProtocol.lastRequest!
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Anonymous-Id"))
    }

    func testLoginSendsBoth() async throws {
        let _: CustomerInfo = try await client().request("POST", "client/login", token: "tok", anonymousID: "$anonymous:abc")
        let request = StubURLProtocol.lastRequest!
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Anonymous-Id"), "$anonymous:abc")
    }

    func testBodyIsJSON() async throws {
        let _: CustomerInfo = try await client().request(
            "POST", "client/purchases", body: ["store": "APP_STORE", "signed_transaction": "jws"], token: nil, anonymousID: "$anonymous:abc")
        let request = StubURLProtocol.lastRequest!
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: String]
        XCTAssertEqual(body, ["store": "APP_STORE", "signed_transaction": "jws"])
    }

    func testEnvelopeIsUnwrappedAndDatesParse() async throws {
        let info: CustomerInfo = try await client().request("GET", "client/customer", token: nil, anonymousID: "a")
        XCTAssertEqual(info.appAccountToken, UUID(uuidString: "6f1c1c3e-0f4b-4d8a-9a3e-2b7f6c0d9a11"))
        XCTAssertEqual(info.firstSeen.timeIntervalSince1970, 1_796_117_400.123, accuracy: 0.001)
    }

    func testEntitlementKeysKeepTheirCase() throws {
        let info: CustomerInfo = try APIClient.decode(fixture("customer_pro"), status: 200)
        XCTAssertEqual(info.entitlements.active["pro_plus"]?.isActive, true)
        XCTAssertEqual(info.attributes["seats"], .number(3))
        XCTAssertEqual(info.attributes["plan_note"], .string("beta"))
    }

    func testBackendErrorKeepsCodeMessageAndStatus() async throws {
        StubURLProtocol.handler = { _ in (400, fixture("error_invalid_transaction")) }
        do {
            let _: CustomerInfo = try await client().request("POST", "client/purchases", body: [:], token: nil, anonymousID: "a")
            XCTFail("expected error")
        } catch TinkerError.api(let code, let message, let status, _, _) {
            XCTAssertEqual(code, "INVALID_STORE_TRANSACTION")
            XCTAssertEqual(message, "The App Store does not accept this transaction")
            XCTAssertEqual(status, 400)
        }
    }

    func testErrorCarriesRequestIDAndRetryAfter() async throws {
        StubURLProtocol.handler = { _ in (429, fixture("error_invalid_transaction")) }
        StubURLProtocol.headers = ["Retry-After": "30"]
        do {
            let _: CustomerInfo = try await client().request("GET", "client/customer", token: nil, anonymousID: "a")
            XCTFail("expected error")
        } catch let error as TinkerError {
            guard case .api(_, _, _, let requestID, let retryAfter) = error else { return XCTFail("expected api error") }
            XCTAssertEqual(requestID, "req_123")
            XCTAssertEqual(retryAfter, 30)
            XCTAssertTrue(error.localizedDescription.contains("request ID req_123"))
        }
    }

    func testUnparseableErrorBody() async throws {
        StubURLProtocol.handler = { _ in (502, Data("<html>".utf8)) }
        do {
            let _: CustomerInfo = try await client().request("GET", "client/customer", token: nil, anonymousID: "a")
            XCTFail("expected error")
        } catch TinkerError.api(let code, let message, let status, _, _) {
            XCTAssertNil(code)
            XCTAssertEqual(message, "Unknown error")
            XCTAssertEqual(status, 502)
        }
    }

    func testTransportFailureIsNetworkError() async throws {
        StubURLProtocol.failure = URLError(.notConnectedToInternet)
        do {
            let _: CustomerInfo = try await client().request("GET", "client/customer", token: nil, anonymousID: "a")
            XCTFail("expected error")
        } catch TinkerError.network {
        }
    }

    func testErrorMessagesTellWhatToDo() {
        let invalid = TinkerError.api(code: "INVALID_STORE_TRANSACTION", message: "refused", status: 400).localizedDescription
        XCTAssertTrue(invalid.contains("sandbox Apple account"))
        let rate = TinkerError.api(code: nil, message: "slow down", status: 429).localizedDescription
        XCTAssertTrue(rate.contains("Wait a minute"))
        let missing = TinkerError.productUnavailable(productID: "com.acme.pro", package: "monthly").localizedDescription
        for part in ["com.acme.pro", "Ready to Submit", "bundle ID", "Paid Apps"] { XCTAssertTrue(missing.contains(part), part) }
    }
}
