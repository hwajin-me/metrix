import Foundation

public nonisolated struct APNsHealth: Decodable, Sendable {
    public struct Provider: Decodable, Sendable {
        public let environment: String
        public let topic: String
        public let kind: String
        public let uploaded: Bool
        public let http2: Bool
        public let status: Int?
        public let confirmed: Bool
    }
    public let state: String
    public let providers: [Provider]
}

public nonisolated enum APNsRoute {
    public static let topic = "us.myong.metrix"

    public static func accepts(app: String, environment: String, topic: String) -> Bool {
        guard !app.isEmpty, !topic.isEmpty, ["production", "sandbox"].contains(environment),
              [app, topic].allSatisfy({ !$0.contains(where: { $0.isWhitespace }) }) else { return false }
        let expected = Self.topic + (environment == "production" ? ".ios" : ".ios.dev")
        let names = [app.lowercased(), topic.lowercased()]
        func belongs(to root: String) -> Bool {
            names.contains { $0 == root || $0.hasPrefix(root + ".") }
        }
        if belongs(to: Self.topic) { return topic == Self.topic && app == expected }
        return !belongs(to: "us.myong.plic")
    }
}

extension MatrixService {
    /// Requests one visible APNs test for the signed-in account's registered pusher.
    public func sendAPNsTest(owner: String, app: String, pushkey: String) async throws -> Bool {
        let id = PushSnapshot.pusherID(app: app, token: pushkey)
        return try await http { http in
            guard self.userId() == owner else { throw RoomToolError.unavailable }
            var request = http
            request.root = "/_tuwunel/ext/admin/v1/users/"
            let response = try await request.call("POST", [owner, "pushers", id, "test"])
            guard let result = response["result"] as? String else { throw MatrixHTTP.Failure.invalidResponse }
            return result == "delivered"
        }
    }

    public func checkAPNs(owner: String) async throws -> APNsHealth {
        try await http { http in
            guard self.userId() == owner else { throw RoomToolError.unavailable }
            var request = http
            request.root = "/_tuwunel/ext/admin/v1/push/"
            let json = try await request.call("POST", ["health"])
            return try JSONDecoder().decode(APNsHealth.self, from: JSONSerialization.data(withJSONObject: json))
        }
    }

    public func installAPNs(owner: String, server: String, environment: String, kind: String,
                            topic: String, app: String, team: String, key: String, password: String, file: Data) async throws {
        try await http { http in
            guard self.userId() == owner, http.homeserver.scheme == "https", URL(string: server) == http.homeserver,
                  APNsRoute.accepts(app: app, environment: environment, topic: topic),
                  !file.isEmpty, file.count <= 65536 else { throw RoomToolError.unavailable }
            var request = http
            request.root = "/_tuwunel/ext/admin/v1/push/"
            let body = ["kind": kind, "topic": topic, "app": app, "team_id": kind == "p8" ? team : "",
                        "key_id": kind == "p8" ? key : "", "password": kind == "p12" ? password : "",
                        "file": file.base64EncodedString()]
            _ = try await request.call("PUT", ["credentials", environment], body: body)
        }
    }
}
