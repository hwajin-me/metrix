// SpaceInsights.swift
//
// Cards on a space's dashboard: the newest messages in its rooms, the
// photos and files shared there lately, and the people most often talked
// with. Read from what this device already holds for the space's most
// active rooms, without asking the server for history.

import Observation
import RelayInterface
import RelayKit
import SwiftUI

/// What the cards show, gathered from a handful of the space's rooms.
@MainActor
@Observable
final class SpaceInsights {
    struct Media: Identifiable, Equatable {
        let message: TimelineMessage
        let roomId: String
        var id: String { roomId + message.id }
        static func == (lhs: Media, rhs: Media) -> Bool { lhs.id == rhs.id }
    }

    struct Person: Identifiable, Equatable {
        let id: String
        let name: String
        let avatarURL: String?
        var messages: Int
        /// Where they last wrote, to open on a tap.
        var roomId: String
    }

    /// The rooms looked at: the most recently active ones.
    static let roomsSampled = 6
    /// How long one room may take to give what it holds.
    static let roomDeadline: Duration = .seconds(3)

    private(set) var photos: [Media] = []
    private(set) var files: [Media] = []
    private(set) var people: [Person] = []
    private(set) var isLoading = false
    @ObservationIgnored private var loadedFor: [String] = []
    @ObservationIgnored private let spaceId: String

    init(spaceId: String) { self.spaceId = spaceId }

    func hasLoaded(for spaceId: String) -> Bool { self.spaceId == spaceId }

    /// Gathers again when the sampled rooms change; otherwise keeps what it has.
    func load(rooms: [RoomSummary], service: any MatrixServiceProtocol) async {
        let sample = Array(rooms
            .filter { $0.membership == .joined && !$0.isSpace }
            .sorted { ($0.lastMessageTimestamp ?? .distantPast) > ($1.lastMessageTimestamp ?? .distantPast) }
            .prefix(Self.roomsSampled))
        let ids = sample.map(\.id)
        guard ids != loadedFor else { return }
        isLoading = true
        defer { isLoading = false }

        var media: [Media] = []
        var counts: [String: Person] = [:]
        let me = service.userId()
        for room in sample {
            guard !Task.isCancelled else { return }
            // Pictures and files, from the SDK's media-only view of the room.
            if let timeline = service.roomMedia(room.id) {
                await Self.settle(timeline)
                for message in timeline.messages where message.mediaInfo != nil {
                    media.append(Media(message: message, roomId: room.id))
                }
            }
            // Who writes, from what the room holds.
            if let timeline = service.sampleTimeline(room.id) {
                await Self.settle(timeline)
                for message in timeline.messages
                where !message.isOutgoing && !message.isSystemEvent && message.senderID != me {
                    if var person = counts[message.senderID] {
                        person.messages += 1
                        counts[message.senderID] = person
                    } else {
                        counts[message.senderID] = Person(
                            id: message.senderID, name: message.displayName,
                            avatarURL: message.senderAvatarURL, messages: 1, roomId: room.id)
                    }
                }
            }
        }
        guard !Task.isCancelled else { return }
        media.sort { $0.message.timestamp > $1.message.timestamp }
        loadedFor = ids
        withAnimation(.snappy) {
            photos = Array(media.filter { [.image, .video, .sticker].contains($0.message.kind) }.prefix(8))
            files = Array(media.filter { $0.message.kind == .file || $0.message.kind == .audio }.prefix(5))
            people = Array(counts.values.sorted { $0.messages > $1.messages }.prefix(8))
        }
    }

    /// Opens the timeline and waits a little for what the device holds.
    private static func settle(_ timeline: any TimelineViewModelProtocol) async {
        let deadline = ContinuousClock.now + roomDeadline
        await timeline.loadTimeline()
        while !Task.isCancelled, timeline.messages.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(150))
        }
    }
}

extension MatrixServiceProtocol {
    /// A timeline of its own, not one the conversation keeps open: dropped,
    /// it lets go of the room.
    func sampleTimeline(_ roomId: String) -> (any TimelineViewModelProtocol)? {
        if self is DemoMatrixService { return makeTimelineViewModel(roomId: roomId) }
        return makeThreadTimelineViewModel(roomId: roomId)
    }
}

/// The newest message of each of the space's recently active rooms.
struct SpaceRecentMessagesCard: View {
    let rooms: [RoomSummary]
    @Binding var selectedRoomId: String?

    var body: some View {
        if !rooms.isEmpty {
            DashboardCard(title: "Recent Messages") {
                EmptyView()
            } rows: {
                ForEach(rooms) { room in
                    Button { selectedRoomId = room.id } label: { row(room) }
                        .buttonStyle(DashboardRowStyle())
                }
            }
        }
    }

