// LoginStyle.swift
// Metrix
//
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

/// What sits behind the sign-in pages: the window itself on the Mac, where
/// glass belongs to the controls, and a glow at the top of a plain page on
/// the iPhone.
struct LoginBackdrop: View {
    var body: some View {
        Group {
            #if os(iOS)
            LinearGradient(
                colors: [.accentColor.opacity(0.22), .clear],
                startPoint: .top, endPoint: .init(x: 0.5, y: 0.6)
            )
            .background(.background)
            #else
            Rectangle().fill(GlassAdaptiveFill(solid: Color(PlatformColor.windowBackground), glass: .clear))
            #endif
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

extension View {
    /// Center short pages, but let the entire form scroll on small screens
    /// and when Dynamic Type or the keyboard uses the available height.
    func scrollableLoginPage() -> some View {
        GeometryReader { proxy in
            ScrollView {
                self.frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
        }
    }

    /// The column a sign-in page's content is set in.
    func loginColumn(maxWidth: CGFloat = 400) -> some View {
        frame(maxWidth: maxWidth)
            .padding(.horizontal, UIArea.pages.gap(24))
            .padding(.vertical, UIArea.pages.gap(16))
            .frame(maxWidth: .infinity)
    }

    /// A text field of a sign-in page.
    func loginField() -> some View {
        textFieldStyle(.plain)
            .padding(.horizontal, UIArea.pages.gap(14))
            #if os(iOS)
            .padding(.vertical, UIArea.pages.gap(14))
            .background(.background.secondary.opacity(0.8), in: .rect(cornerRadius: Radius.medium, style: .continuous))
            #else
            .padding(.vertical, UIArea.pages.gap(10))
            .background(.fill.tertiary, in: .rect(cornerRadius: Radius.medium, style: .continuous))
            #endif
    }

    /// The one button of a sign-in page that moves on.
    func loginPrimaryButton() -> some View {
        buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
    }

    /// Any other button of a sign-in page.
    func loginSecondaryButton() -> some View {
        buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
    }
}
