import Foundation
import Testing
import RelayInterface
@testable import Metrix

@MainActor
struct MediaDwellTests {
    @Test func onlySelectedPreviewIsInteractive() async throws {
        let background = try await MediaTransfer.download { Task.currentPriority }
        #expect(background == .background)
        let preview = try await MediaTransfer.$viewingPreview.withValue(true) {
            try await MediaTransfer.download { Task.currentPriority }
        }
        #expect(preview == .userInitiated)
        #expect(MediaTransfer.priority == .background)
    }

    @Test func scrollingResetsOnExit() {
        var dwell = MediaDwell()
        let start = ContinuousClock.now
        #expect(dwell.ready(y: 0, at: start, requireStill: false) == false)
        #expect(dwell.ready(y: 10, at: start + .milliseconds(900), requireStill: false) == false)
        #expect(dwell.ready(y: nil, at: start + .seconds(1), requireStill: false) == false)
        #expect(dwell.ready(y: 20, at: start + .seconds(2), requireStill: false) == false)
        #expect(dwell.ready(y: 30, at: start + .seconds(3), requireStill: false) == true)
    }

    @Test func posterAndVideoHaveDifferentDelays() {
        var dwell = MediaDwell()
        let start = ContinuousClock.now
        #expect(dwell.ready(y: 1, at: start, requireStill: false) == false)
        #expect(dwell.ready(y: 1, at: start + .milliseconds(250), requireStill: false) == true)
        #expect(dwell.ready(y: 2, at: start + .seconds(2), requireStill: true) == false)
        #expect(dwell.ready(y: 2, at: start + .milliseconds(3999), requireStill: true) == false)
        #expect(dwell.ready(y: 2, at: start + .seconds(4), requireStill: true) == true)
    }
}
