#if os(macOS)
import AppKit
import RelayInterface
import SwiftUI
import Testing
@testable import Metrix

@MainActor
struct FocusEditorLayoutTests {
    @Test func editorAtCompactWidth() async throws {
        let service = PreviewMatrixService()
        let draft = FocusAudience(owner: "@preview:matrix.org", name: "Project",
                                  senders: ["@alex:example.test"], rooms: ["!work:example.test"])
        let controller = NSHostingController(rootView: FocusListEditor(draft: draft)
            .environment(\.matrixService, service))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(.init(width: 520, height: 640))
        let view = controller.view
        try await Task.sleep(for: .milliseconds(200))
        view.layoutSubtreeIfNeeded()
        #expect(view.bounds.width <= 520)
        #expect(view.bounds.height >= 500)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        Attachment.record(data, named: "FocusEditor.png")
    }
}
#endif
