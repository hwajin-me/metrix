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
