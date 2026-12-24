// Copyright 2026 Link Dupont
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import SwiftUI

/// The Appearance tab of the Settings window, providing visual pickers for
/// the app's color scheme (light, dark, or system) and message bubble styles
/// (grey vs. colored), styled after Apple's System Settings appearance picker.
struct SettingsAppearanceTab: View {
    @AppStorage("appearance.mode") private var appearanceMode: AppAppearance = .system
    @AppStorage(InterfaceStyle.key) private var interfaceStyle = InterfaceStyle.standard
    @AppStorage(InterfaceStyle.tintKey) private var glassTint = InterfaceStyle.standardTint
    @AppStorage(ConversationGround.Depth.key)
    private var groundDepth = ConversationGround.Depth.standard
    @AppStorage(ConversationGround.FieldDepth.key)
    private var fieldDepth = ConversationGround.FieldDepth.standard
    @AppStorage(ConversationGround.BarShadow.key)
    private var barShadow = ConversationGround.BarShadow.standard

    var body: some View {
        Form {
            #if os(iOS)
            Section("Navigation Style") {
                Button("WWDC26 Style") {
                    UserDefaults.standard.removeObject(forKey: ConversationBackdrop.key)
                    for flag in LayoutFlag.navigation { AppearanceLayout.shared.set(true, for: flag) }
                    for value in LayoutValue.navigation { AppearanceLayout.shared.set(value.standard, for: value) }
                }
                .accessibilityIdentifier("appearance.wwdc26")
                LayoutToggle("Glass Around Profile Picture", .profileGlass)
                ConversationBackdropPicker()
                LayoutSlider("Conversation Top Fade", .headerFade)
                LayoutSlider("Profile Picture Size", .profileSize)
            }
            #endif
            AppearanceProfilesSection()
            theme
            AppearancePalette()
            #if os(macOS)
            MenuAppearanceSection()
            #endif
            BannerAppearanceSection()
            #if os(iOS)
            Section {
                AppearanceLink("Menus & Navigation", symbol: "menubar.rectangle", id: "menus") {
                    MenuAppearanceSection()
                }
                AppearanceLink("App Icon", symbol: "app.fill", id: "icon") {
                    Section { AppIconPicker() }
                }
                AppearanceLink("Profile Pictures", symbol: "person.crop.circle.fill", id: "pictures") {
                    ProfilePictureSection()
                }
            }
            Section {
                AppearanceLink("Conversation List", symbol: "list.bullet", id: "list") {
                    ListLayoutPreview()
                } content: {
                    ListLayoutSections()
                }
                AppearanceLink("Messages", symbol: "bubble.left.and.bubble.right.fill", id: "messages") {
                    MessageLayoutPreview()
                } content: {
                    MessageLayoutSections()
                }
                AppearanceLink("Rounding", symbol: "square.dashed", id: "rounding") {
                    RoomCornerPreview()
                } content: {
                    RoundingLayoutSections()
                }
                AppearanceLink("Background", symbol: "circle.lefthalf.filled", id: "background") {
                    groundPreview
                } content: {
                    Section { groundSliders }
                }
            } footer: {
                Text("Sizes, spacing, corners and what each part shows.")
            }
            Section {
                ForEach(UIArea.shown) { area in
                    AppearanceLink(area.title, symbol: area.symbol, id: "area." + area.rawValue) {
                        AreaPreview(area: area)
                    } content: {
                        AreaLayoutSections(area: area)
                    }
                }
            } header: {
                Text("Everything Else")
            } footer: {
                Text("The size of the elements and the space between them, for each part of the app.")
            }
            WholeAppLayoutSection()
            #else
            Section {
                AppIconPicker()
            } header: {
                Text("App Icon")
            } footer: {
                Text("Shown in the Dock while Metrix is open.")
            }
            ProfilePictureSection()
            Section("Conversation List") { ListLayoutPreview() }
            ListLayoutSections()
            Section("Messages") { MessageLayoutPreview() }
            MessageLayoutSections()
            AreaLayoutBrowser()
            WholeAppLayoutSection()
            Section("Conversation Background") {
                VStack(alignment: .leading, spacing: 12) {
                    groundPreview
                    groundSliders
                }
                .padding(.vertical, 4)
            }
            #endif
        }
        .formStyle(.grouped)
    }

