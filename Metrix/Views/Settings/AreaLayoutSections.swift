// AreaLayoutSections.swift
//
// The size and spacing of every part of the app, each beside the part itself
// with sample content.

import RelayInterface
import SwiftUI

extension UIArea {
    /// Those this platform has.
    static var shown: [UIArea] {
        #if os(iOS)
        allCases
        #else
        allCases.filter { $0 != .header && $0 != .sendMenu }
        #endif
    }

    var title: LocalizedStringKey {
        switch self {
        case .list: "List Details"
        case .pins: "Pinned Conversations"
        case .search: "Search and Directory"
        case .header: "Conversation Header"
        case .compose: "Message Field"
        case .sendMenu: "Send Button"
        case .message: "Message Details"
        case .reactions: "Reactions"
        case .media: "Media and Files"
        case .info: "Conversation Info"
        case .spaces: "Spaces"
        case .calls: "Calls"
        case .banners: "Banners and Notices"
        case .pages: "Sheets and Settings"
        }
    }

    var symbol: String {
        switch self {
        case .list: "list.bullet.rectangle"
        case .pins: "pin.fill"
        case .search: "magnifyingglass"
        case .header: "person.crop.rectangle"
        case .compose: "character.cursor.ibeam"
        case .sendMenu: "arrow.up.circle.fill"
        case .message: "text.bubble"
        case .reactions: "face.smiling"
        case .media: "photo"
        case .info: "info.circle"
        case .spaces: "square.grid.2x2"
        case .calls: "phone"
        case .banners: "bell.badge"
        case .pages: "rectangle.portrait"
        }
    }
}

struct AreaLayoutSections: View {
    let area: UIArea

    var body: some View {
        Section {
            LayoutSlider("Element Size", area.sizeSetting)
            LayoutSlider("Spacing", area.gapSetting)
        }
        #if os(iOS)
        if area == .spaces {
            Section {
                LayoutToggle("Show Unread Badges", .spaceBadges)
                LayoutToggle("Show Spaces Grabber", .showHandle)
                if AppearanceLayout.shared[.showHandle] {
                    LayoutSlider("Grabber Width", .handleWidth)
                    LayoutToggle("Haptic Feedback", .handleHaptics)
                }
            }
        }
        if area == .header {
            Section {
                LayoutToggle("Glass Behind Title", .titleGlass)
                LayoutToggle("Show Title Chevron", .titleChevron)
                LayoutSlider("Maximum Title Width", .titleWidth)
                ConversationBackdropPicker()
                LayoutSlider("Conversation Top Fade", .headerFade)
                if AppearanceLayout.shared[.headerFade] > 0 {
                    LayoutSlider("Fade Length", .fadeLength)
                }
            }
        }
        let extra: [LayoutValue] = area == .header ? [.headerFade, .fadeLength, .titleWidth] : (area == .spaces ? [.handleWidth] : [])
        let flags: [LayoutFlag] = area == .header ? [.titleGlass, .titleChevron] : (area == .spaces ? [.spaceBadges, .showHandle, .handleHaptics] : [])
        LayoutReset(values: [area.sizeSetting, area.gapSetting] + extra, flags: flags)
        #else
        LayoutReset(values: [area.sizeSetting, area.gapSetting])
        #endif
    }
}

/// What has no page of its own, and the way back for all of it.
struct WholeAppLayoutSection: View {
    @State private var isConfirming = false

    var body: some View {
        Section {
            LayoutSlider("Corners of Cards and Fields", .corners)
            Button("Reset All Sizes and Spacing", role: .destructive) { isConfirming = true }
                .accessibilityIdentifier("layout.resetAll")
                .confirmationDialog("Reset all sizes and spacing?", isPresented: $isConfirming, titleVisibility: .visible) {
                    Button("Reset", role: .destructive) {
                        for value in LayoutValue.allCases { AppearanceLayout.shared.set(value.standard, for: value) }
                        for flag in LayoutFlag.allCases { AppearanceLayout.shared.set(true, for: flag) }
                    }
                }
        } header: {
            Text("Whole App")
        } footer: {
            #if os(iOS)
            Text("With iCloud settings sync on, sizes and spacing are shared among your iPhones and iPads. Your Macs keep their own.")
            #else
            Text("With iCloud settings sync on, sizes and spacing are shared among your Macs. Your iPhones and iPads keep their own.")
            #endif
        }
    }
}

