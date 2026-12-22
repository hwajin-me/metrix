import Testing
import AppKit
@testable import Metrix

struct MarkdownDisplayTests {
    @Test func nestedListAndMathStyle() {
        let nested = NSAttributedString(matrixMarkdown: "  - nested")
        #expect(nested.string == "• nested")
        #expect((nested.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.firstLineHeadIndent == 12)
        for source in ["- item $x^2$", "# Heading $x^2$", "> $x^2$"] {
            let result = NSAttributedString(matrixMarkdown: source)
            let index = (result.string as NSString).range(of: "x²").location
            #expect(index != NSNotFound)
            if index != NSNotFound {
                #expect(result.attribute(.paragraphStyle, at: index, effectiveRange: nil) != nil)
                if source.hasPrefix("-") {
                    #expect((result.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle)?.headIndent == 18)
                }
            }
        }
    }

    @Test func codeDelimitersAndTable() {
        for (source, expected) in [
            ("```hello```", "hello"),
            ("before ```hello``` after", "before hello after"),
            ("``a ` b``", "a ` b"),
            ("`` `$x$` ``", "`$x$`"),
            ("``a```", "``a```"),
            ("```sh\necho $HOME\n```", "echo $HOME"),
            ("```sh\n$x$", "$x$")
        ] {
            #expect(NSAttributedString(matrixMarkdown: source).string == expected)
        }
        let table = NSAttributedString(matrixMarkdown: "| A | B |\n| - | - |\n| `$x$` | y |")
        let index = (table.string as NSString).range(of: "$x$").location
        #expect(index != NSNotFound)
        if index != NSNotFound {
            #expect(table.attribute(.backgroundColor, at: index, effectiveRange: nil) != nil)
            #expect(table.attribute(.matrixMathSource, at: index, effectiveRange: nil) == nil)
        }
    }

    @Test func escapedOpenersAndLiteralCodeBackslashes() {
        let escaped = NSAttributedString(matrixMarkdown: #"\`plain`"#)
        #expect(escaped.string == "`plain`")
        #expect(escaped.attribute(.backgroundColor, at: 1, effectiveRange: nil) == nil)
        #expect(NSAttributedString(matrixMarkdown: #"`a\b\`"#).string == #"a\b\"#)
        let even = NSAttributedString(matrixMarkdown: #"\\`code`"#)
        #expect(even.string == #"\code"#)
        #expect(even.attribute(.backgroundColor, at: even.length - 1, effectiveRange: nil) != nil)
    }

    @Test func blocksKeepStylingAfterCode() {
        for marker in ["# ", "> ", "- ", "* ", "+ ", "1. "] {
            let result = NSAttributedString(matrixMarkdown: marker + "before `code` after")
            let after = (result.string as NSString).range(of: "after").location
            let code = (result.string as NSString).range(of: "code").location
            #expect(result.attribute(.paragraphStyle, at: after, effectiveRange: nil) != nil)
            #expect(result.attribute(.backgroundColor, at: code, effectiveRange: nil) != nil)
            if marker == "# " {
                let firstFont = result.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
                let lastFont = result.attribute(.font, at: after, effectiveRange: nil) as? NSFont
                #expect(firstFont?.pointSize == lastFont?.pointSize)
                #expect(lastFont?.fontDescriptor.symbolicTraits.contains(.bold) == true)
            }
        }
    }

    @Test func manySiblingSpans() {
        let result = NSAttributedString(matrixMarkdown: String(repeating: "`a` ", count: 30) + "**bold**")
        #expect(result.string == String(repeating: "a ", count: 30) + "bold")
        let font = result.attribute(.font, at: result.length - 1, effectiveRange: nil) as? NSFont
        #expect(font?.fontDescriptor.symbolicTraits.contains(.bold) == true)
    }

    @Test func displayNewlines() {
        #expect(NSAttributedString(matrixMarkdown: "$$\na + b\n$$").string == "a + b")
        #expect(NSAttributedString(matrixMarkdown: "before\n$$\n\\alpha\n$$\nafter").string == "before\nα\nafter")
    }

    @Test func unclosedHTMLMath() {
        let result = NSAttributedString(matrixHTML: String(repeating: "<span data-mx-maths=\"x\">", count: 1000) + "tail")
        #expect(result?.string == String(repeating: "x", count: 1000) + "tail")
    }
}
