import Testing
import AppKit
import Foundation
@testable import Metrix

struct MathTextTests {
    @Test func conversions() {
        #expect(MathText.render(#"\alpha + \beta"#).string == "α + β")
        #expect(MathText.render(#"\frac{a}{b}"#).string == "a⁄b")
        #expect(MathText.render(#"x^{12}_i"#).string == "x¹²ᵢ")
        #expect(MathText.render(#"\sqrt{x}"#).string == "√(x)")
        #expect(MathText.render(#"\unknown{x}"#).string == #"\unknownx"#)
    }
    @Test func bounds() {
        #expect(MathText.render(String(repeating: "x", count: 5000)).length <= 4097)
        #expect(MathText.render(String(repeating: "{", count: 100) + "x").length < 110)
    }
    @Test func codeIsOpaqueToMath() {
        for source in ["`$x$` tail", "```sh\necho $HOME $PATH\n```\n$x$"] {
            let parsed = NSAttributedString(matrixMarkdown: source)
            #expect(parsed.string.contains(source.hasPrefix("```") ? "echo $HOME $PATH" : "$x$"))
            #expect(parsed.attribute(.matrixMathSource, at: 0, effectiveRange: nil) == nil)
        }
        #expect(NSAttributedString(matrixMarkdown: "+ item").string.contains("• item"))
        #expect(NSAttributedString(matrixMarkdown: "1. item").string.contains("1. item"))
    }
    @Test func safety() {
        #expect(MathText.matches(in: "$HOME and $PATH").isEmpty)
        #expect(MathText.render("a\u{202E}b\u{200B}c").string == "abc")
        #expect(NSAttributedString(matrixHTML: "<span data-mx-maths=\"x\"/>tail")?.string.contains("tail") == true)
        #expect(NSAttributedString(matrixHTML: "<span data-mx-maths=\"x\">tail")?.string.contains("tail") == true)
        #expect(NSAttributedString(matrixHTML: "<details><summary>Title</summary>Body</details>")?.string.contains("Title\nBody") == true)
    }
    @Test func roundThreeSafety() {
        for source in ["$HOME/$USER", "$HOME=$PATH", #"$x\$"#, #"\$x\$"#] {
            #expect(MathText.matches(in: source).isEmpty)
        }
        #expect(MathText.matches(in: #"\\$x$"#).count == 1)
        #expect(MathText.render("👨‍👩‍👧").string == "👨‍👩‍👧")
        for source in [String(repeating: "α", count: 3000), String(repeating: "👨‍👩‍👧", count: 500)] {
            let result = MathText.render(source).string
            #expect(result.hasSuffix("…"))
            #expect(result.dropLast().utf8.count <= MathText.maximumBytes)
            #expect(source.hasPrefix(String(result.dropLast())))
        }
        #expect(MathText.render("x").attribute(.paragraphStyle, at: 0, effectiveRange: nil) == nil)
    }
    @Test func currency() {
        #expect(MathText.matches(in: "$5 and $10").isEmpty)
        #expect(MathText.matches(in: "$ x $").isEmpty)
        #expect(MathText.matches(in: "$x^2$ and $$x+1$$").count == 2)
    }
    @Test func html() {
        let parsed = NSAttributedString(matrixHTML: #"<span data-mx-maths="\alpha"><code>fallback</code></span> tail"#)
        #expect(parsed?.string == "α tail")
        #expect(NSAttributedString(matrixHTML: "<strike>gone</strike>")?.attribute(.strikethroughStyle, at: 0, effectiveRange: nil) != nil)
        let table = NSAttributedString(matrixHTML: "<table><tr><td>a</td><td>b</td></tr></table>")
        #expect(table?.string.contains("a\tb") == true)
        #expect(NSAttributedString(matrixHTML: "<ul><li>one</li></ul>")?.string.contains("• one") == true)
    }
}
