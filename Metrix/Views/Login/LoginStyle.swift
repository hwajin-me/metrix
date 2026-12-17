// LoginStyle.swift
// Metrix
//
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

/// What sits behind the sign-in pages: soft colour for their glass to bend.
struct LoginBackdrop: View {
    var body: some View {
        MeshGradient(
            width: 3, height: 3,
            points: [
                [0, 0], [0.5, 0], [1, 0],
                [0, 0.5], [0.6, 0.4], [1, 0.5],
                [0, 1], [0.5, 1], [1, 1],
            ],
            colors: [
                .indigo.opacity(0.55), .blue.opacity(0.35), .teal.opacity(0.35),
                .purple.opacity(0.40), .accentColor.opacity(0.30), .cyan.opacity(0.30),
                .pink.opacity(0.30), .indigo.opacity(0.35), .blue.opacity(0.50),
            ]
        )
        #if os(iOS)
        // A glow at the top of a plain page.
        .mask { LinearGradient(colors: [.black.opacity(0.7), .clear], startPoint: .top, endPoint: .init(x: 0.5, y: 0.6)) }
        #endif
        .background(.background)
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

extension View {
    /// The pane of glass a sign-in page's content rests on.
    func loginCard(maxWidth: CGFloat = 400) -> some View {
        #if os(iOS)
        // The page itself: a pane on a phone is a window in a window.
        frame(maxWidth: max(maxWidth, 420))
            .padding(.horizontal, 24)
        #else
        frame(maxWidth: maxWidth)
            .padding(28)
            .glassEffect(.regular, in: .rect(cornerRadius: 32))
            .padding()
        #endif
    }

    /// A text field of a sign-in page.
    func loginField() -> some View {
        textFieldStyle(.plain)
            .padding(.horizontal, 14)
            #if os(iOS)
            .padding(.vertical, 14)
            .background(.background.secondary.opacity(0.8), in: .rect(cornerRadius: 14, style: .continuous))
            #else
            .padding(.vertical, 10)
            .background(.fill.tertiary, in: .rect(cornerRadius: 12))
            #endif
    }

    /// The one button of a sign-in page that moves on.
    func loginPrimaryButton() -> some View {
        buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
    }

    /// Any other button of a sign-in page.
    func loginSecondaryButton() -> some View {
        buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
    }
}
