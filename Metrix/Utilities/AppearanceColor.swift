import SwiftUI

enum AppearanceColor: String, CaseIterable {
    case automatic = "Automatic", blue = "Ocean", violet = "Violet", berry = "Berry"
    case rust = "Rust", green = "Forest", teal = "Teal", slate = "Slate"

    static let accentKey = "appearance.accent"
    static let backgroundKey = "appearance.groundColor"
    static let bubbleKey = "appearance.outgoingColor"
    static let listFontKey = "appearance.listFont"

    /// Dark enough for white text on sent messages.
    var color: Color? {
        switch self {
        case .automatic: nil
        case .blue: Color(red: 0.04, green: 0.34, blue: 0.76)
        case .violet: Color(red: 0.41, green: 0.25, blue: 0.76)
        case .berry: Color(red: 0.68, green: 0.12, blue: 0.35)
        case .rust: Color(red: 0.66, green: 0.25, blue: 0.06)
        case .green: Color(red: 0.11, green: 0.42, blue: 0.23)
        case .teal: Color(red: 0.02, green: 0.41, blue: 0.44)
        case .slate: Color(red: 0.27, green: 0.33, blue: 0.42)
        }
    }
}

struct AppearanceTint: ViewModifier {
    @AppStorage(AppearanceColor.accentKey) private var accent = AppearanceColor.automatic
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let tint = accent.color.map { scheme == .dark ? $0.mix(with: .white, by: 0.42) : $0 }
        content.tint(tint)
    }
}

struct AppearancePalette: View {
    @AppStorage(AppearanceColor.accentKey) private var accent = AppearanceColor.automatic
    @AppStorage(AppearanceColor.backgroundKey) private var ground = AppearanceColor.automatic
    @AppStorage(AppearanceColor.bubbleKey) private var bubble = AppearanceColor.automatic
    @AppStorage(MessageBubbleStyle.key) private var style = MessageBubbleStyle.standard

    var body: some View {
        Section("Colors") {
            picker("App Accent", $accent)
            picker("Conversation Background", $ground)
            if style.drawsBubble && !style.isSenderColored {
                picker("Sent Text Bubbles", $bubble)
            }
        }
    }

    private func picker(_ label: LocalizedStringKey, _ selection: Binding<AppearanceColor>) -> some View {
        Picker(label, selection: selection) {
            ForEach(AppearanceColor.allCases, id: \.self) { option in
                Label {
                    Text(LocalizedStringKey(option.rawValue))
                } icon: {
                    Image(systemName: option == .automatic ? "circle.lefthalf.filled" : "circle.fill")
                        .foregroundStyle(option.color ?? .primary)
                }.tag(option)
            }
        }
    }
}
