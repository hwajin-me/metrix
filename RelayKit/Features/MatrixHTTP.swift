// MatrixHTTP.swift
//
// The few parts of the Matrix client-server API the SDK has no call for:
// password, presence, room upgrade, room state and registration. Everything
// else goes through the SDK.

import Foundation
import Network
import Synchronization
import MatrixRustSDK
import RelayInterface

/// An error a homeserver answered with.
public nonisolated struct MatrixHTTPError: LocalizedError, Sendable {
    public let status: Int
    public let code: String
    public let message: String

    public var errorDescription: String? {
        switch code {
        case "M_FORBIDDEN": message.isEmpty ? "The server does not allow this." : message
        case "M_LIMIT_EXCEEDED": "Too many requests. Wait a moment, then try again."
        default: message.isEmpty ? "The server answered with an error (\(status))." : message
        }
    }
}

/// What a request that needs interactive authentication still wants.
public nonisolated struct AuthChallenge: Sendable {
    public struct Policy: Sendable, Identifiable {
        public let id: String
        public let name: String
        public let url: URL
    }

    public let session: String?
    public let flows: [[String]]
    public let completed: [String]
    public let policies: [Policy]
    /// Why the last attempt was refused, such as a wrong password.
    public let message: String?
}

nonisolated struct MatrixHTTP: Sendable {
    enum Failure: Error { case invalidResponse }
    private let injectedSession: URLSession?
    private let configuration: URLSessionConfiguration?
    let homeserver: URL
    let token: String?
    var root = "/_matrix/client/"

    enum Reply {
        case ok([String: Any])
        case challenge(AuthChallenge)
    }

    /// - Throws: When the address is not one Metrix signs in to either: a token
    ///   or a password never leaves over plain HTTP.
    @MainActor init(homeserver: String, token: String?, session: URLSession? = nil, configuration: URLSessionConfiguration? = nil) throws {
        try AuthenticationService.requireSecureHomeserver(homeserver)
        guard let url = URL(string: homeserver) else { throw RoomToolError.unavailable }
        self.homeserver = url
        self.token = token
        self.injectedSession = session
        self.configuration = configuration?.copy() as? URLSessionConfiguration
    }

    /// Characters that may stand in one path segment. An ID's `/`, `?` and
    /// `#` must not change which endpoint is called.
    private static let segment = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    func url(_ path: [String], query: [URLQueryItem] = []) throws -> URL {
        let encoded = path.map { $0.addingPercentEncoding(withAllowedCharacters: Self.segment) ?? "" }
        guard var parts = URLComponents(url: homeserver, resolvingAgainstBaseURL: false) else {
            throw RoomToolError.unavailable
        }
        var base = parts.percentEncodedPath
        while base.hasSuffix("/") { base.removeLast() }
        parts.percentEncodedPath = base + root + encoded.joined(separator: "/")
        parts.queryItems = query.isEmpty ? nil : query
        guard let url = parts.url else { throw RoomToolError.unavailable }
        return url
    }

    func send(
        _ method: String, _ path: [String], query: [URLQueryItem] = [], body: [String: Any]? = nil
    ) async throws -> Reply {
        let data: Data
        let status: Int
        (data, status) = try await raw(method, path, query: query, body: body)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if (200..<300).contains(status) {
            if data.isEmpty { return .ok([:]) }
            guard let object = try? JSONSerialization.jsonObject(with: data),
                  let dictionary = object as? [String: Any] else { throw Failure.invalidResponse }
            return .ok(dictionary)
        }
        if status == 401, let challenge = Self.challenge(from: json) { return .challenge(challenge) }
        throw Self.error(status, json)
    }

    /// For endpoints that never ask for interactive authentication.
    @discardableResult
    func call(_ method: String, _ path: [String], body: [String: Any]? = nil) async throws -> [String: Any] {
        guard case .ok(let json) = try await send(method, path, body: body) else {
            throw MatrixHTTPError(status: 401, code: "M_UNAUTHORIZED", message: "")
        }
        return json
    }

    func list(_ path: [String]) async throws -> [[String: Any]] {
        let (data, status) = try await raw("GET", path, query: [], body: nil)
        let json = try? JSONSerialization.jsonObject(with: data)
        if (200..<300).contains(status), !(json is [[String: Any]]) { throw Failure.invalidResponse }
        guard (200..<300).contains(status), let list = json as? [[String: Any]] else {
            throw Self.error(status, json as? [String: Any] ?? [:])
        }
        return list
    }

    private func raw(
        _ method: String, _ path: [String], query: [URLQueryItem], body: [String: Any]?
    ) async throws -> (Data, Int) {
        var request = URLRequest(url: try url(path, query: query))
        request.httpMethod = method
        request.setValue("Metrix", forHTTPHeaderField: "User-Agent")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        // Ephemeral: no cookies, no cache, nothing on disk.
        let (data, response) = try await MatrixResponse.load(request, using: injectedSession?.configuration ?? configuration ?? .matrix)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static func error(_ status: Int, _ json: [String: Any]) -> MatrixHTTPError {
        MatrixHTTPError(status: status, code: json["errcode"] as? String ?? "", message: json["error"] as? String ?? "")
    }

    static func challenge(from json: [String: Any]) -> AuthChallenge? {
        guard let flows = json["flows"] as? [[String: Any]] else { return nil }
        let params = json["params"] as? [String: Any] ?? [:]
        let terms = (params["m.login.terms"] as? [String: Any])?["policies"] as? [String: Any] ?? [:]
        let policies = terms.compactMap { id, value -> AuthChallenge.Policy? in
            guard let policy = value as? [String: Any] else { return nil }
            let languages = policy.compactMapValues { $0 as? [String: Any] }
            let code = Locale.current.language.languageCode?.identifier ?? "en"
            guard let text = languages[code] ?? languages["en"] ?? languages.first?.value,
                  let url = (text["url"] as? String).flatMap(URL.init), ["https", "http"].contains(url.scheme)
            else { return nil }
            return AuthChallenge.Policy(id: id, name: text["name"] as? String ?? id, url: url)
        }
        return AuthChallenge(
            session: json["session"] as? String,
            flows: flows.compactMap { $0["stages"] as? [String] },
            completed: json["completed"] as? [String] ?? [],
            policies: policies.sorted { $0.id < $1.id },
            message: json["error"] as? String
        )
    }
}

extension MatrixHTTP {
    /// A public document, such as a server's well-known file. It may redirect,
    /// as nothing of the user's is in the request.
    static func document(at url: URL) async throws -> [String: Any] {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.boundedData(for: URLRequest(url: url), maximumBytes: 1_000_000)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 1_000_000,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw RoomToolError.unavailable }
        return json
    }
}

