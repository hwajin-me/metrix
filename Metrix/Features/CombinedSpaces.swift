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
import RelayKit
import SwiftUI

/// Spaces shown together, such as the ones bridges make for SMS, RCS, MMS
/// and LMS: their conversations in one list, and one person's conversations
/// in them as one.
///
/// Chosen under All Messages in the Spaces menu. Each conversation keeps its
/// own room; a reply goes to the one that heard from the person last.
@Observable
@MainActor
final class CombinedSpaces {
    static let shared = CombinedSpaces()
    /// What the space selection holds while the combined spaces are shown.
    static let selectionID = "metrix.combinedSpaces"

    /// The signed-in account, whose choice this is.
    var account: String? {
        didSet {
            if account != oldValue {
                knownSpaces = [:]
                pending = pending.filter { $0.key == account }
                load()
            }
        }
    }
    private(set) var spaceIDs: Set<String> = []
    private var knownSpaces: [String: Set<String>] = [:]
    private var pending: [String: (ids: [String], time: Double)] = [:]

    func updateSpaces(_ spaces: [RoomSummary], account: String) {
        // An empty list may still be loading; keep the current choice.
        guard !spaces.isEmpty else {
            knownSpaces[account] = nil
            return
        }
        knownSpaces = [account: Set(spaces.map(\.id))]
        let deferred = pending[account] ?? storedPending(account)
        if let deferred { adopt(deferred.ids, chosenAt: deferred.time, account: account, replaying: true) }
    }

    var isConfigured: Bool { !spaceIDs.isEmpty }

    static func key(_ account: String) -> String { "combinedSpaces." + account }
    /// When the choice was made, so the newest wins between devices.
    private static func timeKey(_ account: String) -> String { "combinedSpaces.at." + account }
    /// Room IDs a choice may hold, at most.
    static let mostSpaces = 200

    private static func pendingKey(_ account: String) -> String { "combinedSpaces.pending." + account }

    private func storedPending(_ account: String) -> (ids: [String], time: Double)? {
        guard let value = UserDefaults.standard.dictionary(forKey: Self.pendingKey(account)),
              let ids = value["ids"] as? [String], let time = value["time"] as? Double else { return nil }
        return (ids, time)
    }

    private func savePending(_ value: (ids: [String], time: Double)?, account: String) {
        pending[account] = value
        if let value {
            UserDefaults.standard.set(["ids": value.ids, "time": value.time], forKey: Self.pendingKey(account))
        } else {
            UserDefaults.standard.removeObject(forKey: Self.pendingKey(account))
        }
    }

    private func load() {
        spaceIDs = Set(account.flatMap { UserDefaults.standard.stringArray(forKey: Self.key($0)) } ?? [])
    }

    /// Reads the choice again, after another device changed it.
    func reload() { load() }

    func set(_ ids: Set<String>) {
        let kept = Array(ids.sorted().prefix(Self.mostSpaces))
        spaceIDs = Set(kept)
        guard let account else { return }
        // After the last choice even when this clock is behind another
        // device's, so the newest choice is the one made last.
        let time = max(Date.now.timeIntervalSince1970, max(choiceTime(account: account), (pending[account] ?? storedPending(account))?.time ?? 0) + 0.001)
        savePending(nil, account: account)
        UserDefaults.standard.set(kept, forKey: Self.key(account))
        UserDefaults.standard.set(time, forKey: Self.timeKey(account))
    }

    /// When the account's choice was made, without reading the choice.
    func choiceTime(account: String) -> Double {
        UserDefaults.standard.double(forKey: Self.timeKey(account))
    }

    /// The account's choice and when it was made, if it was.
    func choice(account: String) -> (ids: [String], time: Double)? {
        let defaults = UserDefaults.standard
        let time = choiceTime(account: account)
        guard time > 0, let ids = defaults.stringArray(forKey: Self.key(account)) else { return nil }
        return (ids, time)
    }