#if os(macOS)
/// One part at a time, so the page stays short.
struct AreaLayoutBrowser: View {
    @State private var area = UIArea.compose

    var body: some View {
        Section("Everything Else") {
            Picker("Part of the App", selection: $area) {
                ForEach(UIArea.shown) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier("layout.area")
            AreaPreview(area: area).id(area)
        }
        AreaLayoutSections(area: area)
    }
}
#endif

// MARK: - Previews

/// The part itself with sample content, out of reach of taps and VoiceOver.
struct AreaPreview: View {
    let area: UIArea
    @State private var service = PreviewMatrixService()
    @State private var offline: PreviewMatrixService = {
        let service = PreviewMatrixService()
        service.syncState = .offline
        service.isNetworkConnected = false
        return service
    }()
    @State private var compose = ComposeViewModel()
    @State private var info = TimelineInspectorViewModel.preview()
    @State private var call: PreviewCallViewModel = {
        let model = PreviewCallViewModel()
        model.state = .connected
        model.isLocalMicrophoneEnabled = true
        model.participants = [
            CallParticipant(id: "@mina:example.org", displayName: "Mina Park", isCameraEnabled: false,
                            isMicrophoneEnabled: true, isSpeaking: true),
        ]
        return model
    }()
    @State private var pinnedOrder = PinnedOrder()
    @State private var pinnedWidth: CGFloat = 0