/// A single request per delegate. URLSession serializes all delegate callbacks.
/// Cap decoded bytes as chunks arrive, without an async suspension per byte.
nonisolated private final class MatrixResponse: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private var maximum = 4 * 1024 * 1024
    private var prefixOnly = false
    private var buffer = Data()
    private var tooLarge = false
    private let result = AsyncThrowingStream<(Data, URLResponse), Error>.makeStream()

    static func load(_ request: URLRequest, using configuration: URLSessionConfiguration, prefixLimit: Int? = nil) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let receiver = MatrixResponse()
        if let prefixLimit {
            receiver.prefixOnly = true
            receiver.maximum = prefixLimit
        }
        let session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        if prefixLimit != nil { task.priority = URLSessionTask.lowPriority }
        task.resume()
        var replies = receiver.result.stream.makeAsyncIterator()
        guard let reply = try await replies.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return reply
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if prefixOnly {
            guard let http = response as? HTTPURLResponse, http.statusCode == 206,
                  let range = http.value(forHTTPHeaderField: "Content-Range"),
                  range.hasPrefix("bytes 0-\(maximum - 1)/"),
                  let total = Int(range.split(separator: "/").last ?? ""), total > maximum else {
                completionHandler(.cancel)
                return
            }
        }
        tooLarge = response.expectedContentLength > Int64(maximum)
        completionHandler(tooLarge ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !tooLarge, data.count <= maximum - buffer.count else {
            tooLarge = true
            dataTask.cancel()
            return
        }
        buffer.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if tooLarge { result.continuation.finish(throwing: URLError(.dataLengthExceedsMaximum)) }
        else if let error { result.continuation.finish(throwing: error) }
        else if let response = task.response {
            result.continuation.yield((buffer, response))
            result.continuation.finish()
        } else { result.continuation.finish(throwing: URLError(.badServerResponse)) }
    }
}

