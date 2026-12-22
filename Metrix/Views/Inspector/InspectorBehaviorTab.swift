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

import RelayInterface
import SwiftUI

/// The Behavior tab of the timeline inspector, showing per-room overrides for
/// display preferences like GIF animation, media previews, URL previews, and
/// timeline event filtering.
struct InspectorBehaviorTab: View {
    let roomId: String

    @State private var overrides: RoomBehaviorOverrides = .init()
    @AppStorage("behavior.animateGIFs") private var globalAnimateGIFs = GIFAnimationMode.onHover
    @AppStorage(LinkPreviewSetting.key) private var globalShowURLPreviews = LinkPreviewSetting
        .standard
    @AppStorage("behavior.showMembershipEvents") private var globalShowMembershipEvents = true
    @AppStorage("behavior.showStateEvents") private var globalShowStateEvents = true

    @AppStorage(MediaPreviewMode.key) private var globalMediaPreviews = MediaPreviewMode.standard
    @Environment(\.matrixService) private var matrixService

    private let store = RoomBehaviorStore.shared

    var body: some View {
        Form {
            mediaSection
            timelineEventsSection
            resetSection
        }
        .formStyle(.grouped)
        .onAppear {
            overrides = store.overrides(for: roomId)
        }
        .onChange(of: overrides) { persist() }
    }

    // MARK: - Media

    private static let onOff = [(true, "On"), (false, "Off")]
    private static let shown = [(true, "Shown"), (false, "Hidden")]

    private var mediaSection: some View {
        Section("Media & Links") {
            OverridePicker(
                label: "Media Previews",
                icon: "photo",
                selection: $overrides.showMediaPreviews,
                standard: globalMediaPreviews.reveals(
                    isPrivate: matrixService.rooms.first { $0.id == roomId }?.isOneToOne == true),
                options: Self.shown
            )
            OverridePicker(
                label: "Animate GIFs",
                icon: "play.circle",
                selection: $overrides.animateGIFs,
                standard: (GIFAnimationMode.choices.contains(globalAnimateGIFs) ? globalAnimateGIFs : .always).rawValue,
                options: GIFAnimationMode.choices.map { ($0.rawValue, $0.label) }
            )
            OverridePicker(
                label: "Link Previews",
                icon: "link",
                selection: $overrides.showURLPreviews,
                standard: globalShowURLPreviews,
                options: Self.onOff
            )
        }
    }

    // MARK: - Timeline Events

    private var timelineEventsSection: some View {
        Section {
            OverridePicker(
                label: "Joins and Departures",
                icon: "person.badge.plus",
                selection: $overrides.showMembershipEvents,
                standard: globalShowMembershipEvents,
                options: Self.shown
            )
            OverridePicker(
                label: "Room State Changes",
                icon: "textformat.alt",
                selection: $overrides.showStateEvents,
                standard: globalShowStateEvents,
                options: Self.shown
            )
        } header: {
            Text("Timeline Events")
        } footer: {
            Text("What you choose here goes for this conversation only. Default follows the app\u{2019}s settings.")
        }
    }

    // MARK: - Reset

    @ViewBuilder
    private var resetSection: some View {
        if !overrides.isEmpty {
            Section {
                Button("Restore All Defaults", systemImage: "arrow.uturn.backward") {
                    overrides = RoomBehaviorOverrides()
                }
            }
        }
    }

    // MARK: - Persistence

    private func persist() {
        store.setOverrides(overrides, for: roomId)
    }
}

// MARK: - Override Picker

/// A choice for one room: its own value, or the one of the app's settings,
/// which the menu names.
private struct OverridePicker<Value: Hashable>: View {
    let label: LocalizedStringKey
    let icon: String
    @Binding var selection: Value?
    let standard: Value
    let options: [(value: Value, label: String)]

    var body: some View {
        Picker(selection: $selection) {
            Text("Default (\(options.first { $0.value == standard }?.label ?? ""))").tag(Value?.none)
            Divider()
            ForEach(options, id: \.value) { Text($0.label).tag(Optional($0.value)) }
        } label: {
            Label(label, systemImage: icon)
        }
        .pickerStyle(.menu)
    }
}

#Preview {
    InspectorBehaviorTab(roomId: "!design:matrix.org")
        .frame(width: 280, height: 600)
}
