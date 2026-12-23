// InterfaceStyle.swift
//
// What the app's windows are made of, apart from whether they are light or
// dark: solid, or Liquid Glass over whatever is behind them.

import SwiftUI

nonisolated enum InterfaceStyle: String, CaseIterable, Identifiable {
    case standard, glass

    static let key = "appearance.interfaceStyle"
    /// How much of the system's own background is mixed into the glass.
    static let tintKey = "appearance.glassTint"
    static let standardTint = 0.35
    /// Short of solid, which is the other style.
    static let tintRange: ClosedRange<Double> = 0...0.85

    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .standard: "Standard"
        case .glass: "Liquid Glass"
        }
    }

    /// Liquid Glass used to be a fourth appearance beside Dark, and always dark.
    static func migrateAppearance(in defaults: UserDefaults = .standard) {
        guard defaults.string(forKey: "appearance.mode") == "glass" else { return }
        defaults.set(AppAppearance.dark.rawValue, forKey: "appearance.mode")
        defaults.set(glass.rawValue, forKey: key)
    }
}

nonisolated extension EnvironmentValues {
    /// Whether the window is Liquid Glass. An opaque fill across a view hides it.
    @Entry var usesGlassTheme = false
}

extension View {
    /// The appearance and the material of a whole window.
    func windowTheme(isMain: Bool = false) -> some View { modifier(WindowTheme(isMain: isMain)) }

    /// A card that groups content on the page: a quiet fill, or glass of its
    /// own where the window is glass.
    func groupedCard(cornerRadius: CGFloat = 16) -> some View { modifier(GroupedCard(cornerRadius: cornerRadius)) }
}

extension View {
    /// Fades what scrolls under the toolbar of a glass window, which has no
    /// background of its own there.
    func toolbarFade() -> some View { modifier(ToolbarFade()) }
}

extension View {
    /// Turns off the animations below for who asked for less motion, so no
    /// view has to look itself.
    func respectsReduceMotion() -> some View { modifier(RespectsReduceMotion()) }
}

private struct RespectsReduceMotion: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    func body(content: Content) -> some View {
        content.transaction { transaction in
            guard reducesMotion else { return }
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }
}

private struct ToolbarFade: ViewModifier {
    @Environment(\.usesGlassTheme) private var usesGlass

    func body(content: Content) -> some View {
        if usesGlass {
            content.mask {
                GeometryReader { proxy in
                    let bar = proxy.safeAreaInsets.top
                    VStack(spacing: 0) {
                        // Gone by the middle of the bar, where its title is.
                        LinearGradient(stops: [.init(color: .clear, location: 0.55), .init(color: .black, location: 1)],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: bar + 8)
                        Rectangle()
                    }
                    .ignoresSafeArea()
                }
            }
        } else {
            content
        }
    }
}

private struct WindowTheme: ViewModifier {
    let isMain: Bool
    @AppStorage("appearance.mode") private var mode: AppAppearance = .system
    @AppStorage(InterfaceStyle.key) private var style = InterfaceStyle.standard
    @Environment(\.accessibilityReduceTransparency) private var reducesTransparency

    func body(content: Content) -> some View {
        themed(content)
            .modifier(AppearanceTint())
            .respectsReduceMotion()
    }

    @ViewBuilder
    private func themed(_ content: Content) -> some View {
        #if os(macOS)
        let glass = style == .glass && !reducesTransparency
        content
            .environment(\.usesGlassTheme, glass)
            .scrollContentBackground(glass ? .hidden : .automatic)
            .toolbarBackgroundVisibility(glass ? .hidden : .automatic, for: .windowToolbar)
            .background {
                if glass { WindowGlass(leastTint: isMain ? 0 : 0.3) }
            }
            .background(GlassWindowConfigurator(usesGlass: glass, isMain: isMain))
            .preferredColorScheme(mode.colorScheme)
            .buttonBorderShape(.capsule)
        #else
        content.preferredColorScheme(mode.colorScheme)
        #endif
    }
}

#if os(macOS)
/// The glass of a window or a sheet, with as much tint as was chosen.
struct WindowGlass: View {
    /// The least tint. More for what is over another of the app's windows,
    /// whose text must not mix with its own.
    var leastTint = 0.0
    @AppStorage(InterfaceStyle.tintKey) private var tint = InterfaceStyle.standardTint

    var body: some View {
        ZStack {
            LiquidGlassBackdrop()
            Color(PlatformColor.windowBackground).opacity(leastTint + (1 - leastTint) * tint)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}
#endif

private struct GroupedCard: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.usesGlassTheme) private var usesGlass

    func body(content: Content) -> some View {
        if usesGlass {
            content
                .background(.primary.opacity(0.06), in: .rect(cornerRadius: cornerRadius))
                .overlay { RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(.primary.opacity(0.09), lineWidth: 0.5) }
        } else {
            content.background(.fill.quaternary, in: .rect(cornerRadius: cornerRadius))
        }
    }
}