extension URLSession {
    /// Limit decoded response bytes, including responses without a length header.
    nonisolated func boundedData(
        for request: URLRequest, maximumBytes: Int = 4 * 1024 * 1024
    ) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await bytes(for: request)
        defer { bytes.task.cancel() }
        guard response.expectedContentLength <= Int64(maximumBytes) else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else {
                throw URLError(.dataLengthExceedsMaximum)
            }
            data.append(byte)
        }
        return (data, response)
    }


    /// For requests that carry a token or a password: it follows no
    /// redirect, which would take those along to a server nobody checked.
    /// Goes through ``ApiLink`` when that is in use.
    nonisolated static var withoutRedirects: URLSession { routed.withLock { $0 } ?? direct }

    nonisolated static let direct = URLSession(
        configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil
    )

    private nonisolated static let routed = Mutex<URLSession?>(nil)

    /// Called once: the proxy keeps its address, and a session that is still
    /// in use elsewhere must not be invalidated.
    nonisolated static func route(through proxy: ProxyConfiguration) {
        URLSessionConfiguration.proxy.withLock { $0 = proxy }
        let session = URLSession(configuration: .matrix, delegate: NoRedirects(), delegateQueue: nil)
        routed.withLock { $0 = session }
    }
}

nonisolated extension URLSessionConfiguration {
    fileprivate static let proxy = Mutex<ProxyConfiguration?>(nil)

    /// Ephemeral, and by way of ``ApiLink`` when that is in use.
    static var matrix: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        if let proxy = proxy.withLock({ $0 }) { configuration.proxyConfigurations = [proxy] }
        return configuration
    }
}

/// A redirect could carry a token or a password to another server.
nonisolated private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    // Not the async form: the compiler crashes on it.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) { completionHandler(nil) }
}

extension MatrixService {
    /// Runs a request as the signed-in user. The SDK renews the token when it
    /// runs out; a request that meets an old one asks for that, then tries
    /// once more.
    func http<T>(_ action: (MatrixHTTP) async throws -> T) async throws -> T {
        guard let client = currentClient else { throw RoomToolError.unavailable }
        let session = try client.session()
        do {
            return try await action(MatrixHTTP(homeserver: session.homeserverUrl, token: session.accessToken))
        } catch let error as MatrixHTTPError where error.code == "M_UNKNOWN_TOKEN" {
            // Any request of the SDK's renews it.
            _ = try await client.client.displayName()
            let renewed = try client.session()
            guard renewed.accessToken != session.accessToken else { throw error }
            return try await action(MatrixHTTP(homeserver: renewed.homeserverUrl, token: renewed.accessToken))
        }
    }
}

extension MatrixService {
    public func videoPrefix(mxcURL: String, mediaSourceJSON: String?) async -> Data? {
        guard !Task.isCancelled, !MediaTransfer.localOnly,
              mxcURL.hasPrefix("mxc://"), !mxcURL.hasPrefix(TimelineViewModel.livePicturePrefix),
              let session = try? currentClient?.session(),
              let http = try? MatrixHTTP(homeserver: session.homeserverUrl, token: session.accessToken)
        else { return nil }
        if let json = mediaSourceJSON {
            guard let plain = try? MediaSource.fromUrl(url: mxcURL), plain.toJson() == json else { return nil }
        }
        let parts = mxcURL.dropFirst(6).components(separatedBy: "/")
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let url = try? http.url(["v1", "media", "download"] + parts) else { return nil }
        let limit = 512 * 1024
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("bytes=0-\(limit - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let config = URLSessionConfiguration.matrix
        config.urlCache = nil
        config.networkServiceType = .background
        guard let (bytes, _) = try? await MatrixResponse.load(request, using: config, prefixLimit: limit),
              !bytes.isEmpty else { return nil }
        return bytes
    }
}
