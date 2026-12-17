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

/// How much room a conversation takes in the list.
enum ListSize: String, CaseIterable, Identifiable {
    case small, medium, large

    static let key = "appearance.listSize"
    static let standard = ListSize.medium

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        }
    }

    var avatarSize: CGFloat {
        switch self {
        case .small: 36
        case .medium: 50
        case .large: 60
        }
    }

    /// Lines of the last message.
    var previewLines: Int { self == .small ? 1 : 2 }

    var rowPadding: CGFloat {
        switch self {
        case .small: 1
        case .medium: 4
        case .large: 8
        }
    }
}

struct ListSizePicker: View {
    @AppStorage(ListSize.key) private var size = ListSize.standard

    var body: some View {
        Picker("List Size", systemImage: "textformat.size", selection: $size) {
            ForEach(ListSize.allCases) { Text($0.title).tag($0) }
        }
    }
}
