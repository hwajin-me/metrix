// DemoMatrixService.swift

import Foundation
import RelayInterface
import RelayKit
import SwiftUI

/// The demo's account: the app itself, on sample conversations kept in
/// memory. Nothing here reaches a server, the disk or the keychain, and what
/// is written in it is gone when the demo ends.
@Observable
final class DemoMatrixService: PreviewMatrixService {
    nonisolated static let accountId = "@you:demo.metrix"

    /// Told when the person signs out of the demo.
    @ObservationIgnored var onExit: () -> Void = {}
    @ObservationIgnored private var timelines: [String: DemoTimeline] = [:]
    @ObservationIgnored private let content: DemoContent

    override init() {
        content = DemoContent(now: .now)
        super.init()
        authState = .loggedIn(userId: Self.accountId)
        rooms = content.rooms.map(\.summary)
        spaces = content.spaces
        for room in content.rooms {
            let timeline = DemoTimeline(room: room)
            timeline.onChange = { [weak self, weak timeline] in
                guard let self, let timeline else { return }
                self.refreshPreview(of: room.summary, from: timeline)
            }
            timelines[room.summary.id] = timeline
            refreshPreview(of: room.summary, from: timeline)
        }
    }

    private func refreshPreview(of summary: RoomSummary, from timeline: DemoTimeline) {
        guard let last = timeline.messages.last(where: { !$0.isSystemEvent }) else { return }
        summary.lastAuthor = last.isOutgoing ? "You" : last.senderDisplayName
        summary.lastSenderId = last.senderID
        summary.lastMessage = AttributedString(last.kind == .image ? "Sent an image" : last.body)
        summary.lastMessageTimestamp = last.timestamp
        summary.publishListOrder()
    }

    // MARK: - Account

    override func userId() -> String? { Self.accountId }
    override func userDisplayName() async -> String? { "You" }
    override func homeserverAddress() -> String? { "https://demo.metrix" }
    override func logout() async { onExit() }
    override func signOutAndResetLocalData() async { onExit() }

    // MARK: - Conversations

    override func makeTimelineViewModel(roomId: String) -> (any TimelineViewModelProtocol)? { timelines[roomId] }

    override func makeThreadTimelineViewModel(roomId: String) -> (any TimelineViewModelProtocol)? {
        guard let room = content.rooms.first(where: { $0.summary.id == roomId }) else { return nil }
        return DemoTimeline(threadIn: room)
    }

    override func makeMessageSearchService() -> (any MessageSearchServiceProtocol)? {
        DemoMessageSearch { [weak self] in
            guard let self else { return [] }
            return self.rooms.compactMap { room in
                self.timelines[room.id].map { (room.id, room.name, $0.messages) }
            }
        }
    }

    /// The room's attachments alone, as the media panel and search list them.
    func mediaTimeline(roomId: String) -> (any TimelineViewModelProtocol)? {
        timelines[roomId].map { PreviewTimelineViewModel(messages: $0.messages.filter { $0.mediaInfo != nil }, hasReachedStart: true) }
    }

    func threads(roomId: String) -> [ThreadRow] {
        guard let room = content.rooms.first(where: { $0.summary.id == roomId }) else { return [] }
        return room.threads.compactMap { root, replies in
            guard let first = room.messages.first(where: { $0.id == root }), let last = replies.last else { return nil }
            return ThreadRow(id: root, sender: first.displayName, replies: replies.count, latest: last.timestamp)
        }
        .sorted { $0.latest > $1.latest }
    }

    override func roomDetails(roomId: String) async -> RoomDetails? {
        guard let summary = (rooms + spaces).first(where: { $0.id == roomId }) else { return nil }
        let members = content.members(of: roomId)
        return RoomDetails(
            id: summary.id, name: summary.name, topic: summary.topic, avatarURL: summary.avatarURL,
            isEncrypted: !summary.isSpace, isPublic: false, isDirect: summary.isDirect,
            canonicalAlias: summary.canonicalAlias, memberCount: UInt64(members.count), members: members,
            pinnedEventIds: summary.pinnedEventIds, joinRule: "invite", historyVisibility: "shared"
        )
    }

