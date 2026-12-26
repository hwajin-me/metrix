import Foundation

/// Presentation only. The sender, conversation and Focus identifiers stay intact.
nonisolated struct NotificationNames: Equatable, Sendable {
    let usesContact: Bool
    let contactID: String?
    let sender: String
    let group: String?

    var title: String {
        guard let group, group != sender else { return sender }
        return "\(sender) in \(group)"
    }

    init(roomName: String, author: String?, isDirect: Bool, contactName: String? = nil, contactID: String? = nil) {
        let room = Label(roomName)
        let person = Label(author)
        // Explicit local labels are not bridge addresses, even if they look like one.
        let contact = Self.singleLine(contactName)
        usesContact = contact != nil
        self.contactID = usesContact && contactID?.isEmpty == false ? contactID : nil
        if isDirect {
            // Keep named conversations, but prefer a real profile to a bridge address.
            sender = contact ?? room.name ?? person.name ?? room.address ?? person.address ?? "Unknown sender"
            group = nil
        } else {
            sender = contact ?? person.name ?? person.address ?? "Unknown sender"
            // De-duplicate the visible title only. Group identity also drives
            // communication intents, artwork, and the join/answer distinction.
            group = room.name ?? room.address ?? String(localized: "Group chat")
        }
    }

    private static func singleLine(_ input: String?) -> String? {
        guard let input else { return nil }
        let value = input.split(whereSeparator: \.isNewline)
            .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private struct Label {
        let name: String?
        let address: String?

        init(_ input: String?) {
            let value = NotificationNames.singleLine(input) ?? ""
            if let bridge = BridgeAddress(value) {
                name = nil
                address = bridge.display
            } else if value.hasPrefix("@") && value.contains(":") && !value.contains(where: \.isWhitespace) {
                name = nil
                address = value
            } else {
                name = value.isEmpty ? nil : value
                address = nil
            }
        }
    }
}

/// Only unwrap known phone bridges and complete address tokens. Never infer a
/// sender from the message body or treat a service email as a contact's phone.
nonisolated struct BridgeAddress {
    let address: String
    let display: String

    init?(_ value: String) {
        guard value.contains("_") else { return nil }
        var token = value[...]
        // Some bridges append a heart or another emoji to their display names.
        while let last = token.last, last.isWhitespace || last.unicodeScalars.contains(where: {
            $0.properties.isEmojiPresentation || $0.value == 0xFE0F
        }) {
            token.removeLast()
        }
        if token.first == "@", let colon = token.firstIndex(of: ":") {
            guard !token.contains(where: \.isWhitespace), token.index(after: colon) < token.endIndex else { return nil }
            token = token[token.index(after: token.startIndex)..<colon]
        }
        guard let split = token.firstIndex(of: "_"),
              ["imessage", "sms", "mms", "lms", "rcs", "gmessages", "signal", "whatsapp"]
                .contains(token[..<split].lowercased()) else { return nil }
        let decoded = token[token.index(after: split)...].replacingOccurrences(of: "=40", with: "@")
        if decoded.wholeMatch(of: /\+?[0-9]{7,15}/) != nil {
            address = decoded
            display = decoded
        } else if let email = decoded.wholeMatch(of: /([A-Za-z0-9_.+%-]+)@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)/) {
            address = decoded
            // RCS business senders use a service address for a callback number.
            if ["botplatform.maapservice.com", "botplatform.-maapservice.com"].contains(email.2.lowercased()),
               email.1.wholeMatch(of: /[0-9]{7,15}/) != nil {
                display = String(email.1)
            } else {
                display = decoded
            }
        } else {
            return nil
        }
    }
}
