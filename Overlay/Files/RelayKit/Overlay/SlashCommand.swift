// SlashCommand.swift (this fork's overlay)
//
// The IRC-style commands most Matrix clients accept in the composer. Used by
// TimelineViewModel.send through Overlay/Patches/0002-slash-commands.patch.
//
// Sent as messages:
//   /me waves          an emote (m.emote): "* Alex waves"
//   /notice text       a notice (m.notice), which clients do not alert for
//   /plain text        text as typed, with no Markdown
//   /shrug [text]      text, then ¯\_(ツ)_/¯
//   /tableflip, /unflip, /lenny [text]
//   //text             "/text" as written
//
// Done to the room, and never sent to it:
//   /topic text        /roomname text      /myroomnick [name]
//   /invite @user:server
//   /kick, /ban, /unban @user:server [reason]
//
// Anything else that starts with a slash is sent as typed, as before.

import Foundation
import MatrixRustSDK

nonisolated enum SlashCommand {
    /// What became of a command that acts on the room.
    enum Outcome {
        case notACommand
        case done
        case failed(String)
    }

    /// The message content for text typed in the composer.
    static func content(for text: String) -> RoomMessageEventContentWithoutRelation {
        guard text.hasPrefix("/") else { return messageEventContentFromMarkdown(md: text) }
        if text.hasPrefix("//") { return messageEventContentFromMarkdown(md: String(text.dropFirst())) }

        let (command, argument) = split(text)
        switch command {
        case "me" where !argument.isEmpty:
            return messageEventContentFromMarkdownAsEmote(md: argument)
        case "notice" where !argument.isEmpty:
            return plain(.notice(content: NoticeMessageContent(body: argument, formatted: nil)), or: argument)
        case "plain" where !argument.isEmpty:
            return plain(.text(content: TextMessageContent(body: argument, formatted: nil)), or: argument)
        case "shrug":
            return messageEventContentFromMarkdown(md: append(argument, #"¯\\\_(ツ)\_/¯"#))
        case "tableflip":
            return messageEventContentFromMarkdown(md: append(argument, "(╯°□°)╯︵ ┻━┻"))
        case "unflip":
            return messageEventContentFromMarkdown(md: append(argument, "┬─┬ノ( º \\_ ºノ)"))
        case "lenny":
            return messageEventContentFromMarkdown(md: append(argument, "( ͡° ͜ʖ ͡°)"))
        default:
            return messageEventContentFromMarkdown(md: text)
        }
    }

    /// Runs a command that acts on the room. One that cannot run fails with
    /// what to type, and is not sent: "/ban @alex" must not reach the room.
    ///
    /// - Parameter mentions: The users the composer's pills stand for. A pill
    ///   arrives in `text` as a link, whose label is a name its owner chose,
    ///   so the user is taken from here and never read out of the label.
    static func run(_ text: String, in room: Room, mentions: [String]) async -> Outcome {
        guard text.hasPrefix("/"), !text.hasPrefix("//") else { return .notACommand }
        let (command, argument) = split(text)
        do {
            switch command {
            case "topic":
                guard !argument.isEmpty else { return .failed("Type the topic: /topic text") }
                try await room.setTopic(topic: argument)
            case "roomname":
                guard !argument.isEmpty else { return .failed("Type the name: /roomname text") }
                try await room.setName(name: argument)
            case "myroomnick":
                try await room.setOwnMemberDisplayName(displayName: argument.isEmpty ? nil : argument)
            case "invite", "kick", "ban", "unban":
                guard let (userId, reason) = target(argument, mentions: mentions) else {
                    return .failed("Name one person: /\(command) @user:server")
                }
                switch command {
                case "invite": try await room.inviteUserById(userId: userId)
                case "kick": try await room.kickUser(userId: userId, reason: reason)
                case "ban": try await room.banUser(userId: userId, reason: reason)
                default: try await room.unbanUser(userId: userId, reason: reason)
                }
            default:
                return .notACommand
            }
            return .done
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// The command word, lowercased, and what follows it, trimmed.
    static func split(_ text: String) -> (command: String, argument: String) {
        let body = text.dropFirst()
        let end = body.firstIndex(where: \.isWhitespace) ?? body.endIndex
        return (body[..<end].lowercased(), body[end...].trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Whether text is a command that acts on the room, which must never be
    /// sent to it as a message.
    static func actsOnRoom(_ text: String) -> Bool {
        guard text.hasPrefix("/"), !text.hasPrefix("//") else { return false }
        return ["topic", "roomname", "myroomnick", "invite", "kick", "ban", "unban"].contains(split(text).command)
    }

    /// The one user an argument starts with, and the reason after it.
    ///
    /// Only the first word or pill counts: someone named in the reason is
    /// never the target.
    static func target(_ argument: String, mentions: [String]) -> (userId: String, reason: String?)? {
        let userId: String
        let rest: Substring
        if argument.hasPrefix("[") {
            // The composer escapes brackets in a pill's label, so the first
            // bare one ends it.
            guard let label = argument.prefixMatch(of: /\[(?:\\.|[^\\\[\]])*\]/) else { return nil }
            let link = argument[label.range.upperBound...]
            guard let mention = mentions.first(where: { link.hasPrefix("(https://matrix.to/#/\($0))") }) else {
                return nil
            }
            userId = mention
            rest = link.dropFirst("(https://matrix.to/#/\(mention))".count)
        } else {
            let end = argument.firstIndex(where: \.isWhitespace) ?? argument.endIndex
            userId = String(argument[..<end])
            rest = argument[end...]
            guard userId.wholeMatch(of: /@[^\s:]+:[A-Za-z0-9.\-]+(:[0-9]+)?/) != nil else { return nil }
        }
        let reason = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        return (userId, reason.isEmpty ? nil : reason)
    }

    private static func plain(_ type: MessageType, or text: String) -> RoomMessageEventContentWithoutRelation {
        (try? messageEventContentNew(msgtype: type)) ?? messageEventContentFromMarkdown(md: text)
    }

    private static func append(_ text: String, _ face: String) -> String {
        text.isEmpty ? face : "\(text) \(face)"
    }
}