    private var theme: some View {
        Section {
            HStack(spacing: 12) {
                Spacer()
                ForEach(AppAppearance.allCases) { mode in
                    AppearanceOption(
                        mode: mode,
                        isSelected: appearanceMode == mode
                    ) {
                        appearanceMode = mode
                    }
                }
                Spacer()
            }
            .padding(.vertical, 4)
            #if os(macOS)
            Picker("Windows", selection: $interfaceStyle) {
                ForEach(InterfaceStyle.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            if interfaceStyle == .glass {
                Slider(value: $glassTint, in: InterfaceStyle.tintRange) {
                    Text("Glass")
                } minimumValueLabel: {
                    Text("Clear")
                } maximumValueLabel: {
                    Text("Tinted")
                }
            }
            #endif
        } footer: {
            #if os(macOS)
            if interfaceStyle == .glass {
                Text("Every window shows what is behind it. Reduce Transparency in System Settings turns this off.")
            }
            #endif
        }
    }

    /// One preview for the sliders: the point of them is how the field reads
    /// against the page, which no amount of separate swatches would show.
    private var groundPreview: some View {
        ConversationGroundPreview(depth: groundDepth, fieldDepth: fieldDepth, barShadow: barShadow)
    }

    @ViewBuilder
    private var groundSliders: some View {
        shadeSlider(
            title: "Background",
            value: $groundDepth,
            range: ConversationGround.Depth.range,
            standard: ConversationGround.Depth.standard,
            accessibilityLabel: "Conversation background shade"
        )
        shadeSlider(
            title: "Message field",
            value: $fieldDepth,
            range: ConversationGround.FieldDepth.range,
            standard: ConversationGround.FieldDepth.standard,
            accessibilityLabel: "Message field shade"
        )
        shadeSlider(
            title: "Lower bar shadow",
            value: $barShadow,
            range: ConversationGround.BarShadow.range,
            standard: ConversationGround.BarShadow.standard,
            accessibilityLabel: "Lower bar shadow opacity",
            lowLabel: "None",
            highLabel: "Strong"
        )
    }
}

#if os(iOS)
/// A row that opens a page of its own, its preview kept in sight above the
/// controls.
private struct AppearanceLink<Preview: View, Content: View>: View {
    let title: LocalizedStringKey
    let symbol: String
    let id: String
    let preview: Preview
    let content: Content
    init(_ title: LocalizedStringKey, symbol: String, id: String,
         @ViewBuilder preview: () -> Preview, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.id = id
        self.preview = preview()
        self.content = content()
    }

    var body: some View {
        NavigationLink {
            page
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
        } label: {
            Label(title, systemImage: symbol)
        }
        .accessibilityIdentifier("appearance." + id)
    }

    // A single scrolling surface keeps controls reachable in short sheets.
    private var page: some View {
        Form {
            if Preview.self != EmptyView.self {
                Section {
                    preview
                        .listRowInsets(EdgeInsets())
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            content
        }
        .formStyle(.grouped)
    }
}

extension AppearanceLink where Preview == EmptyView {
    init(_ title: LocalizedStringKey, symbol: String, id: String, @ViewBuilder content: () -> Content) {
        self.init(title, symbol: symbol, id: id, preview: { EmptyView() }, content: content)
    }
}
#endif

// MARK: - Appearance Option

/// A selectable mini-desktop thumbnail for one of the three appearance modes.
private struct AppearanceOption: View {
    let mode: AppAppearance
    let isSelected: Bool
    let action: () -> Void

    #if os(iOS)
    private static let corner: CGFloat = 13
    #else
    private static let corner: CGFloat = 5
    #endif

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                AppearanceThumbnail(mode: mode)
                    .clipShape(.rect(cornerRadius: Self.corner))
                    .overlay {
                        RoundedRectangle(cornerRadius: Self.corner, style: .continuous).strokeBorder(.separator, lineWidth: 0.5)
                    }
                    .padding(4)
                    .overlay {
                        RoundedRectangle(cornerRadius: Self.corner + 4, style: .continuous)
                            .strokeBorder(
                                isSelected ? Color.accentColor : .clear,
                                lineWidth: 3
                            )
                    }

                Text(mode.label)
                    .font(.callout)
                    .foregroundStyle(isSelected ? .primary : .secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(mode.label))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Appearance Thumbnail

/// A miniature macOS desktop scene used as a thumbnail for appearance mode selection.
///
/// Light and dark modes render a single desktop with gradient wallpaper and two
/// overlapping mini windows. The "Auto" mode renders a split thumbnail: left half
/// light, right half dark.
private struct AppearanceThumbnail: View {
    #if os(iOS)
    @AppStorage(AppearanceColor.bubbleKey) private var bubble = AppearanceColor.automatic
    @AppStorage(MessageBubbleStyle.key) private var style = MessageBubbleStyle.standard
    #endif
    let mode: AppAppearance

    #if os(iOS)
    private static let thumbnailWidth: CGFloat = 62
    private static let thumbnailHeight: CGFloat = 112
    #else
    private static let thumbnailWidth: CGFloat = 90
    private static let thumbnailHeight: CGFloat = 64
    #endif

    var body: some View {
        switch mode {
        case .light:
            singleVariant(isDark: false)
        case .dark:
            singleVariant(isDark: true)
        case .system:
            systemThumbnail
        }
    }

    private func singleVariant(isDark: Bool) -> some View {
        desktopScene(isDark: isDark)
            .frame(width: Self.thumbnailWidth, height: Self.thumbnailHeight)
    }

    /// Split thumbnail showing light on the left, dark on the right.
    private var systemThumbnail: some View {
        HStack(spacing: 0) {
            desktopScene(isDark: false)
                .frame(width: Self.thumbnailWidth, height: Self.thumbnailHeight)
                .clipped()
                .frame(width: Self.thumbnailWidth / 2, alignment: .leading)
                .clipped()

            desktopScene(isDark: true)
                .frame(width: Self.thumbnailWidth, height: Self.thumbnailHeight)
                .clipped()
                .frame(width: Self.thumbnailWidth / 2, alignment: .trailing)
                .clipped()
        }
    }

    /// A miniature desktop with wallpaper gradient and two overlapping windows.
    private func desktopScene(isDark: Bool) -> some View {
        let wallpaper = isDark
            ? LinearGradient(
                colors: [
                    Color(red: 0.05, green: 0.10, blue: 0.30),
                    Color(red: 0.08, green: 0.15, blue: 0.40),
                    Color(red: 0.05, green: 0.12, blue: 0.35),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
              )
            : LinearGradient(
                colors: [
                    Color(red: 0.35, green: 0.55, blue: 0.90),
                    Color(red: 0.40, green: 0.60, blue: 0.95),
                    Color(red: 0.30, green: 0.50, blue: 0.85),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
              )

        #if os(iOS)
        return miniConversation(isDark: isDark)
        #else
        return ZStack {
            wallpaper

            miniWindow(isDark: isDark)
                .scaleEffect(0.85)
                .offset(x: -6, y: -4)

            miniWindow(isDark: isDark)
                .scaleEffect(0.85)
                .offset(x: 6, y: 4)
        }
        #endif
    }

    #if os(iOS)
    /// A conversation on a small phone.
    private func miniConversation(isDark: Bool) -> some View {
        let received = isDark ? Color(white: 0.22) : Color(white: 0.88)
        return VStack(spacing: 5) {
            Circle().fill(received).frame(width: 14, height: 14)
            Capsule().fill(received).frame(width: 26, height: 5)
            Spacer(minLength: 0)
            Capsule().fill(received).frame(width: 32, height: 10).frame(maxWidth: .infinity, alignment: .leading)
            Capsule().fill(style.previewOutgoingColor(bubble) ?? .clear).frame(width: 36, height: 10).frame(maxWidth: .infinity, alignment: .trailing)
            Capsule().fill(received).frame(width: 24, height: 10).frame(maxWidth: .infinity, alignment: .leading)
            Capsule().strokeBorder(received, lineWidth: 1).frame(height: 10).padding(.top, 3)
        }
        .padding(7)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(isDark ? Color.black : .white)
    }
    #endif

    /// A tiny window with a title bar containing traffic-light circles.
    private func miniWindow(isDark: Bool) -> some View {
        let background = isDark ? Color(white: 0.18) : Color(white: 0.96)

        return ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(background)

            HStack(spacing: 2) {
                Circle().fill(.red.opacity(0.85)).frame(width: 3.5, height: 3.5)
                Circle().fill(.yellow.opacity(0.85)).frame(width: 3.5, height: 3.5)
                Circle().fill(.green.opacity(0.85)).frame(width: 3.5, height: 3.5)
            }
            .padding(4)
        }
        .frame(width: 56, height: 40)
        .clipShape(.rect(cornerRadius: 4))
        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
    }
}

/// A tiny outgoing (right-aligned, accent-colored) bubble for the settings preview.
private struct MiniOutgoingBubble: View {
    let text: String
    let color: Color?

    var body: some View {
        HStack {
            Spacer()
            Text(text)
                .font(.system(size: 8))
                .foregroundStyle(color == nil ? Color.primary : .white)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(color ?? .clear, in: Capsule())
        }
    }
}

/// A tiny incoming (left-aligned) bubble for the settings preview.
private struct MiniIncomingBubble: View {
    let text: String
    let color: Color
    var whiteText = true

    var body: some View {
        HStack {
            Text(text)
                .font(.system(size: 8))
                .foregroundStyle(whiteText ? .white : .primary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(color, in: Capsule())
            Spacer()
        }
    }
}

#Preview {
    TabView {
        SettingsAppearanceTab()
            .tabItem { Label("Appearance", systemImage: "paintbrush") }
    }
    .frame(width: 480)
}


// MARK: - Shade Slider

extension SettingsAppearanceTab {
    /// One labelled slider with a reset that appears only once it is needed.
    @ViewBuilder
    fileprivate func shadeSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        standard: Double,
        accessibilityLabel: String,
        lowLabel: String = "Lighter",
        highLabel: String = "Darker"
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.body).foregroundStyle(.primary)
                Spacer()
                if value.wrappedValue != standard {
                    Button("Reset") { value.wrappedValue = standard }
                        .buttonStyle(.inlineLink)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Text(lowLabel)
                Slider(value: value, in: range)
                    .accessibilityLabel(accessibilityLabel)
                Text(highLabel)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Conversation Background Preview

extension MessageBubbleStyle {
    func previewOutgoingColor(_ choice: AppearanceColor) -> Color? {
        guard drawsBubble else { return nil }
        if isSenderColored { return Color(stableColorFor: "@me:example.org") }
        return choice.color ?? .accentColor
    }
}

/// A miniature conversation showing the chosen ground behind real bubbles and a
/// compose field.
///
/// A bare swatch would not answer the question the setting exists for. The
/// point of this ground is that the compose bar is a translucent material with
/// no edge of its own, so what matters is whether the field stays legible
/// against it — which only shows when both are on screen together.
private struct ConversationGroundPreview: View {
    @AppStorage(AppearanceColor.bubbleKey) private var bubble = AppearanceColor.automatic
    @AppStorage(MessageBubbleStyle.key) private var style = MessageBubbleStyle.standard
    let depth: Double
    let fieldDepth: Double
    let barShadow: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            MiniIncomingBubble(text: "Hello",
                               color: style.isSenderColored ? Color(stableColorFor: "@mina:example.org")
                                   : style.drawsBubble ? Color(PlatformColor.quaternaryLabel) : .clear,
                               whiteText: style.isSenderColored)
            HStack {
                Spacer()
                MiniOutgoingBubble(text: "Hi there", color: style.previewOutgoingColor(bubble))
            }

            // Stands in for the compose bar: the same translucent material over
            // the same ground, with the same hairline.
            RoundedRectangle(cornerRadius: AppearanceLayout.shared[.fieldRadius] / 2, style: .continuous)
                .fill(.regularMaterial)
                .background {
                    if fieldDepth > 0 {
                        ConversationGround(depth: fieldDepth)
                            .clipShape(RoundedRectangle(cornerRadius: AppearanceLayout.shared[.fieldRadius] / 2, style: .continuous))
                    }
                }
                #if os(macOS)
                .overlay(
                    RoundedRectangle(cornerRadius: AppearanceLayout.shared[.fieldRadius] / 2, style: .continuous)
                        .strokeBorder(.separator, lineWidth: 1)
                )
                #endif
                .shadow(
                    color: .black.opacity(barShadow),
                    radius: ConversationGround.BarShadow.radius / 2,
                    y: ConversationGround.BarShadow.yOffset / 2
                )
                .frame(height: 20)
                .overlay(alignment: .leading) {
                    Text("Message")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 8)
                }
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background { ConversationGround(depth: depth) }
        .clipShape(RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
                .strokeBorder(.separator.opacity(0.5), lineWidth: 1)
        )
        .animation(.easeOut(duration: 0.15), value: depth)
        .animation(.easeOut(duration: 0.15), value: fieldDepth)
        .animation(.easeOut(duration: 0.15), value: barShadow)
        .accessibilityHidden(true)
    }
}
