#if os(macOS)
import SwiftUI
import RelayInterface
import class RelayKit.MatrixService

private struct DetachRoomKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var detachRoom: (() -> Void)? {
        get { self[DetachRoomKey.self] }
        set { self[DetachRoomKey.self] = newValue }
    }
}

/// Only an opaque identifier is passed to the window system. The selected
/// room, draft and live timeline stay in memory for the current account.
@MainActor @Observable
final class RoomWindowSession: Identifiable {
    let id = UUID()
    let owner: String
    let roomID: String
    @ObservationIgnored weak var service: (any MatrixServiceProtocol)?
    let model: any TimelineViewModelProtocol
    let drafts: ComposeDraftStore
    var jump: SearchJump?
    private let lookup = TimelineRoomLookup()

    // A new message changes the room list for every window. Reuse the last
    // position only while its ID matches, including after a reorder or leave.
    func summary(in rooms: [RoomSummary]) -> RoomSummary? {
        lookup.summary(roomID, in: rooms)
    }

    init(owner: String, roomID: String, service: any MatrixServiceProtocol,
         model: any TimelineViewModelProtocol, drafts: ComposeDraftStore) {
        self.owner = owner
        self.roomID = roomID
        self.service = service
        self.model = model
        self.drafts = drafts
    }

    func joinedRoom(in service: any MatrixServiceProtocol) -> RoomSummary? {
        guard matches(service), let room = summary(in: service.rooms),
              room.membership == .joined, !room.isSpace else { return nil }
        return room
    }

    private func matches(_ service: any MatrixServiceProtocol) -> Bool {
        self.service === service && service.authState == .loggedIn(userId: owner)
    }
}

@MainActor @Observable
final class RoomWindows {
    static let shared = RoomWindows()
    @ObservationIgnored private var keyID: UUID?

    func focus(_ id: UUID, active: Bool) {
        if active { keyID = id }
        else if keyID == id { keyID = nil }
    }

    func focusedRoom(in service: any MatrixServiceProtocol) -> String? {
        guard let keyID, let session = sessions[keyID], session.joinedRoom(in: service) != nil else { return nil }
        return session.roomID
    }
    private(set) var sessions: [UUID: RoomWindowSession] = [:]

    func existing(_ room: String, in service: any MatrixServiceProtocol) -> RoomWindowSession? {
        sessions.values.first { $0.roomID == room && $0.joinedRoom(in: service) != nil }
    }

    func register(_ session: RoomWindowSession, in service: any MatrixServiceProtocol) -> UUID? {
        guard session.joinedRoom(in: service) != nil else { return nil }
        if let existing = existing(session.roomID, in: service) { return existing.id }
        sessions[session.id] = session
        // Pin the existing VM before the main view relinquishes its selection.
        (service as? MatrixService)?.trackTimeline(session.id, roomId: session.roomID)
        return session.id
    }

    func close(_ id: UUID) {
        focus(id, active: false)
        // The environment may already represent another account at dismissal.
        let session = sessions.removeValue(forKey: id)
        (session?.service as? MatrixService)?.trackTimeline(id, roomId: nil)
    }
}

struct RoomWindow: View {
    let id: UUID?
    @Environment(\.matrixService) private var service
    @Environment(\.controlActiveState) private var activity
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var actions = AppActions()
    @State private var focus: String?
    @State private var thread: String?

    var body: some View {
        Group {
            if let id, let session = RoomWindows.shared.sessions[id],
               let room = session.joinedRoom(in: service) {
                conversation(session, room: room)
                    .navigationTitle(room.name)
                    .environment(\.composeDraftStore, session.drafts)
                    .environment(actions)
            } else {
                Color.clear.task {
                    if let id { dismissWindow(id: "room", value: id) }
                    else { dismissWindow() }
                }
            }
        }
        .frame(minWidth: 340, minHeight: 340)
        .onChange(of: activity, initial: true) {
            if let id { RoomWindows.shared.focus(id, active: activity == .key) }
        }
        .onDisappear {
            if let id { RoomWindows.shared.close(id) }
        }
    }

    private func conversation(_ session: RoomWindowSession, room: RoomSummary) -> some View {
        @Bindable var session = session
        return TimelineView(roomId: room.id, roomName: room.name, roomAvatarURL: room.avatarURL,
                            viewModel: session.model, focusedMessageId: $focus, searchJump: $session.jump,
                            isOneToOne: room.isOneToOne, onOpenThread: { thread = $0 })
            .inspector(isPresented: Binding(get: { thread != nil }, set: { if !$0 { thread = nil } })) {
                if let thread {
                    ThreadPanel(roomId: room.id, rootEventId: thread) { self.thread = nil }.id(thread)
                }
            }
    }
}
#endif
