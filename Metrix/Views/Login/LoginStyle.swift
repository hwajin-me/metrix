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
        .background(.background)
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

extension View {
    /// The pane of glass a sign-in page's content rests on.
    func loginCard(maxWidth: CGFloat = 400) -> some View {
        frame(maxWidth: maxWidth)
            .padding(28)
            .glassEffect(.regular, in: .rect(cornerRadius: 32))
            .padding()
    }

    /// A text field of a sign-in page.
    func loginField() -> some View {
        textFieldStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.fill.tertiary, in: .rect(cornerRadius: 12))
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
