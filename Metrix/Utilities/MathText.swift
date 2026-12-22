import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension NSAttributedString.Key {
    static let matrixMathSource = NSAttributedString.Key("matrixMathSource")
    static let matrixMathAccessibility = NSAttributedString.Key("matrixMathAccessibility")
}

/// Small, local-only LaTeX presentation fallback. Never evaluates TeX commands.
enum MathText {
    static let maximumBytes = 4096
    static let maximumDepth = 16
    private static let commands: [String: String] = [
        "alpha":"α", "beta":"β", "gamma":"γ", "delta":"δ", "epsilon":"ε", "zeta":"ζ", "eta":"η", "theta":"θ", "iota":"ι", "kappa":"κ", "lambda":"λ", "mu":"μ", "nu":"ν", "xi":"ξ", "pi":"π", "rho":"ρ", "sigma":"σ", "tau":"τ", "upsilon":"υ", "phi":"φ", "chi":"χ", "psi":"ψ", "omega":"ω",
        "Gamma":"Γ", "Delta":"Δ", "Theta":"Θ", "Lambda":"Λ", "Xi":"Ξ", "Pi":"Π", "Sigma":"Σ", "Phi":"Φ", "Psi":"Ψ", "Omega":"Ω",
        "pm":"±", "mp":"∓", "times":"×", "cdot":"⋅", "div":"÷", "leq":"≤", "le":"≤", "geq":"≥", "ge":"≥", "neq":"≠", "approx":"≈", "equiv":"≡", "infty":"∞", "sum":"∑", "prod":"∏", "int":"∫", "partial":"∂", "nabla":"∇", "rightarrow":"→", "leftarrow":"←", "Rightarrow":"⇒", "Leftarrow":"⇐", "leftrightarrow":"↔", "Leftrightarrow":"⇔", "in":"∈", "notin":"∉", "subset":"⊂", "subseteq":"⊆", "cup":"∪", "cap":"∩", "forall":"∀", "exists":"∃", "emptyset":"∅", "ldots":"…", "dots":"…"
    ]

    static func render(_ source: String, display: Bool = false) -> NSAttributedString {
        let source = String(source.unicodeScalars.filter { ![0x061C, 0x200B, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2060, 0x2066, 0x2067, 0x2068, 0x2069, 0xFEFF].contains($0.value) })
        guard source.utf8.prefix(maximumBytes + 1).count <= maximumBytes else {
            var bounded = ""
            var bytes = 0
            for character in source {
                let count = String(character).utf8.count
                guard bytes + count <= maximumBytes else { break }
                bounded.append(character); bytes += count
            }
            return NSAttributedString(string: bounded + "…")
        }
        var parser = Parser(chars: Array(source))
        let result = parser.parse(depth: 0)
        let range = NSRange(location: 0, length: result.length)
        let paragraph = NSMutableParagraphStyle()
        if display { paragraph.alignment = .center; paragraph.paragraphSpacing = 8 }
        result.addAttributes([.matrixMathSource: source, .matrixMathAccessibility: "Math: " + source], range: range)
        if display { result.addAttribute(.paragraphStyle, value: paragraph, range: range) }
        return result
    }

    private struct Parser {
        let chars: [Character]
        var index = 0
        func font(_ size: CGFloat = 14) -> NSFont { NSFont.systemFont(ofSize: size).adding(.italic) }
        mutating func group(depth: Int) -> NSMutableAttributedString {
            if index < chars.count, chars[index] == "{" {
                index += 1
                return parse(depth: depth + 1, grouped: true)
            }
            guard index < chars.count else { return NSMutableAttributedString(string: "") }
            let c = chars[index]; index += 1
            return NSMutableAttributedString(string: String(c))
        }
        mutating func parse(depth: Int, grouped: Bool = false) -> NSMutableAttributedString {
            let out = NSMutableAttributedString(string: "")
            guard depth <= MathText.maximumDepth else {
                // Preserve the remaining source; do not descend any further.
                out.append(NSAttributedString(string: String(chars[index...])))
                index = chars.count
                return out
            }
            func append(_ text: String) { out.append(NSAttributedString(string: text, attributes: [.font: font()])) }
            while index < chars.count {
                let c = chars[index]; index += 1
                if c == "}", grouped { break }
                if c == "{" { out.append(parse(depth: depth + 1, grouped: true)); continue }
                if c == "^" || c == "_" {
                    let value = group(depth: depth).string
                    let plain = Array("0123456789+-=()in")
                    let mapped = Array(c == "^" ? "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁼⁽⁾ⁱⁿ" : "₀₁₂₃₄₅₆₇₈₉₊₋₌₍₎ᵢₙ")
                    if value.allSatisfy({ plain.contains($0) }) {
                        append(String(value.map { mapped[plain.firstIndex(of: $0)!] }))
                    } else {
                        out.append(NSAttributedString(string: value, attributes: [.font: font(10), .baselineOffset: c == "^" ? 5.0 : -3.0]))
                    }
                    continue
                }
                guard c == "\\" else { append(String(c)); continue }
                let start = index
                while index < chars.count, chars[index].isASCII, chars[index].isLetter { index += 1 }
                let command = String(chars[start..<index])
                if command.isEmpty {
                    if index < chars.count {
                        let escaped = chars[index]; index += 1
                        append([",", ";", " ", ":", "!"].contains(escaped) ? " " : String(escaped))
                    } else { append("\\") }
                } else if command == "left" || command == "right" { continue
                } else if command == "text" { append(group(depth: depth).string)
                } else if command == "sqrt" { append("√(" + group(depth: depth).string + ")")
                } else if command == "frac" {
                    let a = group(depth: depth).string, b = group(depth: depth).string
                    append(a.count == 1 && b.count == 1 ? a + "⁄" + b : "(" + a + ")/(" + b + ")")
                } else if command == "mathbb" {
                    let value = group(depth: depth).string
                    append(["R":"ℝ", "N":"ℕ", "Z":"ℤ", "Q":"ℚ", "C":"ℂ", "P":"ℙ", "H":"ℍ"][value] ?? value)
                } else { append(MathText.commands[command] ?? "\\" + command) }
            }
            return out
        }
    }

    private static let shellVariable = try! NSRegularExpression(pattern: #"^[A-Z_][A-Z0-9_]*(?:\s|[\"\'=/,:;]).*"#)
    private static let mathRegex = try! NSRegularExpression(pattern: #"(?<![$])\$\$([^$]{1,4096})\$\$(?!\d)|(?<![$])\$(?![\s\d$])([^$\n]{0,4095}[^\s$])\$(?![\d$])"#)

    /// Conservative delimiters: reject currency, escaped dollars and multiline inline math.
    static func matches(in text: String) -> [NSTextCheckingResult] {
        mathRegex.matches(in: text, range: NSRange(text.startIndex..., in: text)).filter { match in
            let input = text as NSString
            func escaped(_ index: Int) -> Bool {
                var cursor = index
                while cursor > 0 && input.character(at: cursor - 1) == 92 { cursor -= 1 }
                return (index - cursor) % 2 == 1
            }
            let display = match.range(at: 1).location != NSNotFound
            guard !escaped(match.range.location),
                  !escaped(NSMaxRange(match.range) - (display ? 2 : 1)) else { return false }
            guard match.range(at: 2).location != NSNotFound else { return true }
            let value = (text as NSString).substring(with: match.range(at: 2))
            return shellVariable.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) == nil
        }
    }
}
