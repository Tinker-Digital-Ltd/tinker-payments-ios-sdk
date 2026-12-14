import Foundation

protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

extension URLSession: HTTPTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        return (data, response as! HTTPURLResponse)
    }
}

enum SDKInfo {
    static let version = "0.2.0"
}

final class ServerClock: @unchecked Sendable {
    private let lock = NSLock()
    private var newest = Date.distantPast
    var latest: Date { lock.withLock { newest } }
    func observe(_ date: Date) { lock.withLock { newest = max(newest, date) } }
}

struct APIClient: Sendable {
    let publicKey: String
    let baseURL: String
    let transport: HTTPTransport
    let serverClock = ServerClock()

    init(publicKey: String, baseURL: URL?, transport: HTTPTransport = URLSession.shared) {
        self.publicKey = publicKey
        self.baseURL = Self.resolveBaseURL(publicKey: publicKey, override: baseURL)
        self.transport = transport
    }

    static func resolveBaseURL(publicKey: String, override: URL?) -> String {
        var url = override?.absoluteString
            ?? (publicKey.hasPrefix("pk_test_") ? "https://sandbox-api.tinkerpayments.com" : "https://api.tinkerpayments.com")
        while url.hasSuffix("/") { url.removeLast() }
        if !url.hasSuffix("/v1") { url += "/v1" }
        return url + "/"
    }

    func request<T: Decodable & Sendable>(
        _ method: String, _ path: String, body: [String: Any]? = nil, headers: [String: String] = [:], token: String?, anonymousID: String?
    ) async throws -> T {
        guard let url = URL(string: baseURL + path) else {
            throw TinkerError.api(code: nil, message: "Invalid base URL \(baseURL)", status: 0)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(publicKey, forHTTPHeaderField: "X-Public-Key")
        request.setValue("ios/\(SDKInfo.version)", forHTTPHeaderField: "X-Tinker-SDK")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let anonymousID { request.setValue(anonymousID, forHTTPHeaderField: "X-Anonymous-Id") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let data: Data, response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TinkerError.network(underlying: error)
        }
        return try Self.decode(
            data, status: response.statusCode, observe: serverClock.observe,
            retryAfter: Self.retryAfterSeconds(response.value(forHTTPHeaderField: "Retry-After")))
    }

    private static let httpDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    static func retryAfterSeconds(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let text = value?.trimmingCharacters(in: .whitespaces) else { return nil }
        let seconds: TimeInterval
        if text.range(of: #"^\d+(\.\d+)?$"#, options: .regularExpression) != nil {
            seconds = Double(text) ?? .infinity
        } else if let date = httpDate.date(from: text) {
            seconds = date.timeIntervalSince(now)
        } else {
            return nil
        }
        return seconds.isFinite && seconds >= 0 ? seconds.rounded(.up) : nil
    }

    private struct Envelope<T: Decodable>: Decodable {
        struct Failure: Decodable {
            let code: String?
            let message: String?
        }
        let success: Bool?
        let data: T?
        let error: Failure?
        let meta: Meta?
    }

    private struct Meta: Decodable {
        let requestID: String?
        let timestamp: Date?
        enum CodingKeys: String, CodingKey { case requestID = "request_id", timestamp }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            requestID = try? c.decodeIfPresent(String.self, forKey: .requestID)
            timestamp = try? c.decodeIfPresent(Date.self, forKey: .timestamp)
        }
    }

    static func decode<T: Decodable>(_ data: Data, status: Int, observe: ((Date) -> Void)? = nil, retryAfter: TimeInterval? = nil) throws -> T {
        if status == 202 {
            throw TinkerError.api(code: "REQUEST_IN_PROGRESS", message: "Tinker is still processing this request", status: 202, retryAfter: retryAfter)
        }
        let envelope: Envelope<T>?
        if status < 400 {
            do {
                envelope = try TinkerJSON.decoder.decode(Envelope<T>.self, from: data)
            } catch {
                throw TinkerError.api(code: "INVALID_RESPONSE", message: "Could not read the Tinker response: \(error)", status: status)
            }
        } else {
            envelope = try? TinkerJSON.decoder.decode(Envelope<T>.self, from: data)
        }
        if let timestamp = envelope?.meta?.timestamp { observe?(timestamp) }
        if status >= 400 || envelope?.success == false {
            throw TinkerError.api(
                code: envelope?.error?.code, message: envelope?.error?.message ?? "Unknown error", status: status,
                requestID: envelope?.meta?.requestID, retryAfter: retryAfter)
        }
        guard let value = envelope?.data else {
            throw TinkerError.api(code: "INVALID_RESPONSE", message: "The Tinker response has no data", status: status)
        }
        return value
    }
}

/// JSON coding the SDK models use. Encode models with `TinkerJSON.encoder` to get the backend's snake_case shape.
public enum TinkerJSON {
    private static let plain = ISO8601DateFormatter()
    private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    public static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = fractional.date(from: text) ?? plain.date(from: text) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid date \(text)"))
            }
            return date
        }
        return decoder
    }

    public static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(fractional.string(from: date))
        }
        return encoder
    }
}
