import Foundation

public extension Error {
    /// What to tell the user about this error.
    ///
    /// Use this wherever an error reaches the screen. The Matrix SDK's errors
    /// give their own source code as `localizedDescription`, such as
    /// `MatrixRustSDK.ClientError.MatrixApi(kind: …)`, which belongs in the
    /// activity log only.
    var readableDescription: String {
        ErrorText.readable(localizedDescription)
    }
}

/// Turns the descriptions of the Matrix SDK's errors into sentences.
public enum ErrorText {
    /// `text` as it is, unless it is an SDK error's dump: then what the
    /// error means, or else what the server said about it.
    public static func readable(_ text: String) -> String {
        guard isDump(text) else { return text }
        let said = serverMessage(in: text)
        let code = firstMatch(#"\bM_[A-Z_]+\b"#, in: text)

        // Says more than its code does, and what to do instead.
        if text.localizedCaseInsensitiveContains("does not permit password login") {
            return "This account can't sign in with a password. Use Sign in with Browser instead."
        }
        if let code, let meaning = meanings[code] { return meaning }
        // With a code, the server did answer, and may quote anything.
        if code == nil, !text.contains(".MatrixApi"), isUnreachable(text) {
            return "The server could not be reached. Check your connection and try again."
        }
        if let said { return said }
        if code == "M_FORBIDDEN" { return "You don't have permission to do this." }
        return caseName(in: text) ?? "Something went wrong. Try again in a moment."
    }

    /// Codes whose meaning is clearer than what servers write with them.
    /// `M_FORBIDDEN` is not one: it covers a wrong password and a missing
    /// permission alike, and only the server's message tells which.
    private static let meanings = [
        "M_LIMIT_EXCEEDED": "The server is limiting requests. Wait a moment and try again.",
        "M_UNKNOWN_TOKEN": "Your session is no longer valid. Sign in again.",
        "M_MISSING_TOKEN": "Your session is no longer valid. Sign in again.",
        "M_USER_DEACTIVATED": "This account has been deactivated.",
        "M_USER_LOCKED": "This account is locked. Contact the server's administrator.",
        "M_USER_SUSPENDED": "This account is suspended. Contact the server's administrator.",
        "M_TOO_LARGE": "This is larger than the server allows.",
        "M_USER_IN_USE": "This username is already taken.",
        "M_ROOM_IN_USE": "This room address is already taken.",
        "M_UNRECOGNIZED": "The server does not support this.",
    ]

    private static func isDump(_ text: String) -> Bool {
        text.contains("MatrixRustSDK.")
            || firstMatch(#"^(\[\d+ / )?M_[A-Z_]+\b"#, in: text) != nil
    }

    private static func isUnreachable(_ text: String) -> Bool {
        ["error sending request", "dns error", "connection refused", "connection reset",
         "timed out", "connectionFailed", "connectionTimeout", "network is unreachable"]
            .contains { text.localizedCaseInsensitiveContains($0) }
    }

    /// The first text the error carries, without the code before it.
    private static func serverMessage(in text: String) -> String? {
        let quoted = firstMatch(#"\b(?:msg|message|errorMessage|reason|error): "((?:[^"\\]|\\.)*)""#, in: text, group: 1)
        // Without quotes there is only the message itself, code first.
        guard var message = quoted ?? (text.contains("MatrixRustSDK.") ? nil : text) else { return nil }
        message = message
            .replacing(#"\n"#, with: " ").replacing(#"\""#, with: "\"").replacing(#"\\"#, with: "\\")
        if let prefix = message.range(of: #"^(\[\d+ / )?M_[A-Z_]+\]?:?\s*"#, options: .regularExpression) {
            message.removeSubrange(prefix)
        }
        message = message.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        // Another dump inside is no better than this one.
        guard !message.isEmpty, !message.contains("{ "), !message.contains("MatrixRustSDK.") else { return nil }
        return message.count > 300 ? message.prefix(300) + "…" : message
    }

    /// The name of an error that says nothing else, as words:
    /// `HumanQrLoginError.ConnectionInsecure` is "Connection insecure."
    private static func caseName(in text: String) -> String? {
        guard let name = firstMatch(#"^MatrixRustSDK\.\w+\.(\w+)"#, in: text, group: 1),
              !["Generic", "Unknown", "MatrixApi", "Client"].contains(name) else { return nil }
        let words = name.replacing(/([a-z])([A-Z])/) { "\($0.1) \($0.2)" }.lowercased()
        return words.prefix(1).uppercased() + words.dropFirst() + "."
    }

    private static func firstMatch(_ pattern: String, in text: String, group: Int = 0) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: group), in: text) else { return nil }
        return String(text[range])
    }
}