    var body: some View {
        content
            .environment(\.matrixService, area == .banners ? offline : service)
            .frame(maxWidth: .infinity)
            .frame(height: height, alignment: .top)
            .background(.background)
            .clipShape(.rect(cornerRadius: 20))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// Tall pages are cut off at the bottom; the rest is as tall as it is.
    private var height: CGFloat? {
        switch area {
        case .info, .calls: 260
        default: nil
        }
    }

    @ViewBuilder
    private var content: some View {
        switch area {
        case .list:
            VStack(spacing: 0) {
                ForEach(service.rooms.prefix(2)) { RoomListRow(room: $0, space: nil) }
            }
            .padding(10)
        case .pins:
            PinnedRooms(rooms: Array(service.rooms.filter { !$0.isSpace }.prefix(2)), style: .messages,
                        spaces: SpaceMarks([], mark: .off), order: $pinnedOrder, selectedRoomId: .constant(nil),
                        width: $pinnedWidth) { _ in EmptyView() }
        case .search:
            VStack(alignment: .leading, spacing: area.gap(10)) {
                Label("Search", systemImage: "magnifyingglass").foregroundStyle(.secondary)
                ForEach(service.rooms.prefix(2)) { room in
                    HStack(spacing: area.gap(10)) {
                        AvatarView(name: room.name, mxcURL: nil, size: area.size(32), symbol: room.avatarSymbol)
                        VStack(alignment: .leading) {
                            Text(room.name).lineLimit(1)
                            RoomPreviewLine(room: room)
                        }
                    }
                }
            }
            .padding(area.gap(12))
        case .header:
            #if os(iOS)
            VStack(spacing: 2) {
                if AppearanceLayout.shared[LayoutFlag.headerPicture], let room = Self.friend {
                    ContactAvatarView(room: room, size: AppearanceLayout.shared[LayoutValue.headerPicture])
                }
                if let room = Self.friend {
                    ConversationNamePill(room: room)
                        .frame(maxWidth: AppearanceLayout.shared[.titleWidth])
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity)
            .background {
                ZStack {
                    Color.accentColor.opacity(0.2)
                    ConversationHeaderFade()
                        .frame(height: AppearanceLayout.shared[.fadeLength])
                        .frame(maxHeight: .infinity, alignment: .top)
                }
            }
            #endif
        case .compose:
            ComposeBar(compose: compose, onSend: {}, onAttach: { _ in }, onSendVoice: { _ in true })
                .padding(12)
        case .sendMenu:
            #if os(iOS)
            SendButtonLabel()
                .accessibilityLabel("Send")
            .padding(16)
            #endif
        case .message:
            conversation([Self.reply])
        case .reactions:
            conversation([Self.liked])
        case .media:
            conversation([Self.file, Self.voice])
        case .info:
            InspectorGeneralTab(viewModel: info)
                .mask {
                    LinearGradient(stops: [.init(color: .black, location: 0.82), .init(color: .clear, location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                }
        case .spaces:
            HStack(spacing: area.gap(16)) {
                AvatarView(name: Self.space.name, mxcURL: nil, size: area.size(48), symbol: "square.grid.2x2.fill")
                VStack(alignment: .leading, spacing: area.gap(4)) {
                    Text(Self.space.name).font(.headline)
                    Text(Self.space.topic ?? "").font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                #if os(iOS)
                if AppearanceLayout.shared[.spaceBadges] {
                    Text("3").font(.caption.bold()).foregroundStyle(.white)
                        .padding(6).background(Color.accentColor, in: .circle)
                }
                #endif
            }
            .padding(area.gap(14))
            #if os(iOS)
            .overlay(alignment: .bottom) {
                if AppearanceLayout.shared[.showHandle] {
                    Capsule().fill(.secondary.opacity(0.6))
                        .frame(width: AppearanceLayout.shared[.handleWidth], height: 5)
                }
            }
            #endif
        case .calls:
            // The whole screen of a call, small: its controls are at the bottom.
            CallView(viewModel: call, onDismiss: {})
                .frame(width: 360, height: 520)
                .scaleEffect(0.5, anchor: .top)
                .frame(width: 180, height: 260, alignment: .top)
        case .banners:
            OfflineBanner().padding(12)
        case .pages:
            VStack(alignment: .leading, spacing: area.gap(14)) {
                Text("App Icon").font(.subheadline).foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: area.size(48)), spacing: area.gap(10))],
                          spacing: area.gap(12)) {
                    ForEach(AppIconChoice.colorful.prefix(4)) { choice in
                        AppIconPreview(choice: choice, size: area.size(48))
                    }
                }
            }
            .padding(area.gap(14))
        }
    }

    private func conversation(_ messages: [TimelineMessage]) -> some View {
        VStack(spacing: 6) {
            ForEach(messages) { MessageView(message: $0, showSenderName: !$0.isOutgoing) }
        }
        .padding(.horizontal, AppearanceLayout.shared[.margin])
        .padding(.vertical, 16)
    }

    private static var friend: RoomSummary? { PreviewMatrixService.sampleRooms.first { $0.isDirect } }
    private static let space = RoomSummary(id: "!space-work:matrix.org", name: "Design", topic: "Drawings and plans", isSpace: true)
    private static let reply = TimelineMessage(
        id: "area-1", senderID: "@mina:example.org", senderDisplayName: "Mina Park", body: "Yes, at ten by the river.",
        timestamp: .now, isOutgoing: false,
        replyDetail: .init(eventID: "area-0", senderID: "@me:example.org", senderDisplayName: "Me", body: "Coffee tomorrow?"))
    private static let liked = TimelineMessage(
        id: "area-2", senderID: "@mina:example.org", senderDisplayName: "Mina Park", body: "The drawings are ready!",
        timestamp: .now, isOutgoing: false,
        reactions: [
            .init(key: "\u{1F44D}", count: 3, senderIDs: ["@a:example.org"], highlightedByCurrentUser: true),
            .init(key: "\u{1F389}", count: 1, senderIDs: ["@b:example.org"], highlightedByCurrentUser: false),
        ])
    private static let file = TimelineMessage(
        id: "area-3", senderID: "@mina:example.org", senderDisplayName: "Mina Park", body: "Plan.pdf",
        timestamp: .now, isOutgoing: false, kind: .file,
        mediaInfo: .init(mxcURL: "", filename: "Plan.pdf", mimetype: "application/pdf", size: 482_000))
    private static let voice = TimelineMessage(
        id: "area-4", senderID: "@me:example.org", body: "Voice message", timestamp: .now, isOutgoing: true, kind: .audio,
        mediaInfo: .init(mxcURL: "", filename: "voice.ogg", mimetype: "audio/ogg", duration: 14, isVoiceMessage: true,
                         waveform: (0..<40).map { UInt16(200 + ($0 * 173) % 800) }))
}
