// Copyright 2026 Denis Florent Media Group SRL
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
import ImageIO
import enum RelayKit.ConversationPreferences

/// The surface the conversation sits on.
///
/// Two system colours composited rather than one hex value: `windowBackgroundColor`
/// is white in light mode, `underPageBackgroundColor` sits near 60% brightness,
/// and mixing them gives every shade between. Because both are system colours the
/// result inverts correctly in dark mode, which a grey tuned by eye in light mode
/// would not — it would need a second value, and both would drift the next time
/// macOS changes its palette.
struct ConversationGround: View {
    /// How much of the darker ground is mixed in, from ``Depth/range``.
    let depth: Double

    @Environment(\.usesGlassTheme) private var usesGlass

    var body: some View {
        ZStack {
            if usesGlass {
                // Under Liquid Glass the page cannot be opaque, or the glass
                // behind it disappears.
                Color(PlatformColor.underPageBackground).opacity(depth * Self.glassTintScale)
            } else {
                Color(PlatformColor.windowBackground)
                Color(PlatformColor.underPageBackground).opacity(depth)
            }
        }
    }

    /// Maps the depth range onto a tint that leaves the glass visible, 0…0.24.
    static let glassTintScale = 0.4

    /// The stored setting behind ``ConversationGround``.
    enum Depth {
        /// The `@AppStorage` key. Shared so the Appearance tab and the timeline
        /// cannot drift onto different defaults.
        static let key = "appearance.conversationGroundDepth"

        /// Plain white reads as no ground at all: the compose bar is a
        /// translucent material, and over white it has no visible edge. This
        /// lands around 86% brightness — clearly a surface the bubbles rest on,
        /// without competing with them.
        #if os(iOS)
        /// The iPhone's conversation is on the system's own background, as in
        /// Messages.
        static let standard = 0.0
        #else
        static let standard = 0.35
        #endif

        /// Zero is offered deliberately: it restores the white background this
        /// replaced, for anyone who preferred it. The top is short of the full
        /// darker ground, which is too heavy behind a page of text.
        static let range: ClosedRange<Double> = 0...0.6
    }

    /// The same setting for the compose field, stored separately.
    ///
    /// Two controls rather than one because they answer different questions.
    /// The conversation ground decides how far the page sits from the bubbles;
    /// this decides how far the field sits from the page. Tie them together and
    /// moving either one keeps their difference constant, which is the one
    /// thing the pair is for.
    enum FieldDepth {
        static let key = "appearance.composeFieldGroundDepth"

        /// Zero leaves the glass material untouched — the look this shipped
        /// with. Above it the tint takes over progressively, which is what a
        /// user reaches for when the translucent field disappears into
        /// whatever is behind it.
        static let standard = 0.0

        static let range: ClosedRange<Double> = 0...0.6
    }

    /// The shadow cast by the whole bottom bar — the message field and the
    /// buttons beside it together.
    ///
    /// A shade difference alone stops separating the bar from the page once
    /// someone picks a page shade close to it, and a shadow separates by depth
    /// instead, which does not depend on the two colours. Only the opacity is
    /// exposed: radius and offset that move with it produce a shadow that
    /// changes character rather than strength.
    enum BarShadow {
        static let key = "appearance.composeBarShadowOpacity"

        /// Subtle but present. The bar had no shadow at all, and a control
        /// that starts at zero looks broken until the first drag.
        #if os(iOS)
        static let standard = 0.0
        #else
        static let standard = 0.15
        #endif

        /// The top is deliberately short of anything heavy: this is a bar
        /// resting on a page, not a sheet floating over one.
        static let range: ClosedRange<Double> = 0...0.5

        /// Fixed alongside the opacity so one slider stays meaningful.
        static let radius: CGFloat = 8
        static let yOffset: CGFloat = 2
    }
}

#Preview {
    VStack(spacing: 0) {
        ForEach([0.0, 0.2, 0.35, 0.5, 0.6], id: \.self) { depth in
            ConversationGround(depth: depth)
                .frame(height: 44)
                .overlay(Text(depth, format: .number).font(.caption))
        }
    }
    .frame(width: 220)
}

enum RoomBackdropColor: String, CaseIterable {
    case ocean = "Ocean", violet = "Violet", berry = "Berry", rust = "Rust"
    case forest = "Forest", teal = "Teal", slate = "Slate"

    var color: Color {
        switch self {
        case .ocean: .blue
        case .violet: .purple
        case .berry: .pink
        case .rust: .orange
        case .forest: .green
        case .teal: .teal
        case .slate: .gray
        }
    }
}

struct RoomBackdrop: View {
    let key: String
    @AppStorage private var background: String
    @AppStorage private var visible: Bool
    @AppStorage private var photoVersion: String
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var image: CGImage?

    init(key: String) {
        self.key = key
        _background = AppStorage(wrappedValue: "", key + ".background")
        _visible = AppStorage(wrappedValue: true, key + ".visible")
        _photoVersion = AppStorage(wrappedValue: "", key + ".photo")
    }

    var body: some View {
        let version = visible && background == "photo" ? photoVersion : ""
        ZStack {
            if visible, let color = RoomBackdropColor(rawValue: background)?.color {
                color.opacity(contrast == .increased ? 0.08 : 0.2)
            }
            if !version.isEmpty, let image {
                GeometryReader { size in
                    Image(decorative: image, scale: 1)
                        .resizable().scaledToFill()
                        .frame(width: size.size.width, height: size.size.height)
                        .clipped().opacity(contrast == .increased ? 0.1 : 0.34)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: version) {
            image = nil
            guard !version.isEmpty else { return }
            let loaded = await Self.load(ConversationPreferences.photoURL(key: key))
            if !Task.isCancelled { image = loaded }
        }
    }

    @concurrent private static func load(_ url: URL) async -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}
