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

/// The initial welcome page that introduces Relay and Matrix to new users.
///
/// Presents the product mark, what Matrix is in three short points, and two
/// calls to action: one for new users to pick a server, and one for existing
/// users to sign in directly. The demo and the rarer ways in sit below them.
struct WelcomePage: View {
    @Binding var step: LoginStep

    var body: some View {
        VStack(spacing: UIArea.pages.gap(28)) {
            Spacer(minLength: 0)
            WelcomeHero()
            WelcomeHighlights()
            #if os(iOS)
            Spacer(minLength: 0)
            WelcomeActions(step: $step)
            #else
            // Together in a tall window, not at its foot.
            WelcomeActions(step: $step)
                .padding(.top, UIArea.pages.gap(12))
            Spacer(minLength: 0)
            #endif
        }
        .loginColumn(maxWidth: Self.columnWidth)
        .scrollableLoginPage()
    }

    #if os(iOS)
    private static let columnWidth: CGFloat = 420
    #else
    private static let columnWidth: CGFloat = 620
    #endif
}

// MARK: - Sections

/// The product mark and title.
private struct WelcomeHero: View {
    var body: some View {
        VStack(spacing: UIArea.pages.gap(14)) {
            // Hidden from VoiceOver because the title beneath it says the
            // same thing.
            Image(.welcomeEnvelope)
                .resizable()
                .scaledToFit()
                .frame(width: 132)
                .accessibilityHidden(true)

            VStack(spacing: UIArea.pages.gap(6)) {
                Text("Welcome to Metrix")
                    .font(.largeTitle)
                    .bold()
                Text("Matrix, natively on your \(PlatformActions.deviceName).")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// What Matrix is, in three everyday sentences: side by side where there is
/// room for them.
private struct WelcomeHighlights: View {
    var body: some View {
        #if os(iOS)
        VStack(alignment: .leading, spacing: UIArea.pages.gap(18)) { highlights }
        #else
        HStack(alignment: .top, spacing: UIArea.pages.gap(20)) { highlights }
        #endif
    }

    @ViewBuilder private var highlights: some View {
        WelcomeHighlight(
            symbol: "globe", title: "One open network",
            detail: "Like email: pick a provider and message anyone, on any other."
        )
        WelcomeHighlight(
            symbol: "lock.fill", title: "Private by design",
            detail: "Encrypted conversations only you and the people in them can read."
        )
        WelcomeHighlight(
            symbol: "square.stack.3d.up.fill", title: "Everything in one place",
            detail: "Chats, communities and bridged apps, sorted into Spaces."
        )
    }
}

private struct WelcomeHighlight: View {
    let symbol: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        #if os(iOS)
        HStack(alignment: .top, spacing: UIArea.pages.gap(14)) {
            icon.frame(width: UIArea.pages.size(34))
            VStack(alignment: .leading, spacing: 2) { text }
        }
        .accessibilityElement(children: .combine)
        #else
        VStack(spacing: UIArea.pages.gap(8)) {
            icon.frame(height: UIArea.pages.size(26))
            VStack(spacing: UIArea.pages.gap(3)) { text }
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        #endif
    }

    private var icon: some View {
        Image(systemName: symbol)
            .font(.title2)
            .foregroundStyle(.tint)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var text: some View {
        Text(title).font(.headline)
        Text(detail)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The two ways on, and the less common ones beneath them.
private struct WelcomeActions: View {
    @Binding var step: LoginStep

    var body: some View {
        VStack(spacing: UIArea.pages.gap(18)) {
            VStack(spacing: UIArea.pages.gap(12)) {
                Button { step = .pickServer } label: {
                    Text("Get Started").frame(maxWidth: .infinity)
                }
                .loginPrimaryButton()

                Button { step = .signIn } label: {
                    Text("I Already Have an Account").frame(maxWidth: .infinity)
                }
                .loginSecondaryButton()
            }
            .frame(maxWidth: 320)

            MoreWaysInButtons()
        }
    }
}

// MARK: - Preview

#Preview {
    WelcomePage(step: .constant(.welcome))
        .frame(width: 700, height: 580)
}
