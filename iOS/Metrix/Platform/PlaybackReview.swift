#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import RelayInterface
import SwiftUI

/// Launch with -metrix-playback-review and a silent motion.mp4 in Documents.
/// Keeps the real viewer and timeline onscreen together for a repeatable sample.
struct PlaybackReview: View {
    @State private var service = PreviewMatrixService()
    @State private var timeline = PreviewTimelineViewModel(messages: [], hasReachedStart: true)
    @State private var source: InMemoryAsset?
    @State private var player: AVPlayer?
    @State private var focus: String?
    @State private var selected: String?
    @State private var space: String?
    @State private var listing = false
    @State private var result = "Preparing"

    var body: some View {
        Group {
            if listing {
                NavigationStack {
                    RoomListView(selectedRoomId: $selected, selectedSpaceId: $space)
                }
            } else if let source {
                VStack(spacing: 0) {
                    VideoViewer(source: source, onPlayback: { player = $0 })
                        .frame(height: 205)
                    TimelineView(roomId: "!room0", roomName: "Playback review",
                                 viewModel: timeline, focusedMessageId: $focus)
                }
            } else {
                Text(result)
            }
        }
        .environment(\.matrixService, service)
        .task {
            do { try await run() }
            catch { finish("ERROR \(error.localizedDescription)") }
        }
    }

    private func finish(_ text: String) {
        result = text
        try? text.write(to: URL.documentsDirectory.appending(path: "frames.txt"), atomically: true, encoding: .utf8)
    }

    private func visible(_ target: String, in view: UIView) -> Bool {
        if let table = view as? UITableView, let controller = table.delegate as? TimelineTableViewController {
            return controller.isReviewTargetVisible(target)
        }
        return view.subviews.contains { visible(target, in: $0) }
    }

    private func run() async throws {
        let movie = try Data(contentsOf: URL.documentsDirectory.appending(path: "motion.mp4"))
        service.spaces = (0..<2000).map { RoomSummary(id: "!s\($0)", name: "Space \($0)", isSpace: true) }
        service.rooms = (0..<20000).map {
            RoomSummary(id: "!room\($0)", name: "Room \($0)", parentSpaceIds: ["!s\($0 % 2000)"])
        }
        listing = true
        try await Task.sleep(for: .seconds(1))
        for index in [0, 999, 1999] {
            withAnimation { space = "!s\(index)" }
            try await Task.sleep(for: .milliseconds(350))
        }
        let start = Date()
        func message(_ i: Int) -> TimelineMessage {
            let mine = i.isMultiple(of: 3)
            return TimelineMessage(id: "$m\(i)", senderID: mine ? "@preview:matrix.org" : "@ada:example.org",
                                   senderDisplayName: mine ? "You" : "Ada", body: "Message \(i) · Playback check",
                                   timestamp: start.addingTimeInterval(Double(i - 2000)), isOutgoing: mine)
        }
        timeline.messages = (0..<2000).map(message)
        timeline.messagesVersion &+= 1
        source = InMemoryAsset(data: movie, mimeType: "video/mp4", filename: "motion.mp4")
        listing = false
        for _ in 0..<100 {
            if let player, player.currentTime().seconds > 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let player, let item = player.currentItem, item.status == .readyToPlay else {
            finish("ERROR player unavailable")
            return
        }
        let probe = PlaybackFrameProbe(item: item)
        probe.startSampling { CADisplayLink(target: $0, selector: $1) }
        defer { probe.stop() }
        try await Task.sleep(for: .milliseconds(1500))
        let baseline = probe.report("ios-video")
        let before = player.currentTime().seconds
        var hits = 0
        var target = ""
        for i in 0..<36 {
            timeline.messages.append(message(2000 + i))
            timeline.messagesVersion &+= 1
            timeline.typingUsers = i % 6 < 3 ? [TypingUser(id: "@ada:example.org", displayName: "Ada")] : []
            if i.isMultiple(of: 6) {
                target = i.isMultiple(of: 12) ? "$m1950" : "$m1995"
                focus = target
            }
            if i % 6 == 1 { timeline.messages[1960].body += " edited" }
            try await Task.sleep(for: .milliseconds(110))
            if i % 6 == 5, let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first,
               visible(target, in: window) { hits += 1 }
        }
        let mixed = probe.report("ios-mixed")
        let delta = player.currentTime().seconds - before
        source = nil
        try await Task.sleep(for: .milliseconds(350))
        finish("\(baseline)\n\(mixed)\njumps=\(hits)/6 messages=\(timeline.messages.count) videoDelta=\(delta) released=\(player.currentItem == nil)")
    }
}
#endif
