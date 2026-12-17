import RelayInterface
import Testing

/// Pins that no SDK error reaches the user as source code.
struct ErrorTextTests {
    private func api(_ code: String, _ message: String) -> String {
        "MatrixRustSDK.ClientError.MatrixApi(kind: MatrixRustSDK.ErrorKind.forbidden, code: \"\(code)\", msg: \"\(code): \(message)\", "
            + "details: Optional(\"Error { status_code: 403, body: Standard(StandardErrorBody { kind: Forbidden, message: \\\"\(code): \(message)\\\" }) }\"))"
    }

    @Test func passwordLoginNotAllowed() {
        #expect(ErrorText.readable(api("M_FORBIDDEN", "Account does not permit password login."))
            == "This account can't sign in with a password. Use Sign in with Browser instead.")
    }

    @Test func forbiddenKeepsWhatTheServerSaid() {
        #expect(ErrorText.readable(api("M_FORBIDDEN", "Wrong username or password.")) == "Wrong username or password.")
        #expect(ErrorText.readable(api("M_FORBIDDEN", "")) == "You don't have permission to do this.")
    }

    @Test func knownCodes() {
        #expect(ErrorText.readable(api("M_LIMIT_EXCEEDED", "Too many requests")).hasPrefix("The server is limiting"))
        #expect(ErrorText.readable("[401 / M_UNKNOWN_TOKEN] Invalid token").hasPrefix("Your session"))
    }

    @Test func unreachable() {
        #expect(ErrorText.readable(
            "MatrixRustSDK.ClientError.Generic(msg: \"error sending request for url (https://example.org/)\", details: nil)"
        ).hasPrefix("The server could not be reached"))
    }

    @Test func errorsWithoutAMessage() {
        #expect(ErrorText.readable("MatrixRustSDK.HumanQrLoginError.ConnectionInsecure") == "Connection insecure.")
        #expect(ErrorText.readable("MatrixRustSDK.ClientError.Generic(msg: \"\", details: nil)").hasPrefix("Something went wrong"))
        #expect(ErrorText.readable("MatrixRustSDK.RecoveryError.SecretStorage(errorMessage: \"The key is \\\"wrong\\\"\")")
            == "The key is \"wrong\"")
    }

    @Test func anAnswerIsNeverAnUnreachableServer() {
        #expect(ErrorText.readable("[404 / M_NOT_FOUND] Room #connectionFailed:example.org not found")
            == "Room #connectionFailed:example.org not found")
    }

    @Test func otherTextIsLeftAlone() {
        for text in ["The Internet connection appears to be offline.", "", "Room M_1 is full."] {
            #expect(ErrorText.readable(text) == text)
        }
    }

    @Test func alertsAreReadable() {
        let dump = api("M_FORBIDDEN", "Not allowed.")
        #expect(RelayError.loginFailed(dump).recoverySuggestion == "Not allowed.")
        #expect(RelayError.mediaSaveFailed(filename: "a.png", reason: dump).recoverySuggestion == "Could not save a.png: Not allowed.")
    }
}