    /// Takes another device's choice when it was made after this one's.
    func adopt(_ ids: [String], chosenAt time: Double, account: String, replaying: Bool = false) {
        let deferred = pending[account] ?? storedPending(account)
        let ownTime = max(choiceTime(account: account), deferred?.time ?? 0)
        let ownIDs = deferred?.time == ownTime ? deferred!.ids :
            (UserDefaults.standard.stringArray(forKey: Self.key(account)) ?? [])
        let sorted = Array(Set(ids)).sorted()
        // Compare complete choices, even while only some spaces have loaded.
        let isNewer = time > ownTime || (time == ownTime &&
            (sorted.lexicographicallyPrecedes(ownIDs.sorted()) || (replaying && sorted == ownIDs.sorted())))
        guard time.isFinite, isNewer,
              time <= Date.now.timeIntervalSince1970 + ActivityEntry.leeway, ids.count <= Self.mostSpaces,
              ids.allSatisfy({ $0.hasPrefix("!") && $0.utf8.count <= ActivityEntry.longestName }) else { return }
        guard let known = knownSpaces[account] else {
            savePending((sorted, time), account: account)
            return
        }
        let valid = sorted.filter { known.contains($0) }
        // Spaces not loaded yet: the whole choice is tried again as more load.
        savePending(valid.count < sorted.count ? (sorted, time) : nil, account: account)
        guard sorted.isEmpty || !valid.isEmpty else { return }
        let defaults = UserDefaults.standard
        defaults.set(valid, forKey: Self.key(account))
        defaults.set(time, forKey: Self.timeKey(account))
        if account == self.account { load() }
    }

    func includes(_ room: RoomSummary) -> Bool {
        !room.parentSpaceIds.isDisjoint(with: spaceIDs)
    }

    /// The name the selection shows: the spaces' own, when there are few.
    func title(spaces: [RoomSummary]) -> String {
        let names = spaces.filter { spaceIDs.contains($0.id) }.map(\.name)
        guard !names.isEmpty, names.count <= 3 else { return String(localized: "Combined Messages") }
        return names.formatted(.list(type: .and, width: .narrow))
    }

    /// The space a room is in, of the combined ones: what a message says it
    /// came through.
    func source(of room: RoomSummary, spaces: [RoomSummary]) -> RoomSummary? {
        // The same one each time, for a room in more than one of them.
        spaces.filter { spaceIDs.contains($0.id) && room.parentSpaceIds.contains($0.id) }.min { $0.id < $1.id }
    }

    // MARK: - People

    /// Who a conversation is with, the same in each space: the linked
    /// contact, or else the phone number its bridge names it by.
    static func person(of room: RoomSummary, ownServer: String?) -> String? {
        if let contact = ContactLinks.person(for: room, ownServer: ownServer) { return "contact:" + contact.id }
        guard room.isOneToOne else { return nil }
        let localpart = room.directUserId?.split(separator: ":").first.map(String.init)
        if let number = bridgedNumber(localpart) ?? phoneNumber(in: room.name) { return "phone:" + number }
        return nil
    }

    /// Bridges that name people by their phone number. Others, such as
    /// Telegram's or Discord's, name them by numbers that are not phones.
    nonisolated static let phoneBridges = ["sms", "mms", "lms", "rcs", "gmessages", "imessage", "whatsapp", "signal"]

