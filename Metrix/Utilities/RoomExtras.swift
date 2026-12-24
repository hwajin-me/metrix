// RoomExtras.swift

import Foundation
import RelayInterface
import RelayKit

/// What the panels list of a room, from the account in use: a real one, or
/// the demo's.
extension MatrixServiceProtocol {
    func roomThreads(_ roomId: String) async throws -> [ThreadRow] {
        if let demo = self as? DemoMatrixService { return demo.threads(roomId: roomId) }
        guard let service = self as? MatrixService else { throw RoomToolError.unavailable }
        return try await service.threads(roomId: roomId)
    }

    func roomMedia(_ roomId: String) -> (any TimelineViewModelProtocol)? {
        if let demo = self as? DemoMatrixService { return demo.mediaTimeline(roomId: roomId) }
        #if DEBUG && os(iOS) && targetEnvironment(simulator)
        if self is PreviewMatrixService, ProcessInfo.processInfo.arguments.contains("-metrix-gallery-fixture") {
            let samples: [(TimelineMessage.Kind, String, String)] = [
                (.image, "beach", "Beach.png"), (.image, "poster", "Poster.png"), (.image, "coffee", "Coffee.png"),
                (.video, "ticket", "Metro.mov"), (.video, "garden", "Garden.mov"),
                (.file, "brief", "Design exploration · December 2026 – sources and prototypes.zip"),
                (.audio, "track", "Weekly recording.m4a")
            ]
            let messages = samples.enumerated().map { index, sample in
                TimelineMessage(id: sample.1, eventID: "$row-\(index + 1)", senderID: "@mina:example.org", senderDisplayName: "Mina",
                                body: sample.2, timestamp: Date.now.addingTimeInterval(Double(index)), isOutgoing: false,
                                kind: sample.0, mediaInfo: .init(mxcURL: "mxc://demo/" + sample.1, filename: sample.2,
                                    width: 640, height: 360, size: sample.0 == .image ? nil : (sample.0 == .file ? 230686720 : 480000), duration: 76))
            }
            return PreviewTimelineViewModel(messages: messages, hasReachedStart: true)
        }
        if self is PreviewMatrixService, ProcessInfo.processInfo.arguments.contains("-metrix-video-fixture") {
            let video = TimelineMessage(id: "qa-video", senderID: "@mina:example.org",
                senderDisplayName: "Mina", body: "qa-video.mp4", timestamp: .now,
                isOutgoing: false, kind: .video,
                mediaInfo: .init(mxcURL: "mxc://example.org/qa-video", filename: "qa-video.mp4",
                                 mimetype: "video/mp4", width: 640, height: 360, size: 180_000))
            return PreviewTimelineViewModel(messages: [video], hasReachedStart: true)
        }
        #endif
        return (self as? MatrixService)?.makeMediaTimeline(roomId: roomId)
    }
}
