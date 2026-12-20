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
        background {
            RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
                .fill(.tint.opacity(active ? 0.18 : 0))
                .animation(.easeOut(duration: active ? 0.12 : 0.32), value: active)
                .allowsHitTesting(false)
        }
    }
}
