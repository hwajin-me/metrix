// AppIconChoice.swift
//
// The icons Metrix can wear: a light and dark default, other colours, and a
// simpler flat set. On iPhone and iPad the Home Screen icon changes; on the
// Mac, the Dock's while Metrix runs.

import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

enum AppIconChoice: String, CaseIterable, Identifiable {
    // Preserve the original empty Violet ID in saved profiles and Dock preferences.
    // Only the system icon name changes when an existing profile is applied.
    case automatic = "Automatic"
    case green = "Green"
    case mint = "AppIcon-Mint"
    case teal = "AppIcon-Teal"
    case sky = "AppIcon-Sky"
    case ocean = "AppIcon-Ocean"
    case indigo = "AppIcon-Indigo"
    case violet = ""
    case orchid = "AppIcon-Orchid"
    case rose = "AppIcon-Rose"
    case cherry = "AppIcon-Cherry"
    case sunset = "AppIcon-Sunset"
    case amber = "AppIcon-Amber"
    case graphite = "AppIcon-Graphite"
    case midnight = "AppIcon-Midnight"
    case paper = "AppIcon-Paper"
    case ink = "AppIcon-Ink"

    static let didApplyIcon = Notification.Name("AppIconChoice.didApplyIcon")
    static let key = "appearance.appIcon"

    var id: String { rawValue }

    /// The name the system knows the icon by; none for the one it ships with.
    var iconName: String? {
        switch self {
        case .automatic: nil
        case .green: "AppIcon-Green"
        case .violet: "AppIcon-Violet"
        default: rawValue
        }
    }

    static func installed(_ name: String?) -> Self {
        allCases.first { $0.iconName == name } ?? .automatic
    }

    var label: LocalizedStringKey {
        switch self {
        case .automatic: "Automatic"
        case .green: "Green"
        case .mint: "Mint"
        case .teal: "Teal"
        case .sky: "Sky"
        case .ocean: "Ocean"
        case .indigo: "Indigo"
        case .violet: "Violet"
        case .orchid: "Orchid"
        case .rose: "Rose"
        case .cherry: "Cherry"
        case .sunset: "Sunset"
        case .amber: "Amber"
        case .graphite: "Graphite"
        case .midnight: "Midnight"
        case .paper: "Paper"
        case .ink: "Ink"
        }
    }

    /// Flat colour and no glass: the simpler set.
    var isSimple: Bool { [.automatic, .paper, .graphite, .midnight, .ink].contains(self) }

    static let colorful: [AppIconChoice] = allCases.filter { !$0.isSimple }
    static let simple: [AppIconChoice] = allCases.filter(\.isSimple)

    /// Matches the icon's own colours, for its preview.
    var background: AnyShapeStyle {
        func p3(_ red: Double, _ green: Double, _ blue: Double) -> Color {
            Color(.displayP3, red: red, green: green, blue: blue)
        }
        func gradient(_ top: Color, _ bottom: Color) -> AnyShapeStyle {
            AnyShapeStyle(LinearGradient(colors: [top, bottom], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.85)))
        }
        switch self {
        case .automatic: return AnyShapeStyle(Color.primary.opacity(0.08))
        case .green: return gradient(p3(0.39, 0.94, 0.36), p3(0.05, 0.74, 0.24))
        case .mint: return gradient(p3(0.3, 0.9, 0.72), p3(0.03, 0.4, 0.38))
        case .teal: return gradient(p3(0.29, 0.85, 0.87), p3(0.01, 0.47, 0.6))
        case .sky: return gradient(p3(0.36, 0.79, 1), p3(0.04, 0.48, 0.96))
        case .ocean: return gradient(p3(0.25, 0.62, 1), p3(0.05, 0.2, 0.55))
        case .indigo: return gradient(p3(0.4, 0.47, 1), p3(0.2, 0.16, 0.72))
        case .violet: return gradient(p3(0.47, 0.36, 1), p3(0.16, 0.1, 0.45))
        case .orchid: return gradient(p3(0.84, 0.54, 1), p3(0.56, 0.18, 0.88))
        case .rose: return gradient(p3(1, 0.45, 0.68), p3(0.55, 0.1, 0.35))
        case .cherry: return gradient(p3(1, 0.41, 0.39), p3(0.84, 0.06, 0.19))
        case .sunset: return gradient(p3(1, 0.62, 0.3), p3(0.85, 0.2, 0.42))
        case .amber: return gradient(p3(1, 0.79, 0.19), p3(0.97, 0.43, 0.015))
        case .graphite: return AnyShapeStyle(p3(0.42, 0.42, 0.42))
        case .midnight: return AnyShapeStyle(Color.black)
        case .paper: return AnyShapeStyle(Color.white)
        case .ink: return AnyShapeStyle(Self.inkColor)
        }
    }

    /// Ink's violet background.
    private static let inkColor = Color(.displayP3, red: 0.30, green: 0.22, blue: 0.80)

    var glyphColor: Color {
        switch self {
        case .paper, .amber, .green: .black
        default: .white
        }
    }

    /// The icon in use.
    @MainActor static var current: AppIconChoice {
        #if os(iOS)
        installed(UIApplication.shared.alternateIconName)
        #else
        UserDefaults.standard.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .automatic
        #endif
    }

    /// Puts the icon on. Throws when the system refused it.
    @MainActor func apply() async throws {
        #if os(iOS)
        guard UIApplication.shared.supportsAlternateIcons else { throw CocoaError(.featureUnsupported) }
        try await UIApplication.shared.setAlternateIconName(iconName)
        #else
        UserDefaults.standard.set(rawValue, forKey: Self.key)
        Self.showInDock(self)
        #endif
    }

    #if os(macOS)
    /// On the Mac only the Dock's icon can change, and only while Metrix
    /// runs: put back at each launch.
    @MainActor static func showStoredInDock() {
        let choice = current
        guard choice != .automatic else { return }
        showInDock(choice)
    }

    @MainActor private static func showInDock(_ choice: AppIconChoice) {
        guard choice != .automatic else {
            NSApp?.applicationIconImage = nil
            return
        }
        // The icon from the asset catalog, or drawn from its colours.
        NSApp?.applicationIconImage = choice.iconName.flatMap { NSImage(named: $0) } ?? drawn(choice)
    }

    @MainActor private static func drawn(_ choice: AppIconChoice) -> NSImage? {
        let renderer = ImageRenderer(content: AppIconPreview(choice: choice, size: 412).padding(50))
        renderer.scale = 2
        return renderer.nsImage
    }
    #endif
}