    /// The number in a phone bridge's name for a person, such as
    /// "sms_821012345678" or "gmessages_+821012345678".
    nonisolated static func bridgedNumber(_ localpart: String?) -> String? {
        guard let localpart = localpart?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "@")),
              let prefix = localpart.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == "." }).first,
              phoneBridges.contains(String(prefix)) else { return nil }
        let rest = localpart.dropFirst(prefix.count + 1)
        return phoneNumber(in: String(rest))
    }

    /// Keep all digits so country codes and local numbers stay distinct.
    nonisolated static func phoneNumber(in text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), text.first == "+" || text.first == "0"
                || text.first == "(" || text.first?.isNumber == true else { return nil }
        guard text.allSatisfy({ $0.isASCII && ($0.isNumber || " +-().".contains($0)) }) else { return nil }
        let digits = text.filter(\.isNumber)
        guard digits.count >= 9, digits.count <= 15 else { return nil }
        guard !text.contains("+") || (text.first == "+" && text.dropFirst().contains("+") == false) else { return nil }
        guard text.first == "+" || digits.first == "0" || digits.count >= 11 else { return nil }
        return digits
    }

    /// One row per person: the conversation that heard from them last leads,
    /// and the others are kept with it. `rooms` come newest first.
    static func group(_ rooms: [RoomSummary], ownServer: String?) -> (shown: [RoomSummary], merged: [String: [RoomSummary]]) {
        var lead: [String: String] = [:]
        var merged: [String: [RoomSummary]] = [:]
        var shown: [RoomSummary] = []
        for room in rooms {
            guard let person = person(of: room, ownServer: ownServer) else {
                shown.append(room)
                continue
            }
            if let first = lead[person] {
                merged[first, default: []].append(room)
            } else {
                lead[person] = room.id
                shown.append(room)
            }
        }
        return (shown, merged)
    }

    /// One person's conversations to show for the selection: nil unless the
    /// combined spaces are selected and `room` is among several, and not the
    /// one the user chose to open on its own.
    func shown(for selection: String?, room: RoomSummary?, separate: String?,
               in service: any MatrixServiceProtocol) -> [RoomSummary]? {
        guard selection == Self.selectionID, let room, !room.isInvited, separate != room.id else { return nil }
        let together = conversations(with: room, in: service.rooms, ownServer: service.ownServer)
        return together.count > 1 ? together : nil
    }

    /// Whether the combined selection is left with no space: back to all rooms then.
    func isGone(for selection: String?, spaces: [RoomSummary]) -> Bool {
        selection == Self.selectionID && spaceIDs.isDisjoint(with: spaces.map(\.id))
    }

    /// The conversations shown as one with `room`, newest first, itself
    /// included; just itself when it has no others.
    func conversations(with room: RoomSummary, in all: [RoomSummary], ownServer: String?) -> [RoomSummary] {
        guard includes(room), let person = Self.person(of: room, ownServer: ownServer) else { return [room] }
        var seen = Set<String>()
        let together = all.filter {
            $0.membership == .joined && !$0.isSpace && includes($0)
                && Self.person(of: $0, ownServer: ownServer) == person && seen.insert($0.id).inserted
        }
        return together.count > 1
            ? together.sorted { ($0.lastMessageTimestamp ?? .distantPast) > ($1.lastMessageTimestamp ?? .distantPast) }
            : [room]
    }
}

/// Picks the spaces to show together.
struct CombinedSpacesEditor: View {
    @Environment(\.matrixService) private var service
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<String> = CombinedSpaces.shared.spaceIDs

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(service.spaces) { space in
                        Toggle(isOn: Binding(
                            get: { chosen.contains(space.id) },
                            set: { if $0 { chosen.insert(space.id) } else { chosen.remove(space.id) } }
                        )) {
                            HStack(spacing: 10) {
                                AvatarView(name: space.name, mxcURL: space.avatarURL, size: 28, colorID: space.id)
                                Text(space.name)
                            }
                        }
                    }
                } header: {
                    #if os(macOS)
                    // A Mac sheet does not show its navigation title.
                    Text("Combine Spaces").font(.headline)
                    #endif
                } footer: {
                    Text("Conversations in these spaces show in one list, and one person's conversations in them, such as SMS, RCS, MMS and LMS, show as one. A reply goes to the conversation that heard from them last.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Combine Spaces")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        CombinedSpaces.shared.set(chosen)
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 360)
        #endif
    }
}
