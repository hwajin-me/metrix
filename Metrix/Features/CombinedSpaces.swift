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
/// There can be several such groups, each with its own list. The first is the
/// choice every version of Metrix knows and passes between devices; the rest,
/// and the names given to them, are kept and synced beside it.
///
/// Chosen under All Messages in the Spaces menu. Each conversation keeps its
/// own room; a reply goes to the one that heard from the person last.
@Observable
@MainActor
final class CombinedSpaces {
    static let shared = CombinedSpaces()
    /// What the space selection holds while the first group is shown; the
    /// others' IDs begin with it.
    nonisolated static let selectionID = "metrix.combinedSpaces"

    /// Spaces shown together under one name.
    struct Group: Codable, Equatable, Identifiable {
        var id: String
        /// The name the person gave it; the spaces' own names without one.
        var name: String?
        var spaces: Set<String>
    }

    /// The groups beside the first, and the name of the first.
    struct Extra: Codable, Equatable {
        var time: Double = 0
        var firstName: String?
        var groups: [Group] = []
    }

    static let mostGroups = 20
    static let longestName = 60

    private(set) var extra = Extra()

    /// Every group, the first one first.
    var groups: [Group] {
        (spaceIDs.isEmpty ? [] : [Group(id: Self.selectionID, name: extra.firstName, spaces: spaceIDs)]) + extra.groups
    }

    nonisolated static func isCombined(_ selection: String?) -> Bool { selection?.hasPrefix(selectionID) == true }

    /// The spaces the selection shows together: none unless it is a group.
    func spaces(in selection: String?) -> Set<String> {
        groups.first { $0.id == selection }?.spaces ?? []
    }

    /// The spaces of every group.
    var allSpaces: Set<String> { groups.reduce(into: []) { $0.formUnion($1.spaces) } }

    static func extraKey(_ account: String) -> String { "combinedSpaces.more." + account }

    func storedExtra(account: String) -> Extra? {
        UserDefaults.standard.data(forKey: Self.extraKey(account)).flatMap { try? JSONDecoder().decode(Extra.self, from: $0) }
    }

    func reloadExtra(account: String) {
        if account == self.account { extra = storedExtra(account: account) ?? Extra() }
    }

    private func store(_ value: Extra, account: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        UserDefaults.standard.set(data, forKey: Self.extraKey(account))
    }

    static func valid(_ theirs: Extra) -> Bool {
        theirs.groups.count <= Self.mostGroups && (theirs.firstName?.count ?? 0) <= Self.longestName &&
              Set(theirs.groups.map(\.id)).count == theirs.groups.count &&
              theirs.groups.allSatisfy({ group in
                  group.id.hasPrefix(Self.selectionID + ".") && group.id.utf8.count <= 100
                      && (group.name?.count ?? 0) <= Self.longestName
                      && !group.spaces.isEmpty && group.spaces.count <= Self.mostSpaces
                      && group.spaces.allSatisfy { $0.hasPrefix("!") && $0.utf8.count <= ActivityEntry.longestName }
              })
    }

    /// Takes another device's groups when they were chosen after this one's.
    func adopt(_ theirs: Extra, account: String) {
        guard theirs.time.isFinite, theirs.time > (storedExtra(account: account)?.time ?? 0),
              theirs.time <= Date.now.timeIntervalSince1970 + ActivityEntry.leeway,
              Self.valid(theirs) else { return }
        store(theirs, account: account)
        if account == self.account { extra = theirs }
    }

