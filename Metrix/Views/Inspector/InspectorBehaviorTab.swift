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
import enum RelayKit.ConversationPreferences
import PhotosUI
import ImageIO
import SwiftUI

/// The Behavior tab of the timeline inspector, showing per-room overrides for
/// display preferences like GIF animation, media previews, URL previews, and
/// timeline event filtering.
struct InspectorBehaviorTab: View {
    let roomId: String

    @State private var overrides: RoomBehaviorOverrides = .init()
    @AppStorage("behavior.animateGIFs") private var globalAnimateGIFs = GIFAnimationMode.onHover
    @AppStorage("behavior.animateWebP") private var globalAnimateWebP = GIFAnimationMode.always
    @AppStorage(LinkPreviewSetting.key) private var globalShowURLPreviews = LinkPreviewSetting
        .standard
    @AppStorage("behavior.showMembershipEvents") private var globalShowMembershipEvents = true
    @AppStorage("behavior.showStateEvents") private var globalShowStateEvents = true

    @AppStorage(MediaPreviewMode.key) private var globalMediaPreviews = MediaPreviewMode.standard
    @Environment(\.matrixService) private var matrixService

    private let store = RoomBehaviorStore.shared

    var body: some View {
        Form {
            if let owner = matrixService.userId() {
                let key = ConversationPreferences.key(account: owner, room: roomId)
                if let room = matrixService.rooms.first(where: { $0.id == roomId && $0.membership == .joined }) {
                    Section { ConversationIconButton(room: room, owner: owner) }
                }
                RoomPersonalization(key: key, owner: owner).id(key)
            }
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
                label: "Animate WebP",
                icon: "play.rectangle",
                selection: $overrides.animateWebP,
                standard: (GIFAnimationMode.choices.contains(globalAnimateWebP) ? globalAnimateWebP : .always).rawValue,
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
                Button("Restore Media & Timeline Defaults", systemImage: "arrow.uturn.backward") {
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

private struct RoomPersonalization: View {
    let key: String
    let owner: String
    @Environment(\.matrixService) private var service
    @AppStorage("safety.sendReadReceipts") private var globalReceipts = true
    @AppStorage private var receipts: String
    @AppStorage private var background: String
    @AppStorage private var visible: Bool
    @AppStorage private var photoVersion: String
    @State private var picked: PhotosPickerItem?
    @State private var failed = false

    init(key: String, owner: String) {
        self.key = key
        self.owner = owner
        _receipts = AppStorage(wrappedValue: "default", key + ".receipts")
        _background = AppStorage(wrappedValue: "", key + ".background")
        _visible = AppStorage(wrappedValue: true, key + ".visible")
        _photoVersion = AppStorage(wrappedValue: "", key + ".photo")
    }

    var body: some View {
        Section {
            Picker("Send Read Receipts", selection: $receipts) {
                Text(globalReceipts ? "Default (On)" : "Default (Off)").tag("default")
                Text("On").tag("on")
                Text("Off").tag("off")
            }
        } footer: {
            Text("Applies to this conversation on this device, including Mark as Read from notifications.")
        }
        Section {
            Toggle("Show Custom Background", isOn: $visible)
            Picker("Background", selection: $background) {
                Text("Default").tag("")
                ForEach(AppearanceColor.allCases.filter { $0 != .automatic }, id: \.self) { color in
                    Text(LocalizedStringKey(color.rawValue)).tag(color.rawValue)
                }
                if !photoVersion.isEmpty { Text("Photo").tag("photo") }
            }
            .disabled(!visible)
            PhotosPicker(selection: $picked, matching: .images) {
                Label("Choose Photo", systemImage: "photo")
            }
            .disabled(picked != nil)
            if picked != nil { ProgressView("Preparing Photo…") }
            if !photoVersion.isEmpty {
                Button("Remove Photo", role: .destructive) {
                    do {
                        let url = ConversationPreferences.photoURL(key: key)
                        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                        if background == "photo" { background = "" }
                        photoVersion = ""
                    } catch { failed = true }
                }
                .disabled(picked != nil)
            }
        } header: { Text("Conversation Background") } footer: {
            Text("Only visible on this device. Signing out removes this conversation’s settings and photo.")
        }
        .task(id: picked) {
            guard let item = picked else { return }
            defer { if picked == item { picked = nil } }
            do {
                guard let data = try await item.loadTransferable(type: Data.self),
                      let jpeg = await Self.thumbnail(data) else { throw CocoaError(.fileReadCorruptFile) }
                guard !Task.isCancelled, service.userId() == owner else { return }
                let url = ConversationPreferences.photoURL(key: key)
                var folder = url.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try folder.setResourceValues(values)
                try jpeg.write(to: url, options: .atomic)
                photoVersion = UUID().uuidString
                background = "photo"
                visible = true
            } catch { if !Task.isCancelled { failed = true } }
        }
        .alert("Couldn’t Update Background", isPresented: $failed) { Button("OK") {} }
    }

    @concurrent private static func thumbnail(_ data: Data) async -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600
        ]
        let result = NSMutableData()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let target = CGImageDestinationCreateWithData(result, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, nil)
        return CGImageDestinationFinalize(target) ? result as Data : nil
    }
}
