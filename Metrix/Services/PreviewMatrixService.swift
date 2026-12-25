// Copyright 2026 Link Dupont
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import RelayInterface
import RelayKit

/// A mock implementation of ``MatrixServiceProtocol`` for use in SwiftUI previews.
///
/// Returns static sample data for rooms, members, devices, and directory search results.
/// All mutating operations are no-ops (or operate only on the in-memory sample data).
/// ``DemoMatrixService`` builds the demo on it.
@Observable
class PreviewMatrixService: MatrixServiceProtocol {
    let activityLog: any ActivityLogProtocol = PreviewActivityLog()
    var authState: AuthState = .loggedIn(userId: "@preview:matrix.org")
    var syncState: SyncState = .running
    func requestRefresh() async -> Bool { syncState == .running && isNetworkConnected }
    var rooms: [RoomSummary] = PreviewMatrixService.sampleRooms
    var spaces: [RoomSummary] = PreviewMatrixService.sampleSpaces
    var isSyncing: Bool { false }
    var hasLoadedRooms: Bool = true
    var isNetworkConnected: Bool = true
    var isSyncStopOverdue = false
    var isReconnecting: Bool = false
    var isSessionVerified: Bool = true
    var hasCheckedVerificationState: Bool = true
    var pendingVerificationRequest: IncomingVerificationRequest?
    var shouldPresentVerificationSheet: Bool = false
    var pendingDeepLink: MatrixURI?

