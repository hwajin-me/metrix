import Foundation

public nonisolated enum ComposeSendKey: String, CaseIterable, Sendable {
    case `return` = "Return"
    case commandReturn = "Command-Return"
    public static let key = "compose.sendKey"
    public var help: String {
        self == .return ? "Return to send, Shift-Return for a new line" : "Command-Return to send, Return for a new line"
    }
}

public nonisolated enum ComposeSettings {
    public static let returnKeySends = "compose.returnKeySends"
}

public nonisolated enum ComposeKeyDecision: Equatable, Sendable {
    case send, newline, passThrough

    /// Mention confirmation belongs to the caller; pass through to it before sending.
    public static func decide(key: String, shift: Bool = false, option: Bool = false,
                              command: Bool = false, control: Bool = false, setting: ComposeSendKey,
                              hasMarkedText: Bool, mentionOpen: Bool) -> Self {
        guard key == "\r", !hasMarkedText, !control else { return .passThrough }
        let sends = setting == .return ? !(shift || option || command) : command && !shift && !option
        guard sends else { return .newline }
        return mentionOpen ? .passThrough : .send
    }
}
