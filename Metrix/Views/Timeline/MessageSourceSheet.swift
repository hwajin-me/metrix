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

/// An event's JSON, for finding out why a message looks as it does.
struct MessageSource: Identifiable {
    let id = UUID()
    let text: String

    init(original: String, latestEdit: String?) {
        var text = Self.pretty(original)
        if let latestEdit { text += "\n\n// Latest edit\n" + Self.pretty(latestEdit) }
        self.text = text
    }

    /// The JSON indented with its keys in order, or as it came when it is not JSON.
    static func pretty(_ json: String) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
              let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return json }
        return String(decoding: data, as: UTF8.self)
    }
}

struct MessageSourceSheet: View {
    let source: MessageSource

    var body: some View {
        SheetStack(title: "Message Source", action: SheetAction(title: "Copy") { PlatformActions.copy(source.text) }) {
            ScrollView {
                Text(source.text)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
        }
        .sheetFrame(width: 600, height: 480)
    }
}