    private func row(_ room: RoomSummary) -> some View {
        HStack(alignment: .top, spacing: UIArea.spaces.gap(12)) {
            ContactAvatarView(room: room, size: UIArea.spaces.size(36))
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(room.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if let date = room.lastMessageTimestamp {
                        Text(date, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Group {
                    if let author = room.lastAuthor, !room.isOneToOne {
                        Text("\(author): ").fontWeight(.medium) + Text(message(room))
                    } else {
                        Text(message(room))
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func message(_ room: RoomSummary) -> AttributedString {
        room.lastMessage ?? AttributedString(String(localized: "No messages yet"))
    }
}

/// Photos shared lately, in a row of squares.
struct SpacePhotosCard: View {
    let photos: [SpaceInsights.Media]
    @Binding var selectedRoomId: String?

    var body: some View {
        if !photos.isEmpty {
            VStack(alignment: .leading, spacing: UIArea.spaces.gap(8)) {
                Text("Photos & Videos")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, UIArea.spaces.gap(4))
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 76, maximum: 120), spacing: UIArea.spaces.gap(6))], spacing: UIArea.spaces.gap(6)) {
                    ForEach(photos) { item in
                        Button { selectedRoomId = item.roomId } label: { SpacePhotoTile(message: item.message, roomId: item.roomId) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(UIArea.spaces.gap(8))
                .groupedCard()
            }
        }
    }
}

private struct SpacePhotoTile: View {
    let message: TimelineMessage
    let roomId: String
    @Environment(\.matrixService) private var matrixService
    @AppStorage(MediaPreviewMode.key) private var previewMode = MediaPreviewMode.standard
    @State private var image: NSImage?

    private var isVisible: Bool {
        let isPrivate = matrixService.rooms.first { $0.id == roomId }?.isDirect ?? false
        return RoomBehaviorStore.shared.overrides(for: roomId).showMediaPreviews
            ?? (matrixService is DemoMatrixService || previewMode.reveals(isPrivate: isPrivate))
    }

    var body: some View {
        RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
            .fill(.fill.tertiary)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image, isVisible {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: isVisible ? (message.kind == .video ? "video" : "photo") : "eye.slash")
                        .foregroundStyle(.secondary)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if message.kind == .video {
                    Image(systemName: "play.fill")
                        .font(.caption2)
                        .padding(UIArea.spaces.gap(4))
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                }
            }
            .clipShape(.rect(cornerRadius: Radius.medium, style: .continuous))
            .contentShape(.rect)
            .accessibilityLabel("\(message.kind == .video ? "Video" : "Photo") from \(message.displayName)")
            .accessibilityHint("Opens the conversation")
            .task(id: [isVisible, SystemConditions.shared.now.mayDownloadMedia]) {
                guard isVisible, image == nil, let info = message.mediaInfo else { return }
                let data = await SystemConditions.shared.load {
                    await matrixService.mediaThumbnail(
                        mxcURL: info.mxcURL, mediaSourceJSON: info.mediaSourceJSON, width: 240, height: 240)
                }
                guard !Task.isCancelled, let data else { return }
                image = await ImageDecoding.decodedThumbnail(from: data, maxPixelSize: 240)
            }
    }
}

/// Files shared lately.
struct SpaceFilesCard: View {
    let files: [SpaceInsights.Media]
    @Binding var selectedRoomId: String?

    var body: some View {
        if !files.isEmpty {
            DashboardCard(title: "Files") {
                EmptyView()
            } rows: {
                ForEach(files) { item in
                    Button { selectedRoomId = item.roomId } label: { row(item.message) }
                        .buttonStyle(DashboardRowStyle())
                }
            }
        }
    }

    private func row(_ message: TimelineMessage) -> some View {
        HStack(spacing: UIArea.spaces.gap(12)) {
            Image(systemName: message.kind == .audio ? "waveform" : "doc.fill")
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: UIArea.spaces.size(36), height: UIArea.spaces.size(36))
                .background(.tint.opacity(0.12), in: .rect(cornerRadius: Radius.medium, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(message.mediaInfo?.filename ?? message.body)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail(message))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private func detail(_ message: TimelineMessage) -> String {
        var parts = [message.displayName]
        if let size = message.mediaInfo?.size {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file))
        }
        parts.append(message.timestamp.formatted(.relative(presentation: .named)))
        return parts.joined(separator: " · ")
    }
}

/// The people most often heard from in the space lately.
struct SpacePeopleCard: View {
    let people: [SpaceInsights.Person]
    @Binding var selectedRoomId: String?

    var body: some View {
        if !people.isEmpty {
            VStack(alignment: .leading, spacing: UIArea.spaces.gap(8)) {
                Text("Frequent People")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, UIArea.spaces.gap(4))
                ScrollView(.horizontal) {
                    HStack(spacing: UIArea.spaces.gap(14)) {
                        ForEach(people) { person in
                            Button { selectedRoomId = person.roomId } label: { tile(person) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(UIArea.spaces.gap(12))
                }
                .scrollIndicators(.hidden)
                .groupedCard()
            }
        }
    }

    private func tile(_ person: SpaceInsights.Person) -> some View {
        VStack(spacing: UIArea.spaces.gap(6)) {
            AvatarView(name: person.name, mxcURL: person.avatarURL, size: UIArea.spaces.size(48), colorID: person.id)
            Text(person.name)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .frame(maxWidth: 72)
            Text("\(person.messages) messages")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens where they last wrote")
    }
}
