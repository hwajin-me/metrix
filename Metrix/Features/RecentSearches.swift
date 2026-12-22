import SwiftUI

/// What was searched for lately, newest first. It can be the words of a
/// message, so it is kept in a file of its own, out of backups and sync, and
/// goes with the account that searched.
@MainActor @Observable
final class RecentSearches {
    static let shared = RecentSearches(url: .applicationSupportDirectory.appending(path: "recent-searches.json"))
    static let limit = 6

    private(set) var terms: [String]
    @ObservationIgnored private let url: URL

    init(url: URL) {
        self.url = url
        let stored = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String].self, from: $0) }
        terms = Array((stored ?? []).prefix(Self.limit))
    }

    func add(_ text: String) {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        let others = terms.filter { $0.compare(term, options: .caseInsensitive) != .orderedSame }
        save(Array(([term] + others).prefix(Self.limit)))
    }

    func remove(_ term: String) { save(terms.filter { $0 != term }) }

    /// The file goes even when nothing could be read from it.
    func removeAll() {
        terms = []
        try? FileManager.default.removeItem(at: url)
    }

    private func save(_ new: [String]) {
        guard new != terms else { return }
        guard !new.isEmpty else { return removeAll() }
        terms = new
        guard let data = try? JSONEncoder().encode(new) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: url, options: .atomic)
        #endif
        var file = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
    }
}

#if os(iOS)
/// Shown in place of the conversations while the search field is empty.
struct RecentSearchesList: View {
    let select: (String) -> Void
    private var recents: RecentSearches { .shared }

    var body: some View {
        List {
            Section {
                ForEach(recents.terms, id: \.self) { term in
                    Button { select(term) } label: {
                        Label(term, systemImage: "magnifyingglass")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(.rect)
                    }
                    .foregroundStyle(.primary)
                    .swipeActions(edge: .trailing) {
                        Button("Delete", systemImage: "trash", role: .destructive) { recents.remove(term) }
                    }
                }
            } header: {
                HStack {
                    Text("Recent Searches")
                    Spacer()
                    Button("Clear All") { recents.removeAll() }
                        .font(.subheadline)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("search.clearRecents")
                }
                .textCase(nil)
            }
        }
        .scrollDismissesKeyboard(.immediately)
    }
}
#endif
