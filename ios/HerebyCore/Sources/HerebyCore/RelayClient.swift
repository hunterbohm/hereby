import Foundation

public struct DeviceClaim: Codable, Equatable, Sendable {
    public let deviceId: String
    public let token: String
    public let scope: String

    public init(deviceId: String, token: String, scope: String) {
        self.deviceId = deviceId; self.token = token; self.scope = scope
    }

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case token, scope
    }
}

public enum APNsEnvironment: String, Codable, Sendable {
    case sandbox, production
}

public enum RelayFailure: Error, Equatable, Sendable {
    /// The server answered with a refusal. `code` is its `error` field, such as `not_found` or `no_plan`.
    case refused(status: Int, code: String)
    /// No answer: offline, a timeout, a dropped connection.
    case unreachable(String)
    case badResponse

    /// A refusal that waiting cannot fix, so a retry would repeat it.
    public var isPermanent: Bool {
        guard case .refused(let status, _) = self else { return false }
        return (400..<500).contains(status) && ![401, 403, 408, 429].contains(status)
    }
}

/// The calls an iPhone makes. The app URL claims a pairing code; everything after goes to Hereby Relay.
public protocol RelayClient: Sendable {
    func claim(appURL: URL, code: String, label: String) async throws -> DeviceClaim
    func inbox(relayURL: URL, deviceToken: String) async throws -> [InboxItem]
    func answer(relayURL: URL, reviewId: String, access: String, box: SealedBox) async throws
    func uploadSession(relayURL: URL, deviceToken: String, id: String, box: SealedBox) async throws
    func registerPush(relayURL: URL, deviceToken: String, apnsToken: String, environment: APNsEnvironment) async throws
    func unregisterPush(relayURL: URL, deviceToken: String) async throws
    /// Drops with a seq after `after`, oldest first, one page at a time.
    func drops(relayURL: URL, deviceToken: String, after: Int64) async throws -> DropsPage
    func postAsk(relayURL: URL, deviceToken: String, id: String, box: SealedBox) async throws
    /// The answer's newest revision after `after`, waiting up to `wait` seconds. Nil when nothing newer came in time.
    func askAnswer(relayURL: URL, deviceToken: String, id: String, after: Int, wait: Int) async throws -> AskAnswerUpdate?
}

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

extension URLSession: HTTPTransport {
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        guard let http = response as? HTTPURLResponse else { throw RelayFailure.badResponse }
        return (data, http)
    }
}

public struct HTTPRelayClient: RelayClient {
    private struct Refusal: Decodable { let error: String? }

    private let transport: any HTTPTransport

    public init(transport: any HTTPTransport = URLSession(configuration: .ephemeral)) {
        self.transport = transport
    }

    public func claim(appURL: URL, code: String, label: String) async throws -> DeviceClaim {
        struct Body: Encodable { let code: String; let label: String }
        return try decode(await call("POST", appURL, "/v1/devices/claim", body: Body(code: code, label: label)))
    }

    public func inbox(relayURL: URL, deviceToken: String) async throws -> [InboxItem] {
        struct Inbox: Decodable { let reviews: [InboxItem] }
        let inbox: Inbox = try decode(await call("GET", relayURL, "/v1/inbox", bearer: deviceToken))
        return inbox.reviews
    }

    public func answer(relayURL: URL, reviewId: String, access: String, box: SealedBox) async throws {
        _ = try await call("POST", relayURL, "/v1/reviews/\(reviewId)/answer", bearer: access, body: box)
    }

    public func uploadSession(relayURL: URL, deviceToken: String, id: String, box: SealedBox) async throws {
        struct Body: Encodable {
            let id: String
            let sessionBox: SealedBox
            enum CodingKeys: String, CodingKey { case id; case sessionBox = "session_box" }
        }
        _ = try await call("POST", relayURL, "/v1/sessions", bearer: deviceToken, body: Body(id: id, sessionBox: box))
    }

    public func registerPush(relayURL: URL, deviceToken: String, apnsToken: String,
                             environment: APNsEnvironment) async throws {
        struct Body: Encodable { let token: String; let environment: APNsEnvironment }
        _ = try await call("PUT", relayURL, "/v1/apns-token", bearer: deviceToken,
                           body: Body(token: apnsToken, environment: environment))
    }

    public func unregisterPush(relayURL: URL, deviceToken: String) async throws {
        _ = try await call("DELETE", relayURL, "/v1/apns-token", bearer: deviceToken)
    }

    public func drops(relayURL: URL, deviceToken: String, after: Int64) async throws -> DropsPage {
        try decode(await call("GET", relayURL, "/v1/drops?after=\(max(0, after))", bearer: deviceToken))
    }

    public func postAsk(relayURL: URL, deviceToken: String, id: String, box: SealedBox) async throws {
        struct Body: Encodable {
            let id: String
            let askBox: SealedBox
            enum CodingKeys: String, CodingKey { case id; case askBox = "ask_box" }
        }
        _ = try await exchange("POST", relayURL, "/v1/asks", bearer: deviceToken,
                               body: Body(id: id, askBox: box), timeout: 10)
    }

    public func askAnswer(relayURL: URL, deviceToken: String, id: String, after: Int,
                          wait: Int) async throws -> AskAnswerUpdate? {
        let (data, status) = try await exchange("GET", relayURL, "/v1/asks/\(id)?after=\(max(0, after))&wait=\(max(0, wait))",
                                                bearer: deviceToken, body: nil as SealedBox?,
                                                timeout: TimeInterval(max(0, wait)) + 5)
        if status == 204 || data.isEmpty { return nil }
        return try decode(data)
    }

    private func call(_ method: String, _ base: URL, _ path: String, bearer: String? = nil) async throws -> Data {
        try await call(method, base, path, bearer: bearer, body: nil as SealedBox?)
    }

    private func call<Body: Encodable>(_ method: String, _ base: URL, _ path: String, bearer: String? = nil,
                                       body: Body?) async throws -> Data {
        try await exchange(method, base, path, bearer: bearer, body: body, timeout: 30).data
    }

    private func exchange<Body: Encodable>(_ method: String, _ base: URL, _ path: String, bearer: String?, body: Body?,
                                           timeout: TimeInterval) async throws -> (data: Data, status: Int) {
        guard let url = URL(string: base.absoluteString + path) else { throw RelayFailure.badResponse }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        if let body {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            request.httpBody = try encoder.encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch let failure as RelayFailure {
            throw failure
        } catch {
            throw RelayFailure.unreachable(error.localizedDescription)
        }
        guard (200..<300).contains(response.statusCode) else {
            let code = (try? JSONDecoder().decode(Refusal.self, from: data))?.error ?? "error"
            throw RelayFailure.refused(status: response.statusCode, code: code)
        }
        return (data, response.statusCode)
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw RelayFailure.badResponse
        }
    }
}
