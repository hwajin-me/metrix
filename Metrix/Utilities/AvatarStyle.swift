// AvatarStyle.swift
//
// How the picture of someone, or of a room, without one of its own is drawn.

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import RelayInterface
import SwiftUI

/// The colours of a picture drawn in place of a missing one.
nonisolated enum AvatarStyle: String, CaseIterable, Identifiable {
    case soft, gradient, vivid, monochrome

    static let key = "appearance.avatarStyle"
    static let standard = AvatarStyle.soft

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .soft: "Soft"
        case .gradient: "Gradient"
        case .vivid: "Vivid"
        case .monochrome: "Monochrome"
        }
    }

    /// Lightness and chroma in OKLCH, for one appearance. Each pair of fill and
    /// ink keeps 4.5:1 at every hue, but for `vivid`, whose ink is white.
    struct Tones: Equatable {
        let top: (l: Double, c: Double)
        let bottom: (l: Double, c: Double)
        let ink: (l: Double, c: Double)

        static func == (one: Tones, other: Tones) -> Bool {
            one.top == other.top && one.bottom == other.bottom && one.ink == other.ink
        }
    }

    func tones(dark: Bool) -> Tones {
        switch (self, dark) {
        case (.soft, false): Tones(top: (0.90, 0.040), bottom: (0.90, 0.040), ink: (0.44, 0.085))
        case (.soft, true): Tones(top: (0.36, 0.040), bottom: (0.36, 0.040), ink: (0.87, 0.060))
        case (.gradient, false): Tones(top: (0.93, 0.035), bottom: (0.83, 0.065), ink: (0.40, 0.085))
        case (.gradient, true): Tones(top: (0.45, 0.065), bottom: (0.32, 0.045), ink: (0.94, 0.035))
        case (.vivid, false): Tones(top: (0.72, 0.11), bottom: (0.72, 0.11), ink: (1, 0))
        case (.vivid, true): Tones(top: (0.55, 0.12), bottom: (0.55, 0.12), ink: (1, 0))
        case (.monochrome, false): Tones(top: (0.90, 0), bottom: (0.90, 0), ink: (0.44, 0))
        case (.monochrome, true): Tones(top: (0.38, 0), bottom: (0.38, 0), ink: (0.90, 0))
        }
    }

    func fill(for id: String) -> AnyShapeStyle {
        let hue = Color.stableHue(for: id)
        let top = Color(hue: hue, light: tones(dark: false).top, dark: tones(dark: true).top)
        guard self == .gradient else { return AnyShapeStyle(top) }
        let bottom = Color(hue: hue, light: tones(dark: false).bottom, dark: tones(dark: true).bottom)
        return AnyShapeStyle(LinearGradient(colors: [top, bottom], startPoint: .top, endPoint: .bottom))
    }

    func ink(for id: String) -> Color {
        Color(hue: Color.stableHue(for: id), light: tones(dark: false).ink, dark: tones(dark: true).ink)
    }
}

/// What is drawn on it.
nonisolated enum AvatarContent: String, CaseIterable, Identifiable {
    case initials, letter, symbol

    static let key = "appearance.avatarContent"
    static let standard = AvatarContent.initials

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .initials: "Initials"
        case .letter: "One Letter"
        case .symbol: "Symbol"
        }
    }

    /// The letters of a name, or `nil` where a symbol is drawn.
    func text(for name: String) -> String? {
        // A phone number has no initials: the person Messages draws.
        guard self != .symbol, !Self.isNumber(name) else { return nil }
        let words = name.split(whereSeparator: \.isWhitespace)
            // A Matrix ID's first letter is the one after its sign.
            .map { $0.drop(while: \.isPunctuation) }
            .filter { !$0.isEmpty }
        guard let first = words.first else { return nil }
        if self == .letter { return first.prefix(1).uppercased() }
        guard words.count > 1 else { return first.prefix(2).uppercased() }
        return (first.prefix(1) + words[1].prefix(1)).uppercased()
    }

    private static func isNumber(_ name: String) -> Bool {
        name.filter(\.isNumber).count >= 3 && name.allSatisfy { $0.isNumber || "+-() .".contains($0) }
    }
}

extension RoomSummary {
    /// What stands for a conversation of this kind when letters do not.
    var avatarSymbol: String {
        if isSpace { return "square.grid.2x2.fill" }
        return isDirect ? "person.fill" : "person.2.fill"
    }
}
