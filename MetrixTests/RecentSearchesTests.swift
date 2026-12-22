import Foundation
import Testing
@testable import Metrix

@MainActor struct RecentSearchesTests {
    @Test func keepsTheNewestOnce() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "recent-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let recents = RecentSearches(url: url)
        for term in ["one", "two", "  ", "ONE ", "three", "four", "five", "six", "seven"] { recents.add(term) }
        #expect(recents.terms == ["seven", "six", "five", "four", "three", "ONE"])
        recents.remove("six")
        #expect(RecentSearches(url: url).terms == ["seven", "five", "four", "three", "ONE"])
        #expect(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        recents.removeAll()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(RecentSearches(url: url).terms.isEmpty)
    }
}
