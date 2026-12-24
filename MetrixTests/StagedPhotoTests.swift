import AppKit
import Testing
@testable import Metrix

@MainActor
struct StagedPhotoTests {
    @Test func editKeepsSelectionOrderAndDescription() {
        let preview = NSImage(size: NSSize(width: 32, height: 24))
        let first = StagedAttachment(url: URL(filePath: "/tmp/a.jpg"), filename: "a.jpg", thumbnail: preview)
        let second = StagedAttachment(url: URL(filePath: "/tmp/b.jpg"), filename: "b.jpg",
                                      thumbnail: preview, caption: "서울 야경")
        var selection = [first, second]
        let edited = URL.temporaryDirectory.appending(path: UUID().uuidString + "-b.png")
        let updated = NSImage(size: NSSize(width: 16, height: 24))
        selection[1] = second.replacingImage(url: edited, thumbnail: updated)
        #expect(selection.map(\.id) == [first.id, second.id])
        #expect(selection.map(\.url) == [first.url, edited])
        #expect(selection.map(\.filename) == ["a.jpg", "b.png"])
        #expect(selection[1].caption == second.caption)
        #expect(selection[1].thumbnail === updated)
        #expect(selection[0].thumbnail === preview)
    }
}
