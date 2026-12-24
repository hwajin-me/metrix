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

/// Per-room behavior overrides stored locally in UserDefaults.
///
/// Each field is optional. When `nil`, the corresponding global setting from
/// `@AppStorage` is used. When set, the per-room value takes precedence.
struct RoomBehaviorOverrides: Codable, Equatable {
    /// Override for GIF animation behavior. `nil` uses the global default.
    var animateGIFs: String?

    /// Override for animated WebP behavior. `nil` uses the app-wide choice.
    var animateWebP: String?

    /// Override for showing media previews. `nil` uses the global default.
    var showMediaPreviews: Bool?

    /// Override for showing URL link previews. `nil` uses the global default.
    var showURLPreviews: Bool?

    /// Override for showing join/part membership events. `nil` uses the global default.
    var showMembershipEvents: Bool?

    /// Override for showing room state change events. `nil` uses the global default.
    var showStateEvents: Bool?

    /// Whether all overrides are nil (i.e. the room uses all global defaults).
    var isEmpty: Bool {
        animateGIFs == nil
            && animateWebP == nil
            && showMediaPreviews == nil
            && showURLPreviews == nil
            && showMembershipEvents == nil
            && showStateEvents == nil
    }
}

enum AnimatedImageFormat: Equatable {
    case gif, webP

    static func identify(mimeType: String?, filename: String, data: Data? = nil) -> Self? {
        if let data, data.count >= 6 {
            if data.starts(with: Array("GIF87a".utf8)) || data.starts(with: Array("GIF89a".utf8)) { return .gif }
            if data.count >= 12, data.starts(with: Array("RIFF".utf8)),
               data.dropFirst(8).prefix(4).elementsEqual("WEBP".utf8) { return .webP }
        }
        let mime = mimeType?.split(separator: ";", maxSplits: 1).first.map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        if mime == "image/gif" || ext == "gif" { return .gif }
        if mime == "image/webp" || ext == "webp" { return .webP }
        return nil
    }
}

/// Manages per-room behavior overrides, persisted as JSON in UserDefaults.
///
/// Use the shared ``RoomBehaviorStore/shared`` instance. Access per-room
/// overrides via ``overrides(for:)`` and persist changes via ``setOverrides(_:for:)``.
@Observable
final class RoomBehaviorStore {
    static let shared = RoomBehaviorStore()

    static let storageKey = "roomBehaviorOverrides"
    private var cache: [String: RoomBehaviorOverrides] = [:]

    private init() {
        load()
    }

    /// Returns the behavior overrides for a room, or an empty set if none exist.
    func overrides(for roomId: String) -> RoomBehaviorOverrides {
        cache[roomId] ?? RoomBehaviorOverrides()
    }

    /// Saves behavior overrides for a room. Removes the entry if all values are nil.
    func setOverrides(_ overrides: RoomBehaviorOverrides, for roomId: String) {
        if overrides.isEmpty {
            cache.removeValue(forKey: roomId)
        } else {
            cache[roomId] = overrides
        }
        save()
    }

    /// Forgets every room's overrides. Called at sign-out: the room IDs
    /// they are keyed by belong to the account that is leaving.
    func removeAll() {
        cache = [:]
        UserDefaults.standard.removeObject(forKey: Self.storageKey)
        OverlayAccountData.removeAll()
    }

    /// Takes up what another device's settings left in UserDefaults.
    func reload() { load() }

    // MARK: - Persistence

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([String: RoomBehaviorOverrides].self, from: data)
        else { return }
        cache = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}

// MARK: - Environment Key

/// An environment key that passes a per-room GIF animation override to child views.
/// When `nil`, the child view uses its own `@AppStorage` global default.
private struct GIFAnimationOverrideKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

private struct WebPAnimationOverrideKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    /// A per-room override for GIF animation mode.
    /// When set, ``ImageMessageView`` uses this value instead of the global `@AppStorage` default.
    var gifAnimationOverride: String? {
        get { self[GIFAnimationOverrideKey.self] }
        set { self[GIFAnimationOverrideKey.self] = newValue }
    }

    var webPAnimationOverride: String? {
        get { self[WebPAnimationOverrideKey.self] }
        set { self[WebPAnimationOverrideKey.self] = newValue }
    }
}

/// Inline playback shares four slots across windows. Only visible, playing
/// rows participate. Removing a row admits the next waiting one in order.
@MainActor @Observable
final class InlinePlayback {
    static let shared = InlinePlayback()
    private var order: [UUID] = []

    func request(_ id: UUID, active: Bool) {
        if active {
            if !order.contains(id) { order.append(id) }
        } else if let index = order.firstIndex(of: id) {
            order.remove(at: index)
        }
    }

    func permits(_ id: UUID) -> Bool { order.prefix(4).contains(id) }
}
