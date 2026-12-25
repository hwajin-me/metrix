import CryptoKit
import Foundation
import MatrixRustSDK

/// Whether a device is signed by its owner's cross-signing identity.
///
/// Room keys go only to such devices (`identityBasedStrategy`). The SDK's
/// widget channel, which carries chat keys, encrypts for any device it is
/// given, so the same rule has to be applied here. The chain starts from the
/// user's current master key as the SDK holds it. That may be a replacement not
/// yet accepted, which `IdentityPins` catches.
///
/// This checks the keys the server returns here. The SDK encrypts to the keys in
/// its own store, and a server that answers the two differently defeats this.
nonisolated enum DeviceTrust {
    static func isSigned(user: String, device: String, masterKey: String, response: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
              let signing = (root["self_signing_keys"] as? [String: Any])?[user] as? [String: Any],
              signing["user_id"] as? String == user,
              (signing["usage"] as? [String])?.contains("self_signing") == true,
              let signingKeys = signing["keys"] as? [String: String], signingKeys.count == 1,
              let (signingID, signingKey) = signingKeys.first, signingID == "ed25519:" + signingKey,
              verify(signing, user: user, key: masterKey),
              let keys = ((root["device_keys"] as? [String: Any])?[user] as? [String: Any])?[device] as? [String: Any],
              keys["user_id"] as? String == user, keys["device_id"] as? String == device
        else { return false }
        return verify(keys, user: user, key: signingKey)
    }

    /// Nil if nothing is wrong but a user's homeserver could not be asked.
    static func areSigned(_ devices: [String: Set<String>], masterKeys: [String: String], response: Data) -> Bool? {
        let root = try? JSONSerialization.jsonObject(with: response) as? [String: Any]
        let failures = root?["failures"] as? [String: Any] ?? [:]
        var unanswered = false
        for (user, names) in devices {
            if let server = user.firstIndex(of: ":").map({ String(user[user.index(after: $0)...]) }), failures[server] != nil {
                unanswered = true
                continue
            }
            guard let master = masterKeys[user] else { return false }
            for name in names where !isSigned(user: user, device: name, masterKey: master, response: response) { return false }
        }
        return unanswered ? nil : true
    }

    private static func verify(_ object: [String: Any], user: String, key: String) -> Bool {
        guard let signatures = (object["signatures"] as? [String: Any])?[user] as? [String: String],
              let signature = signatures["ed25519:" + key].flatMap(base64),
              let raw = base64(key), let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: raw)
        else { return false }
        var signed = object
        signed["signatures"] = nil
        signed["unsigned"] = nil
        guard let message = canonical(signed) else { return false }
        return publicKey.isValidSignature(signature, for: Data(message.utf8))
    }

    static func base64(_ text: String) -> Data? {
        Data(base64Encoded: text + String(repeating: "=", count: (4 - text.count % 4) % 4))
    }

    /// Matrix canonical JSON. `JSONSerialization` sorts keys by locale rules
    /// rather than by code point, so it cannot be used. Key objects hold no
    /// numbers; anything unexpected fails closed.
    static func canonical(_ value: Any) -> String? {
        if let text = value as? String { return quoted(text) }
        if let list = value as? [Any] {
            let parts = list.compactMap(canonical)
            return parts.count == list.count ? "[" + parts.joined(separator: ",") + "]" : nil
        }
        guard let object = value as? [String: Any] else { return nil }
        var parts: [String] = []
        for key in object.keys.sorted(by: { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }) {
            guard let item = object[key], let text = canonical(item) else { return nil }
            parts.append(quoted(key) + ":" + text)
        }
        return "{" + parts.joined(separator: ",") + "}"
    }

    private static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}

extension LiveKitCredentialService {
    /// Fails closed: without a pinned identity or an answer, no key is shared
    /// and messages go through Matrix alone.
    /// Whether all of them are. Nil when there was no answer.
    func areTrusted(_ devices: [String: Set<String>], encryption: Encryption) async -> Bool? {
        guard let base = URL(string: homeserver) else { return false }
        var masters: [String: String] = [:]
        for user in devices.keys {
            guard let found = try? await encryption.userIdentity(userId: user, fallbackToServer: true) else { return nil }
            guard !found.hasVerificationViolation(), let master = found.masterKey() else { return false }
            masters[user] = master
        }
        var request = URLRequest(url: base.appendingPathComponent("_matrix/client/v3/keys/query"))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("Bearer " + accessToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(["device_keys": devices.mapValues { Array($0) }])
        guard let (data, response) = try? await URLSession.withoutRedirects.boundedData(for: request, maximumBytes: 4 << 20),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return DeviceTrust.areSigned(devices, masterKeys: masters, response: data)
    }
}