    /// Adds a group, or changes the one with its ID. One left with no spaces
    /// is removed.
    /// - Returns: The group's ID.
    @discardableResult
    func save(_ spaces: Set<String>, name: String?, id: String?) -> String {
        let name = name.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.longestName)) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let id = id ?? (groups.isEmpty ? Self.selectionID : "\(Self.selectionID).\(UUID().uuidString)")
        var next = extra
        if id == Self.selectionID {
            if spaces != spaceIDs { set(spaces) }
            next.firstName = spaces.isEmpty ? nil : name
        } else {
            let kept = Set(spaces.sorted().prefix(Self.mostSpaces))
            if kept.isEmpty {
                next.groups.removeAll { $0.id == id }
            } else if let index = next.groups.firstIndex(where: { $0.id == id }) {
                next.groups[index] = Group(id: id, name: name, spaces: kept)
            } else if next.groups.count < Self.mostGroups {
                next.groups.append(Group(id: id, name: name, spaces: kept))
            }
        }
        guard next != extra else { return id }
        next.time = max(Date.now.timeIntervalSince1970, extra.time + 0.001)
        extra = next
        if let account { store(next, account: account) }
        return id
    }

    func remove(_ id: String) { save([], name: nil, id: id) }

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

    var isConfigured: Bool { !groups.isEmpty }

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
        extra = account.flatMap { storedExtra(account: $0) } ?? Extra()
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

    func includes(_ room: RoomSummary, in selection: String?) -> Bool {
        !room.parentSpaceIds.isDisjoint(with: spaces(in: selection))
    }

    /// The name the selection shows: the one given to it, or the spaces'
    /// own, when there are few.
    func title(of selection: String?, spaces: [RoomSummary]) -> String {
        guard let group = groups.first(where: { $0.id == selection }) else { return String(localized: "Combined Messages") }
        return title(of: group, spaces: spaces)
    }

    func title(of group: Group, spaces: [RoomSummary]) -> String {
        if let name = group.name { return name }
        let names = spaces.filter { group.spaces.contains($0.id) }.map(\.name)
        guard !names.isEmpty, names.count <= 3 else { return String(localized: "Combined Messages") }
        return names.formatted(.list(type: .and, width: .narrow))
    }

    /// The space a room is in, of the combined ones: what a message says it
    /// came through.
    func source(of room: RoomSummary, spaces: [RoomSummary]) -> RoomSummary? {
        // The same one each time, for a room in more than one of them.
        let combined = allSpaces
        return spaces.filter { combined.contains($0.id) && room.parentSpaceIds.contains($0.id) }.min { $0.id < $1.id }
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
        guard Self.isCombined(selection), let room, !room.isInvited, separate != room.id else { return nil }
        let together = conversations(with: room, for: selection, in: service.rooms, ownServer: service.ownServer)
        return together.count > 1 ? together : nil
    }

    /// Whether the combined selection is left with no space: back to all rooms then.
    func isGone(for selection: String?, spaces: [RoomSummary]) -> Bool {
        Self.isCombined(selection) && self.spaces(in: selection).isDisjoint(with: spaces.map(\.id))
    }

    /// The conversations shown as one with `room`, newest first, itself
    /// included; just itself when it has no others.
    func conversations(with room: RoomSummary, for selection: String?, in all: [RoomSummary], ownServer: String?) -> [RoomSummary] {
        guard includes(room, in: selection), let person = Self.person(of: room, ownServer: ownServer) else { return [room] }
        var seen = Set<String>()
        let together = all.filter {
            $0.membership == .joined && !$0.isSpace && includes($0, in: selection)
                && Self.person(of: $0, ownServer: ownServer) == person && seen.insert($0.id).inserted
        }
        return together.count > 1
            ? together.sorted { ($0.lastMessageTimestamp ?? .distantPast) > ($1.lastMessageTimestamp ?? .distantPast) }
            : [room]
    }
}

/// Picks the spaces to show together, and what to call them.
struct CombinedSpacesEditor: View {
    /// The group being changed; nil for a new one.
    var group: CombinedSpaces.Group?
    @Environment(\.matrixService) private var service
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<String>
    @State private var name: String

    init(group: CombinedSpaces.Group? = nil) {
        self.group = group
        _chosen = State(initialValue: group?.spaces ?? [])
        _name = State(initialValue: group?.name ?? "")
    }

    /// What it is called without a name of its own.
    private var suggestedName: String {
        CombinedSpaces.shared.title(of: .init(id: "", name: nil, spaces: chosen), spaces: service.spaces)
    }

    var body: some View {
        NavigationStack {
            Form {
                #if os(macOS)
                // A Mac sheet does not show its navigation title.
                Section { TextField("Name", text: $name, prompt: Text(suggestedName)).accessibilityIdentifier("combine.name") } header: { Text(title).font(.headline) }
                #else
                Section("Name") { TextField("Name", text: $name, prompt: Text(suggestedName)).accessibilityIdentifier("combine.name") }
                #endif
                Section {
                    ForEach(service.spaces) { space in
                        Toggle(isOn: Binding(
                            get: { chosen.contains(space.id) },
                            set: { if $0 { chosen.insert(space.id) } else { chosen.remove(space.id) } }
                        )) {
                            HStack(spacing: UIArea.spaces.gap(10)) {
                                AvatarView(name: space.name, mxcURL: space.avatarURL, size: UIArea.spaces.size(28), colorID: space.id)
                                Text(space.name)
                            }
                        }
                    }
                } header: {
                    Text("Spaces")
                } footer: {
                    Text("Conversations in these spaces show in one list, and one person's conversations in them, such as SMS, RCS, MMS and LMS, show as one. A reply goes to the conversation that heard from them last.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        CombinedSpaces.shared.save(chosen, name: name, id: group?.id)
                        dismiss()
                    }
                    .disabled(chosen.isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 420)
        #endif
    }

    private var title: LocalizedStringKey { group == nil ? "Combine Spaces" : "Edit Combined Spaces" }
}