    init() {
        PendingRoomLeaves.shared.observe(self) { [weak self] in self?.hideLeavingRooms() }
        #if DEBUG
        #if os(iOS) && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-metrix-pin-fixture") {
            if ProcessInfo.processInfo.arguments.contains("-metrix-reset-pin-fixture") {
                UserDefaults.standard.removeObject(forKey: PinnedPerson.key("@preview:matrix.org"))
            }
            rooms.first { $0.id == "!bob:matrix.org" }?.directUserId = "@bob:matrix.org"
        }
        if ProcessInfo.processInfo.arguments.contains("-metrix-reader-fixture") {
            loadTimeline = PreviewTimelineViewModel(messages: [], isLoading: true)
        }
        #endif
        // Lets a test start on the welcome page without a keychain or server.
        let environment = ProcessInfo.processInfo.environment
        if environment["METRIX_TEST_UNVERIFIED"] == "1" { isSessionVerified = false }
        if environment["METRIX_TEST_OFFLINE"] == "1" { syncState = .offline }
        if environment["METRIX_TEST_SIGNED_OUT"] == "1" { authState = .loggedOut }
        if let count = environment["METRIX_TEST_ROOMS"].flatMap(Int.init) { startLoad(rooms: count) }
        #endif
    }

    #if DEBUG
    private var loadTimeline: PreviewTimelineViewModel?

    /// A large account with messages arriving all the time, to profile with:
    /// twenty a second, the open conversation's own every half second.
    private func startLoad(rooms count: Int) {
        rooms += (0..<count).map { number in
            RoomSummary(id: "!load\(number):example.org", name: "Load \(number)", lastAuthor: "Mina",
                        lastMessage: AttributedString("Message \(number)"),
                        lastMessageTimestamp: .now.addingTimeInterval(-Double(number) * 60),
                        parentSpaceIds: spaces.isEmpty ? [] : [spaces[number % spaces.count].id])
        }
        let timeline = PreviewTimelineViewModel()
        func message(_ number: Int, _ time: Date) -> TimelineMessage {
            let mine = number.isMultiple(of: 5)
            return TimelineMessage(id: "$load\(number)", senderID: mine ? "@preview:matrix.org" : "@mina:matrix.org",
                                   senderDisplayName: mine ? "You" : "Mina",
                                   body: String(repeating: "Message \(number) with some words. ", count: 1 + number % 6),
                                   timestamp: time, isOutgoing: mine)
        }
        timeline.messages = (0..<2_000).map { message($0, .now.addingTimeInterval(Double($0 - 2_000) * 30)) }
        timeline.messagesVersion &+= 1
        loadTimeline = timeline
        Task { [weak self] in
            for tick in 0... {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self else { return }
                let room = self.rooms[(tick * 37) % self.rooms.count]
                room.lastMessage = AttributedString("Tick \(tick)")
                room.lastMessageTimestamp = .now
                if tick.isMultiple(of: 10) {
                    timeline.messages.append(message(2_000 + tick, .now))
                    timeline.messagesVersion &+= 1
                }
            }
        }
    }
    #endif

    func restoreSession() async {}
    func login(username: String, password: String, homeserver: String) async {}
    func startOAuthLogin(
        homeserver: String,
        openURL: @escaping @concurrent @Sendable (URL) async throws -> URL
    ) async throws {}
    func logout() async {}
    func signOutAndResetLocalData() async {}
    func clearLocalData() async {}
    func startSyncIfNeeded() {}
    func donateOutgoingInteraction(roomId: String) {}
    func userId() -> String? { "@preview:matrix.org" }
    #if DEBUG && os(iOS) && targetEnvironment(simulator)
    private var fixturePhotos: [String: NSImage] = [:]

    func prewarmTimelines(roomIds: [String]) async {
        guard ProcessInfo.processInfo.arguments.contains("-metrix-prepare-fixture"),
              roomIds.contains("!seoul:example.org"), roomIds.contains("!design:matrix.org"),
              let loadTimeline else { return }
        await loadTimeline.loadTimeline()
        // Only an already populated timeline can supply this row at selection.
        guard !Task.isCancelled, !loadTimeline.messages.isEmpty else { return }
        loadTimeline.messages[loadTimeline.messages.count - 1].body = "Prepared message 40"
        loadTimeline.messagesVersion &+= 1
    }

    func cachedAvatar(mxcURL: String) -> NSImage? { fixturePhotos[mxcURL] }
    #endif

    func avatarThumbnail(mxcURL: String, size: CGFloat) async -> NSImage? {
        #if DEBUG && os(iOS) && targetEnvironment(simulator)
        if ["mxc://example.org/wide-avatar", "mxc://example.org/reader-photo"].contains(mxcURL) {
            if let image = fixturePhotos[mxcURL] { return image }
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return nil }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let photo = UIGraphicsImageRenderer(size: CGSize(width: 1600, height: 240), format: format).image { context in
                UIColor.magenta.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 1600, height: 240))
            }
            fixturePhotos[mxcURL] = photo
            return photo
        }
        #endif
        return nil
    }
    var draftLoader: (() async -> String?)?
    var draftSaver: ((String) async -> Void)?
    func loadDraft(roomId: String) async -> String? { await draftLoader?() }
    func saveDraft(roomId: String, text: String) async { await draftSaver?(text) }

    func makeTimelineViewModel(roomId: String) -> (any TimelineViewModelProtocol)? {
        #if DEBUG
        if let loadTimeline { return loadTimeline }
        #endif
        return PreviewTimelineViewModel()
    }
    func makeThreadTimelineViewModel(roomId: String) -> (any TimelineViewModelProtocol)? {
        PreviewTimelineViewModel()
    }
    func suspendTimeline(roomId: String) {}
    func resumeTimeline(roomId: String) async {}
    func joinRoom(idOrAlias: String, via: [String]) async throws -> String { idOrAlias }
    func joinRoom(idOrAlias: String) async throws {}
    func acceptInvite(roomId: String) async throws {
        if let index = rooms.firstIndex(where: { $0.id == roomId }) {
            rooms[index].membership = .joined
        }
    }
    func declineInvite(roomId: String) async throws {
        rooms.removeAll { $0.id == roomId }
    }
    func createRoom(options: CreateRoomOptions) async throws -> String { "!new:matrix.org" }
    func createDirectMessage(userId: String) async throws -> String { "!dm:matrix.org" }
    func makeRoomDirectoryViewModel() -> (any RoomDirectoryViewModelProtocol)? { PreviewRoomDirectoryViewModel() }
    func makeMessageSearchService() -> (any MessageSearchServiceProtocol)? { nil }
    func makeRoomPreviewViewModel(roomId: String, via: [String]) -> (any RoomPreviewViewModelProtocol)? {
        PreviewRoomPreviewViewModel(roomId: roomId)
    }
    var previewSpaceChildren: [SpaceChild]?

    func makeSpaceHierarchyViewModel(spaceId: String) -> (any SpaceHierarchyViewModelProtocol)? {
        let model = PreviewSpaceHierarchyViewModel(children: previewSpaceChildren ?? PreviewSpaceHierarchyViewModel.sampleChildren)
        if let selected = spaces.first(where: { $0.id == spaceId }) {
            model.spaceName = selected.name
            model.spaceTopic = selected.topic
            model.spaceAvatarURL = selected.avatarURL
        }
        return model
    }
    @ObservationIgnored private var leavingRooms: [RoomSummary] = []

    /// Keeps conversations out of the list while leaving them can be undone.
    private func hideLeavingRooms() {
        let hidden = PendingRoomLeaves.shared.hiddenRooms(account: userId())
        rooms += leavingRooms.filter { !hidden.contains($0.id) }
        leavingRooms = (leavingRooms + rooms).filter { hidden.contains($0.id) }
        rooms.removeAll { hidden.contains($0.id) }
    }

    func leaveRoom(id: String) async throws {
        leavingRooms.removeAll { $0.id == id }
        rooms.removeAll { $0.id == id }
    }
    func leaveSpace(spaceId: String) async throws -> [LeaveSpaceChild] {
        [
            LeaveSpaceChild(roomId: "!general:matrix.org", name: "General", memberCount: 42),
            LeaveSpaceChild(roomId: "!design:matrix.org", name: "Design", memberCount: 15),
            LeaveSpaceChild(roomId: "!admin:matrix.org", name: "Admin", isLastOwner: true, memberCount: 3)
        ]
    }
    func confirmLeaveSpace(spaceId: String, roomIds: [String]) async throws {
        spaces.removeAll { $0.id == spaceId }
        for id in roomIds {
            rooms.removeAll { $0.id == id }
        }
    }
    func setFavourite(roomId: String, isFavourite: Bool) async throws {
        if let room = rooms.first(where: { $0.id == roomId }) {
            room.isFavourite = isFavourite
        }
    }
    func sendTypingNotice(roomId: String, isTyping: Bool) async {}
    func markAsRead(roomId: String, sendPublicReceipt: Bool) async {
        if let room = rooms.first(where: { $0.id == roomId }) {
            room.notificationCount = 0
            room.highlightCount = 0
        }
    }
    func fullyReadEventId(roomId: String) async -> String? { nil }
    func roomDetails(roomId: String) async -> RoomDetails? {
        guard let summary = (rooms + spaces).first(where: { $0.id == roomId }) else { return nil }
        return RoomDetails(
            id: summary.id,
            name: summary.name,
            topic: "A place for the team to collaborate and share ideas.",
            avatarURL: summary.avatarURL,
            isEncrypted: !summary.isDirect,
            isPublic: false,
            isDirect: summary.isDirect,
            canonicalAlias: "#\(summary.name.lowercased().replacing(" ", with: "-")):matrix.org",
            memberCount: 5,
            members: [
                RoomMemberDetails(
                    userId: "@alice:matrix.org", displayName: "Alice Smith",
                    role: .administrator, powerLevel: 100, isCreator: true
                ),
                RoomMemberDetails(
                    userId: "@bob:matrix.org", displayName: "Bob Chen",
                    role: .moderator, powerLevel: 50
                ),
                RoomMemberDetails(userId: "@charlie:matrix.org", displayName: "Charlie Davis"),
                RoomMemberDetails(userId: "@diana:matrix.org", displayName: "Diana Evans"),
                RoomMemberDetails(userId: "@preview:matrix.org", displayName: "You")
            ],
            pinnedEventIds: summary.pinnedEventIds,
            joinRule: "invite",
            historyVisibility: "shared"
        )
    }

    func roomMembers(roomId: String) async -> [RoomMemberDetails] {
        #if DEBUG && os(iOS) && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-metrix-reader-fixture") {
            try? await Task.sleep(for: .milliseconds(250))
            return [RoomMemberDetails(userId: "@reader:example.org", displayName: "Reader", avatarURL: "mxc://example.org/reader-photo")]
        }
        #endif
        return await roomDetails(roomId: roomId)?.members ?? []
    }

    func pinnedMessages(roomId: String) async -> [TimelineMessage] {
        guard let summary = rooms.first(where: { $0.id == roomId }),
              summary.hasPinnedMessages else { return [] }
        return [
            TimelineMessage(
                id: "$pinned1",
                senderID: "@alice:matrix.org",
                senderDisplayName: "Alice Smith",
                body: "Please read the project guidelines before contributing: https://wiki.example.org/guidelines",
                timestamp: .now.addingTimeInterval(-86400 * 7),
                isOutgoing: false
            ),
            TimelineMessage(
                id: "$pinned2",
                senderID: "@bob:matrix.org",
                senderDisplayName: "Bob Chen",
                body: "Next team meeting is **Wednesday at 3 PM UTC**. Don't forget!",
                timestamp: .now.addingTimeInterval(-86400 * 2),
                isOutgoing: false
            )
        ]
    }

    func mediaContent(mxcURL: String, mediaSourceJSON: String?) async -> Data? {
        #if DEBUG && os(iOS) && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-metrix-gallery-fixture"), mxcURL.hasPrefix("mxc://demo/") {
            return DemoArt.data(for: mxcURL)
        }
        if mxcURL == "mxc://example.org/animated", ProcessInfo.processInfo.arguments.contains("-metrix-webp-fixture") {
            return Data(base64Encoded: "UklGRoQAAABXRUJQVlA4WAoAAAACAAAAAQAAAQAAQU5JTQYAAAD/////AABBTk1GKAAAAAAAAAAAAAEAAAEAAHgAAABWUDhMEAAAAC8BQAAAB1Cy/kf/AxHR/wBBTk1GKAAAAAAAAAAAAAEAAAEAAPAAAABWUDhMEAAAAC8BQAAAB1Dk/kf/AxHR/wA=")
        }
        #endif
        return nil
    }
    func mediaThumbnail(mxcURL: String, mediaSourceJSON: String?, width: UInt64, height: UInt64) async -> Data? {
        #if DEBUG && os(iOS) && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-metrix-gallery-fixture") { return DemoArt.data(for: mxcURL) }
        if mxcURL == "mxc://example.org/animated" { return await mediaContent(mxcURL: mxcURL, mediaSourceJSON: nil) }
        #endif
        return nil
    }
    func userDisplayName() async -> String? { "John Appleseed" }
    func setDisplayName(_ name: String) async throws {}
    func userAvatarURL() async -> String? { nil }
    func uploadUserAvatar(mimeType: String, data: Data) async throws {}
    func removeUserAvatar() async throws {}
    func homeserverAddress() -> String? { "https://matrix.org" }
    func deviceId() -> String? { "PREVIEW_DEVICE" }

    func getDefaultNotificationMode(isOneToOne: Bool) async throws -> DefaultNotificationMode {
        isOneToOne ? .allMessages : .mentionsAndKeywordsOnly
    }
    func setDefaultNotificationMode(isOneToOne: Bool, mode: DefaultNotificationMode) async throws {}
    func hasConsistentNotificationSettings() async throws -> Bool { true }
    func fixInconsistentNotificationSettings() async throws {}
    var customNotificationRoomIds: [String] = []
    func roomsWithCustomNotificationSettings() async throws -> [String] { customNotificationRoomIds }
    func isCallNotificationEnabled() async throws -> Bool { true }
    func setCallNotificationEnabled(_ enabled: Bool) async throws {}
    func isInviteNotificationEnabled() async throws -> Bool { true }
    func setInviteNotificationEnabled(_ enabled: Bool) async throws {}
    func isRoomMentionEnabled() async throws -> Bool { true }
    func setRoomMentionEnabled(_ enabled: Bool) async throws {}
    func isUserMentionEnabled() async throws -> Bool { true }
    func setUserMentionEnabled(_ enabled: Bool) async throws {}
    func getNotificationKeywords() async throws -> [String] { ["matrix", "relay"] }
    func addNotificationKeyword(_ keyword: String) async throws {}
    func removeNotificationKeyword(_ keyword: String) async throws {}
    func getRoomNotificationMode(roomId: String) async throws -> RelayInterface.RoomNotificationMode? { nil }
    func setRoomNotificationMode(roomId: String, mode: RelayInterface.RoomNotificationMode) async throws {}
    func restoreDefaultRoomNotificationMode(roomId: String) async throws {}
    func setMemberPowerLevel(roomId: String, userId: String, powerLevel: Int64) async throws {}
    func updatePowerLevelSettings(roomId: String, from old: RoomPowerLevelSettings, to new: RoomPowerLevelSettings) async throws {}
    func updateJoinRule(roomId: String, rule: String) async throws {}
    func updateHistoryVisibility(roomId: String, visibility: String) async throws {}
    func updateRoomVisibility(roomId: String, isPublic: Bool) async throws {}
    func isRoomInDirectory(roomId: String) async throws -> Bool { false }
    func kickMember(roomId: String, userId: String, reason: String?) async throws {}
    func banMember(roomId: String, userId: String, reason: String?) async throws {}
    func unbanMember(roomId: String, userId: String) async throws {}
    func isUserIgnored(userId: String) async throws -> Bool { false }
    func ignoreUser(userId: String) async throws {}
    func reportContent(roomId: String, eventId: String, reason: String?) async throws {}
    func reportRoom(roomId: String, reason: String) async throws {}
    func accountManagementURL(action: AccountAction?) async throws -> String? { nil }
    func unignoreUser(userId: String) async throws {}
    func inviteUser(roomId: String, userId: String) async throws {}
    func setRoomName(roomId: String, name: String) async throws {}
    func setRoomTopic(roomId: String, topic: String) async throws {}
    func uploadRoomAvatar(roomId: String, mimeType: String, data: Data) async throws {}
    func removeRoomAvatar(roomId: String) async throws {}
    func updateCanonicalAlias(roomId: String, alias: String?, altAliases: [String]) async throws {}
    func publishRoomAlias(roomId: String, alias: String) async throws -> Bool { true }
    func removeRoomAlias(roomId: String, alias: String) async throws -> Bool { true }
    func isRoomAliasAvailable(alias: String) async throws -> Bool { true }
    func editableSpaces() async -> [EditableSpace] {
        [
            EditableSpace(roomId: "!space-work:matrix.org", name: "Work"),
            EditableSpace(roomId: "!space-eng:matrix.org", name: "Engineering"),
            EditableSpace(roomId: "!space-friends:matrix.org", name: "Friends")
        ]
    }
    func addChildToSpace(childId: String, spaceId: String) async throws {}
    func removeChildFromSpace(childId: String, spaceId: String) async throws {}

    func makeSessionVerificationViewModel(acceptingIncomingRequest: Bool) async throws -> (any SessionVerificationViewModelProtocol)? {
        PreviewSessionVerificationViewModel()
    }

    func makeCallViewModel(roomId: String) async -> (any CallViewModelProtocol)? {
        PreviewCallViewModel()
    }

    func callCredentials(for roomId: String) async throws -> (livekitURL: String, token: String, sfuServiceURL: String) {
        // Simulate a brief credential fetch; previews never actually connect.
        try? await Task.sleep(for: .milliseconds(500))
        return (livekitURL: "wss://preview.livekit.example.com", token: "preview-jwt-token", sfuServiceURL: "https://preview.livekit.example.com")
    }

    func declinePendingVerificationRequest() async {
        pendingVerificationRequest = nil
    }

    func isCurrentSessionVerified() async -> Bool { true }
    func encryptionState() async -> EncryptionStatus { EncryptionStatus(backupEnabled: true, recovery: .enabled) }
    func hasDevicesToVerifyAgainst() async throws -> Bool { false }
    func recoverWithKey(_ recoveryKey: String) async throws {}

    func getDevices() async throws -> [DeviceInfo] {
        [
            DeviceInfo(
                id: "ABCDEF1234", displayName: "Metrix · Work",
                lastSeenIP: "203.0.113.42",
                lastSeenTimestamp: .now.addingTimeInterval(-60),
                isCurrentDevice: true
            ),
            DeviceInfo(
                id: "GHIJKL5678", displayName: "Element (iOS)",
                lastSeenIP: "198.51.100.7",
                lastSeenTimestamp: .now.addingTimeInterval(-3600)
            ),
            DeviceInfo(
                id: "MNOPQR9012", displayName: "Element Web",
                lastSeenIP: "192.0.2.1",
                lastSeenTimestamp: .now.addingTimeInterval(-86400 * 3)
            ),
            DeviceInfo(
                id: "STUVWX3456", displayName: nil,
                lastSeenIP: nil,
                lastSeenTimestamp: .now.addingTimeInterval(-86400 * 30)
            )
        ]
    }

    /// Sample room data used to populate the room list in previews.
    static let sampleRooms: [RoomSummary] = [
        RoomSummary(
            id: "!design:matrix.org",
            name: "Design Team",
            topic: "UI/UX design discussion",
            avatarURL: nil,
            lastAuthor: "Alice",
            lastMessage: try? AttributedString(
                markdown: "Let's **finalize** the mockups tomorrow",
                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            ),
            lastMessageTimestamp: .now.addingTimeInterval(-300),
            notificationCount: 3,
            highlightCount: 1,
            isDirect: false,
            pinnedEventIds: ["$pinned1", "$pinned2"],
            isFavourite: true,
            parentSpaceIds: ["!space-work:matrix.org"]
        ),
        RoomSummary(
            id: "!alice:matrix.org",
            name: "Alice",
            avatarURL: nil,
            lastAuthor: "Alice",
            lastMessage: try? AttributedString(
                markdown: "Sounds good, talk *soon*!",
                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            ),
            lastMessageTimestamp: .now.addingTimeInterval(-7200),
            isDirect: true,
            isFavourite: true,
            parentSpaceIds: ["!space-friends:matrix.org"]
        ),
        RoomSummary(
            id: "!hq:matrix.org",
            name: "Matrix HQ",
            topic: "General discussion on anything related to Matrix",
            avatarURL: nil,
            lastAuthor: nil,
            lastMessage: nil,
            lastMessageTimestamp: nil,
            isDirect: false,
            notificationMode: .mute,
            parentSpaceIds: ["!space-work:matrix.org"]
        ),
        RoomSummary(
            id: "!bob:matrix.org",
            name: "Bob Chen",
            avatarURL: nil,
            lastAuthor: "Charlie",
            lastMessage: AttributedString("Sent an image"),
            lastMessageTimestamp: .now.addingTimeInterval(-86400 * 2),
            notificationCount: 12,
            isDirect: true,
            parentSpaceIds: ["!space-friends:matrix.org"]
        ),
        RoomSummary(
            id: "!invite-eng:matrix.org",
            name: "Engineering",
            topic: "Backend and infra discussions",
            membership: .invited,
            inviterName: "Alice Smith"
        ),
        RoomSummary(
            id: "!invite-dm:matrix.org",
            name: "Diana Evans",
            isDirect: true,
            membership: .invited,
            inviterName: "Diana Evans"
        ),
        RoomSummary(
            id: "!invite-space:matrix.org",
            name: "Open Source",
            topic: "Open source project coordination",
            membership: .invited,
            inviterName: "Alice Smith",
            isSpace: true
        )
    ]

    /// Sample spaces used to populate the space rail in previews.
    static let sampleSpaces: [RoomSummary] = [
        RoomSummary(
            id: "!space-work:matrix.org",
            name: "Work",
            topic: "Work-related rooms",
            isSpace: true
        ),
        RoomSummary(
            id: "!space-eng:matrix.org",
            name: "Engineering",
            topic: "Engineering sub-space",
            isSpace: true,
            parentSpaceIds: ["!space-work:matrix.org"]
        ),
        RoomSummary(
            id: "!space-design:matrix.org",
            name: "Design",
            topic: "Design sub-space",
            isSpace: true,
            parentSpaceIds: ["!space-work:matrix.org"]
        ),
        RoomSummary(
            id: "!space-friends:matrix.org",
            name: "Friends",
            topic: "Personal chat rooms",
            isSpace: true
        )
    ]
}