    override func pinnedMessages(roomId: String) async -> [TimelineMessage] {
        guard let room = rooms.first(where: { $0.id == roomId }), let timeline = timelines[roomId] else { return [] }
        return timeline.messages.filter { room.pinnedEventIds.contains($0.eventID) }
    }

    override func makeSpaceHierarchyViewModel(spaceId: String) -> (any SpaceHierarchyViewModelProtocol)? {
        guard let space = spaces.first(where: { $0.id == spaceId }) else { return nil }
        let inside = (spaces + rooms).filter { $0.parentSpaceIds.contains(spaceId) }
        let model = PreviewSpaceHierarchyViewModel(children: inside.map { child in
            SpaceChild(
                roomId: child.id, name: child.name, topic: child.topic, avatarURL: child.avatarURL,
                memberCount: UInt64(content.members(of: child.id).count), roomType: child.isSpace ? .space : .room,
                isJoined: !child.isInvited,
                childrenCount: UInt64(rooms.filter { $0.parentSpaceIds.contains(child.id) }.count),
                canonicalAlias: child.canonicalAlias
            )
        })
        model.spaceName = space.name
        model.spaceTopic = space.topic
        model.spaceAvatarURL = space.avatarURL
        model.spaceMemberCount = UInt64(content.members(of: spaceId).count)
        model.canManageChildren = false
        return model
    }

    override func editableSpaces() async -> [EditableSpace] { [] }

    override func createDirectMessage(userId: String) async throws -> String {
        guard let room = rooms.first(where: { $0.directUserId == userId }) else { throw RelayError.roomNotFound(userId) }
        return room.id
    }

    override func createRoom(options: CreateRoomOptions) async throws -> String { throw DemoUnavailable() }
    override func joinRoom(idOrAlias: String) async throws { throw DemoUnavailable() }
    override func joinRoom(idOrAlias: String, via: [String]) async throws -> String { throw DemoUnavailable() }
    override func callCredentials(for roomId: String) async throws -> (livekitURL: String, token: String, sfuServiceURL: String) {
        throw DemoUnavailable()
    }

    // MARK: - Media

    override func avatarThumbnail(mxcURL: String, size: CGFloat) async -> NSImage? {
        DemoArt.data(for: mxcURL).flatMap(NSImage.init(data:))
    }

    override func mediaContent(mxcURL: String, mediaSourceJSON: String?) async -> Data? { DemoArt.data(for: mxcURL) }

    override func mediaThumbnail(
        mxcURL: String, mediaSourceJSON: String?, width: UInt64, height: UInt64
    ) async -> Data? { DemoArt.data(for: mxcURL) }
}

/// What the demo has no server for.
struct DemoUnavailable: LocalizedError {
    var errorDescription: String? { String(localized: "This needs an account. Leave the demo to sign in.") }
}

// MARK: - Search

@Observable
private final class DemoMessageSearch: MessageSearchServiceProtocol {
    typealias Source = (id: String, name: String, messages: [TimelineMessage])

    var results: [MessageSearchResult] = []
    var isSearching = false
    var hasMore = false
    var totalCount: Int?
    @ObservationIgnored private let source: () -> [Source]

    init(source: @escaping () -> [Source]) { self.source = source }

    func search(term: String, filter: MessageSearchFilter?) async throws {
        let matcher = EastAsianSearch(term)
        results = source().flatMap { room in
            room.messages.reversed().lazy
                .filter { !$0.isSystemEvent && ($0.body.localizedStandardContains(term) || matcher?.match($0.body) != nil) }
                .prefix(20)
                .map {
                    MessageSearchResult(
                        eventId: $0.eventID, roomId: room.id, roomName: room.name, sender: $0.senderID,
                        senderDisplayName: $0.isOutgoing ? "You" : $0.senderDisplayName, body: $0.body,
                        timestamp: $0.timestamp, highlights: [term]
                    )
                }
        }
        .sorted { $0.timestamp > $1.timestamp }
        totalCount = results.count
    }

    func loadMore() async throws {}
    func cancel() {}
}
