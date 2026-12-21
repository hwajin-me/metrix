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
            .background {
                let shape = RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
                shape
                    .fill(.tint.opacity(active ? (glow ? 0.24 : 0.14) : 0))
                    .overlay {
                        shape.strokeBorder(.tint.opacity(active ? (glow ? 0.7 : 0.35) : 0), lineWidth: glow ? 2 : 1)
                    }
                    .animation(.easeOut(duration: active ? 0.18 : 0.6), value: active)
                    .allowsHitTesting(false)
            }
            .task(id: active) {
                guard active, !reduceMotion else { glow = false; return }
                withAnimation(.easeOut(duration: 0.22)) { glow = true }
                try? await Task.sleep(for: .milliseconds(420))
                withAnimation(.easeInOut(duration: 0.5)) { glow = false }
            }
    }
}