/// A picture of an icon, drawn from its colours and the glyph.
struct AppIconPreview: View {
    let choice: AppIconChoice
    @Environment(\.colorScheme) private var scheme
    private var visible: AppIconChoice { choice == .automatic ? (scheme == .dark ? .midnight : .paper) : choice }
    var size: CGFloat = 56

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
            .fill(visible.background)
            .overlay {
                Image("AppIconGlyph")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(visible.glyphColor)
                    .shadow(color: .black.opacity(choice.isSimple ? 0 : 0.18), radius: size * 0.04, y: size * 0.02)
            }
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
                    .strokeBorder(.primary.opacity(choice.isSimple ? 0.25 : 0.12), lineWidth: choice.isSimple ? 1 : 0.5)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// The icons to choose from: colours, then the simpler set.
struct AppIconPicker: View {
    @State private var selection = AppIconChoice.current
    @State private var failure: String?
    /// One change at a time: the system turns down a second while it is
    /// still telling the user of the first.
    @State private var applying = false

    var body: some View {
        VStack(alignment: .leading, spacing: UIArea.pages.gap(14)) {
            row([.automatic, .paper, .graphite, .midnight] + AppIconChoice.colorful + [.ink])
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, UIArea.pages.gap(6))
        .onReceive(NotificationCenter.default.publisher(for: AppIconChoice.didApplyIcon)) { _ in
            selection = .current
        }
    }

    private func row(_ choices: [AppIconChoice]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 66, maximum: 84), spacing: UIArea.pages.gap(10), alignment: .top)],
                  alignment: .leading, spacing: UIArea.pages.gap(12)) {
            Group {
                ForEach(choices) { choice in
                    Button {
                        choose(choice)
                    } label: {
                        VStack(spacing: UIArea.pages.gap(6)) {
                            AppIconPreview(choice: choice)
                                .padding(UIArea.pages.gap(3))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 62 * 0.225, style: .continuous)
                                        .strokeBorder(Color.accentColor, lineWidth: selection == choice ? 2.5 : 0)
                                }
                                .scaleEffect(selection == choice ? 1 : 0.94)
                                // Not by color alone: a check marks the one in use.
                                .overlay(alignment: .bottomTrailing) {
                                    if selection == choice {
                                        Image(systemName: "checkmark.circle.fill")
                                            .symbolRenderingMode(.palette)
                                            .foregroundStyle(.white, Color.accentColor)
                                            .font(.body)
                                            .offset(x: 4, y: 4)
                                    }
                                }
                            Text(choice.label)
                                .font(.caption)
                                .foregroundStyle(selection == choice ? .primary : .secondary)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(applying)
                    .accessibilityIdentifier("appIcon." + (choice.iconName ?? "default"))
                    .accessibilityLabel(Text(choice.label))
                    .accessibilityAddTraits(selection == choice ? .isSelected : [])
                }
            }
        }
    }

    private func choose(_ choice: AppIconChoice) {
        guard choice != selection, !applying else { return }
        applying = true
        withAnimation(.snappy) { selection = choice }
        failure = nil
        Task {
            defer { applying = false }
            do {
                try await choice.apply()
                NotificationCenter.default.post(name: AppIconChoice.didApplyIcon, object: nil)
            } catch {
                let message = String(localized: "The icon could not be changed.")
                failure = message
                AccessibilityNotification.Announcement(message).post()
            }
            // The icon showing, whichever way it went.
            withAnimation(.snappy) { selection = AppIconChoice.current }
        }
    }
}
