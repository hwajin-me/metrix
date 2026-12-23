import AppIntents
import Foundation

/// Only the user-chosen list name and an opaque identifier go to Apple Focus.
nonisolated struct FocusListEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Metrix message list" }
    static var defaultQuery: FocusListQuery { FocusListQuery() }
    let id: String
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

nonisolated struct FocusListQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [FocusListEntity] {
        let lists = FocusLists.read()
        return identifiers.map { id in
            FocusListEntity(id: id, name: lists.first { $0.id == id }?.name ?? String(localized: "Unavailable list"))
        }
    }

    func suggestedEntities() async throws -> [FocusListEntity] {
        FocusLists.read().map { FocusListEntity(id: $0.id, name: $0.name) }
    }
}

nonisolated enum FocusLists {
    static let key = "notifications.focus.localLists"
    static func read(from defaults: UserDefaults = .standard) -> [FocusAudience] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? PropertyListDecoder().decode([FocusAudience].self, from: data)) ?? []
    }

    /// Apply edits to the latest snapshot without reviving a deleted list or
    /// overwriting changes made in another settings window.
    static func updating(_ draft: FocusAudience, expected: FocusAudience?,
                         in lists: [FocusAudience]) -> [FocusAudience]? {
        var edited = draft
        edited.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard edited.valid, lists.first(where: { $0.id == edited.id }) == expected,
              expected == nil || expected?.owner == edited.owner,
              !lists.contains(where: { $0.id != edited.id && $0.name.localizedCaseInsensitiveCompare(edited.name) == .orderedSame })
        else { return nil }
        var result = lists
        if let index = result.firstIndex(where: { $0.id == edited.id }) { result[index] = edited }
        else { result.append(edited) }
        return result
    }

    @MainActor static func write(_ lists: [FocusAudience]) {
        guard let data = try? PropertyListEncoder().encode(lists) else { return }
        UserDefaults.standard.set(data, forKey: key)
        MessageFocusIntent.reapply()
        MessageFocusIntent.invalidateFocusFilterAppContext()
    }
}
