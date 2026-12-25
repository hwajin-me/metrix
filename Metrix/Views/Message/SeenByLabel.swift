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


import RelayInterface
import SwiftUI

@Observable
final class ReaderProfiles {
    var byID: [String: RoomMemberDetails] = [:] {
        didSet {
            // Build once per membership refresh, shared by every row.
            mentionNames = MentionNames(byID: byID.compactMapValues { member in
                guard let name = member.displayName, !name.isEmpty else { return nil }
                return name
            })
        }
    }
    private(set) var mentionNames = MentionNames()

    func name(_ id: String) -> String {
        if let name = byID[id]?.displayName, !name.isEmpty { return name }
        return id.hasPrefix("@") ? (id.dropFirst().split(separator: ":").first.map(String.init) ?? id) : id
    }

    func avatar(_ id: String, size: CGFloat) -> some View {
        AvatarView(name: name(id), mxcURL: byID[id]?.avatarURL, size: size, colorID: id)
    }
}

struct SeenByLabel: View {
    let userIds: [String]
    let profiles: ReaderProfiles
    let show: () -> Void

    var body: some View {
        Button(action: show) {
            HStack(spacing: -3) {
                ForEach(userIds.prefix(3), id: \.self) { id in
                    profiles.avatar(id, size: UIArea.message.size(17))
                        .overlay(Circle().stroke(.background, lineWidth: 1))
                }
                if userIds.count > 3 {
                    Image(systemName: "ellipsis")
                        .font(.system(size: UIArea.message.size(11), weight: .semibold))
                        .foregroundStyle(.secondary).padding(.leading, UIArea.message.gap(7))
                }
            }
            .frame(minWidth: 32, minHeight: 24)
            .padding(.horizontal, UIArea.message.gap(5))
            // Taller to a finger than it looks.
            .contentShape(Rectangle().inset(by: -10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Read by")
        .accessibilityValue(userIds.prefix(3).map { profiles.name($0) }.joined(separator: ", ")
                            + (userIds.count > 3 ? "…" : ""))
    }
}

struct ReaderList: View {
    let ids: [String]
    let profiles: ReaderProfiles
    var openProfile: ((String) -> Void)?

    var body: some View {
        SheetStack(title: "Read By", message: "^[\(ids.count) person](inflect: true)", cancelTitle: "Done") {
            List(ids, id: \.self) { id in
                if let openProfile {
                    Button { openProfile(id) } label: {
                        HStack {
                            reader(id)
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens the reader’s profile")
                } else {
                    reader(id)
                }
            }
            .listStyle(.inset)
            .overlay {
                if ids.isEmpty {
                    ContentUnavailableView("No Read Receipts", systemImage: "person.2")
                }
            }
        }
        #if os(macOS)
        .sheetFrame(width: 400, height: 440)
        #else
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(.thickMaterial)
        #endif
    }

    private func reader(_ id: String) -> some View {
        HStack(spacing: UIArea.message.gap(12)) {
            profiles.avatar(id, size: UIArea.message.size(36))
            VStack(alignment: .leading, spacing: UIArea.message.gap(3)) {
                Text(profiles.name(id)).font(.body.weight(.medium))
                Text(id).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, UIArea.message.gap(4))
        .frame(minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
