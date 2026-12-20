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

    @AppStorage(MessageFontStyle.key) private var messageFont = MessageFontStyle.system
    @AppStorage(MessageTextScale.userDefaultsKey) private var textScale = Double(MessageTextScale.defaultScale)

    var body: some View {
        Form {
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
            } header: {
                Text("Appearance")
            } footer: {
                #if os(macOS)
                if interfaceStyle == .glass {
                    Text("Every window shows what is behind it. Reduce Transparency in System Settings turns this off.")
                }
                #endif
            }

            Section {
                AppIconPicker()
            } header: {
                Text("App Icon")
            } footer: {
                #if os(macOS)
                Text("Shown in the Dock while Metrix is open.")
                #endif
            }

            ProfilePictureSection()

            Section {
                ListSizePicker()
                Picker("Message Font", selection: $messageFont) {
                    ForEach(MessageFontStyle.allCases, id: \.self) { style in
                        Text(LocalizedStringKey(style.rawValue)).font(.system(.body, design: style.design)).tag(style)
                    }
                }
                .onChange(of: messageFont) {
                    MessageBubbleContent.invalidateParseCaches()
                    NotificationCenter.default.post(name: MessageTextScale.didChangeNotification, object: nil)
                }
                Text("Aa · 안녕하세요 · こんにちは")
                    .font(.system(size: MessageTextScale.baseFontSize, design: messageFont.design))
                    .fixedSize(horizontal: false, vertical: true)
                Stepper {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Message Text")
                        Text(Double(textScale), format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit().font(.callout).foregroundStyle(.secondary)
                    }
                } onIncrement: {
                    MessageTextScale.increase()
                } onDecrement: {
                    MessageTextScale.decrease()
                }
            } header: {
                Text("Size")
            } footer: {
                Text("List Size sets the pictures and the preview in the conversation list.")
            }

            BubbleAppearanceControls()

            Section {
                VStack(alignment: .leading, spacing: 12) {
                    // One preview for both sliders: the point of the pair is
                    // how the field reads against the page, which no amount of
                    // separate swatches would show.
                    ConversationGroundPreview(
                        depth: groundDepth,
                        fieldDepth: fieldDepth,
                        barShadow: barShadow
                    )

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
                .padding(.vertical, 4)
            } header: {
                Text("Conversation Background")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Appearance Option

/// A selectable mini-desktop thumbnail for one of the three appearance modes.
private struct AppearanceOption: View {
    let mode: AppAppearance
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                AppearanceThumbnail(mode: mode)
                    .clipShape(.rect(cornerRadius: 5))
                    .padding(2)
                    .overlay {
                        RoundedRectangle(cornerRadius: Radius.small, style: .continuous)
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
    }
}

// MARK: - Appearance Thumbnail

/// A miniature macOS desktop scene used as a thumbnail for appearance mode selection.
///
/// Light and dark modes render a single desktop with gradient wallpaper and two
/// overlapping mini windows. The "Auto" mode renders a split thumbnail: left half
/// light, right half dark.
private struct AppearanceThumbnail: View {
    let mode: AppAppearance

    private static let thumbnailWidth: CGFloat = 90
    private static let thumbnailHeight: CGFloat = 64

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

        return ZStack {
            wallpaper

            miniWindow(isDark: isDark)
                .scaleEffect(0.85)
                .offset(x: -6, y: -4)

            miniWindow(isDark: isDark)
                .scaleEffect(0.85)
                .offset(x: 6, y: 4)
        }
    }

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
    var color: Color = .accentColor

    var body: some View {
        HStack {
            Spacer()
            Text(text)
                .font(.system(size: 8))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(color, in: Capsule())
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
                Text(title)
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
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
    }
}

// MARK: - Conversation Background Preview

/// A miniature conversation showing the chosen ground behind real bubbles and a
/// compose field.
///
/// A bare swatch would not answer the question the setting exists for. The
/// point of this ground is that the compose bar is a translucent material with
/// no edge of its own, so what matters is whether the field stays legible
/// against it — which only shows when both are on screen together.
private struct ConversationGroundPreview: View {
    let depth: Double
    let fieldDepth: Double
    let barShadow: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            MiniIncomingBubble(text: "Bonjour", color: Color(PlatformColor.quaternaryLabel), whiteText: false)
            HStack {
                Spacer()
                MiniOutgoingBubble(text: "Salut")
            }

            // Stands in for the compose bar: the same translucent material over
            // the same ground, with the same hairline.
            RoundedRectangle(cornerRadius: Radius.small, style: .continuous)
                .fill(.regularMaterial)
                .background {
                    if fieldDepth > 0 {
                        ConversationGround(depth: fieldDepth)
                            .clipShape(RoundedRectangle(cornerRadius: Radius.small, style: .continuous))
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.small, style: .continuous)
                        .strokeBorder(.separator, lineWidth: 1)
                )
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
