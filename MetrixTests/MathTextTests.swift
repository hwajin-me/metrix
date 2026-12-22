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
