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

extension View {
    /// Show the result in place without moving text or changing the row height.
    func messageHighlight(_ active: Bool) -> some View {
        modifier(MessageHighlight(active: active))
    }
}

/// The message a jump landed on: a tinted card whose edge glows once as it
/// arrives, then fades, so the eye finds it without the row moving.
private struct MessageHighlight: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var glow = false

    func body(content: Content) -> some View {
        content
            .overlay {
                let shape = RoundedRectangle(cornerRadius: Radius.large, style: .continuous)
                shape
                    .strokeBorder(.white.opacity(glow ? 0.92 : 0.68), lineWidth: 1)
                    .padding(-2)
                    .background {
                        shape.stroke(.tint.opacity(glow ? 0.66 : 0.34), lineWidth: 3)
                            .blur(radius: glow ? 4 : 2)
                    }
                    .opacity(active ? 1 : 0)
                    .scaleEffect(glow ? 1.015 : 1)
                    .animation(reduceMotion ? nil : .easeOut(duration: active ? 0.18 : 0.45), value: active)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .task(id: active) {
                guard active, !reduceMotion else { glow = false; return }
                withAnimation(.easeOut(duration: 0.22)) { glow = true }
                do { try await Task.sleep(for: .milliseconds(420)) } catch { return }
                withAnimation(.easeInOut(duration: 0.5)) { glow = false }
            }
    }
}
