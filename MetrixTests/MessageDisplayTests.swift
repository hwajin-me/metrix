import AppKit
import Testing
@testable import Metrix

@MainActor
struct MessageDisplayTests {
    @Test func bareURLIsLinked() {
        let text = NSAttributedString(matrixMarkdown: "See https://example.org/page")
        let range = (text.string as NSString).range(of: "https://example.org/page")
        #expect((text.attribute(.link, at: range.location, effectiveRange: nil) as? URL)?.absoluteString == "https://example.org/page")
    }

    @Test func longURLKeepsDestination() {
        let url = "https://example.org/" + String(repeating: "segment/", count: 20) + "end"
        let text = NSAttributedString(matrixMarkdown: url)
        #expect(text.string.contains("…"))
        #expect(text.string.hasSuffix("end"))
        #expect(text.string.count < url.count)
        #expect((text.attribute(.link, at: 0, effectiveRange: nil) as? URL)?.absoluteString == url)
    }

    @Test func roomHighlightHasAccessibleName() {
        let source = NSAttributedString(matrixMarkdown: "Hello @room")
        let text = MessageTextView.applyColorOverrides(source, foreground: .labelColor, linkColor: .linkColor)
        let pill = text.attribute(.attachment, at: text.length - 1, effectiveRange: nil) as? PillTextAttachment
        #expect(pill != nil)
        if let pill { #expect(pill.style == .highlightedMention) }
        #expect(MessageTextView.accessibilityText(text).contains("Mention, room"))
    }

    @Test func roomIdentifierIsNotBroadcast() {
        let source = NSAttributedString(matrixMarkdown: "@room:example.org")
        let text = MessageTextView.applyColorOverrides(source, foreground: .labelColor, linkColor: .linkColor)
        #expect(!MessageTextView.accessibilityText(text).contains("Mention, room:example.org"))
    }
    @Test func matrixLinksHaveRoomLabels() {
        for target in ["https://matrix.to/#/#lobby:example.org", "matrix:r/lobby:example.org"] {
            let source = NSAttributedString(matrixHTML: "<a href=\"\(target)\">Room</a>")!
            let text = MessageTextView.applyColorOverrides(source, foreground: .labelColor, linkColor: .linkColor)
            let pill = text.attribute(.attachment, at: 0, effectiveRange: nil) as? PillTextAttachment
            #expect(pill?.displayName == "#lobby:example.org")
            #expect(pill?.showAtPrefix == false)
        }
    }

    @Test func overlappingHighlightsAreDeterministic() {
        let source = NSAttributedString(matrixMarkdown: "matrix.org @room https://example.org/matrix.org [Alice](https://matrix.to/#/@alice:example.org)")
        func resolve(_ keywords: [String]) -> NSAttributedString {
            MessageTextView.applyColorOverrides(source, foreground: .labelColor, linkColor: .linkColor,
                                                highlightKeywords: keywords)
        }
        let first = resolve(["matrix", "matrix.org", "@room", "room", "", "Alice"])
        let second = resolve(["Alice", "room", "@room", "matrix.org", "matrix", ""])
        #expect(first.string == second.string)
        #expect(first.string.contains("https://example.org/matrix.org"))
        #expect(MessageTextView.accessibilityText(first).contains("Mention, alice"))
        #expect(MessageTextView.accessibilityText(first).contains("Mention, room"))
    }

}
