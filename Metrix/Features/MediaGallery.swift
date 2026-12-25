// MediaGallery.swift
//
// A room's pictures, videos and files, from the conversation's menu.

import RelayInterface
import RelayKit
import SwiftUI

struct MediaGallery: View {
    let roomId: String
    var onClose: (() -> Void)?
    var onScrollToMessage: ((String) -> Void)?

    private enum Kind: String, CaseIterable {
        case photos = "Photos", videos = "Videos", files = "Files"

        func includes(_ message: TimelineMessage) -> Bool {
            guard message.mediaInfo != nil else { return false }
            return switch self {
            case .photos: message.kind == .image || message.kind == .sticker
            case .videos: message.kind == .video
            case .files: message.kind == .file || message.kind == .audio
            }
        }

        var symbol: String {
            switch self {
            case .photos: "photo.on.rectangle.angled"
            case .videos: "video"
            case .files: "doc"
            }
        }

        var emptyTitle: LocalizedStringKey {
            switch self {
            case .photos: "No Photos"
            case .videos: "No Videos"
            case .files: "No Files"
            }
        }
    }

    @Environment(\.matrixService) private var matrixService
    @Environment(\.dismiss) private var dismiss
    @Environment(\.errorReporter) private var errorReporter
    @State private var unavailable = false
    @State private var timelineAttempt = 0
    @State private var stalled = false
    @State private var viewModel: (any TimelineViewModelProtocol)?
    @State private var neighbourSource = MediaNeighbourSource()
    @State private var mediaReveals = TimelineActions.MediaReveals()
    @State private var kind = Kind.photos
    @State private var isAtEnd = false
    @State private var refresh = 0

    #if DEBUG && os(macOS)
    var observeFiles: (([TimelineMessage]) -> Void)?

    static func filesPreview(roomId: String, model: PreviewTimelineViewModel,
                             observe: @escaping ([TimelineMessage]) -> Void) -> MediaGallery {
        var gallery = MediaGallery(roomId: roomId)
        gallery._viewModel = State(initialValue: model)
        gallery._kind = State(initialValue: .files)
        gallery.observeFiles = observe
        return gallery
    }
    #endif

    private var displayedMessages: [TimelineMessage] {
        (viewModel?.messages ?? []).reversed().filter(kind.includes)
    }

    var body: some View {
        // Share one filtered result between the lazy list and its empty states.
        let messages = displayedMessages
        return RoomPanelFrame(title: "Media", onClose: onClose ?? { dismiss() }) {
            EmptyView()
        } content: {
            ScrollView {
                if errorReporter.needsSignIn, !messages.isEmpty {
                    Label("Sign in again to load uncached attachments.", systemImage: "person.crop.circle.badge.exclamationmark")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.bottom, 8)
                }
                if kind == .photos {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: UIArea.media.gap(6))], spacing: UIArea.media.gap(6)) {
                        ForEach(messages) { GalleryTile(message: $0, refresh: refresh, onScrollToMessage: onScrollToMessage) }
                    }
                    .padding(.horizontal, UIArea.media.gap(16))
                } else {
                    LazyVStack(alignment: .leading, spacing: UIArea.media.gap(16)) {
                        ForEach(messages) { message in
                            VStack(alignment: .leading, spacing: UIArea.media.gap(6)) {
                                switch message.kind {
                                case .video: VideoMessageView(message: message, inGallery: true, refresh: refresh)
                                case .audio: AudioMessageView(message: message, inGallery: true)
                                default: FileMessageView(message: message, inGallery: true)
                                }
                                HStack(spacing: 8) {
                                    Text(MatrixName.short(message.displayName))
                                        .fontWeight(.medium).truncationMode(.middle)
                                    Spacer(minLength: 0)
                                    Text(message.timestamp, format: .dateTime.month().day().hour().minute())
                                        .monospacedDigit().layoutPriority(1)
                                    if let onScrollToMessage {
                                        Button { onScrollToMessage(message.eventID) } label: {
                                            Image(systemName: "text.bubble").frame(width: 44, height: 44)
                                        }
                                        .buttonStyle(.bordered).controlSize(.small)
                                        .accessibilityLabel("Show in conversation")
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .padding(.horizontal, 4)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, UIArea.media.gap(16))
                }
                older
            }
            .refreshable { refresh &+= 1; stalled = false }
            .id(kind)
            .overlay {
                if errorReporter.needsSignIn, messages.isEmpty {
                    ContentUnavailableView {
                        Label("Session expired", systemImage: "person.crop.circle.badge.exclamationmark")
                    } actions: { SignInAgainButton().buttonStyle(.borderedProminent) }
                } else if unavailable {
                    ContentUnavailableView {
                        Label("Media Unavailable", systemImage: "photo.on.rectangle.angled")
                    } actions: { Button("Try Again") { timelineAttempt &+= 1 } }
                } else if viewModel?.hasReachedStart == true, messages.isEmpty {
                    ContentUnavailableView(kind.emptyTitle, systemImage: kind.symbol,
                        description: Text("What people share in this conversation shows up here."))
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                kindPicker
                    .padding(.horizontal, UIArea.media.gap(16))
                    .padding(.vertical, UIArea.media.gap(10))
                    #if os(iOS)
                    .background(.background)
                    #endif
            }
        }
        #if DEBUG && os(macOS)
        .onChange(of: viewModel?.messagesVersion, initial: true) { _, _ in
            observeFiles?(messages)
        }
        #endif
        .onChange(of: errorReporter.needsSignIn) { _, expired in
            if !expired {
                refresh &+= 1
                stalled = false
                if viewModel == nil { timelineAttempt &+= 1 }
            }
        }
        .onChange(of: matrixService.syncState == .running && matrixService.isNetworkConnected) { _, ready in
            guard ready else { return }
            refresh &+= 1
            stalled = false
            if viewModel == nil { timelineAttempt &+= 1 }
        }
        .environment(\.mediaNeighbours, neighbourSource)
        .environment(\.mediaReveals, mediaReveals)
        .task(id: timelineAttempt) {
            guard viewModel == nil else { return }
            unavailable = false
            guard let made = matrixService.roomMedia(roomId) else {
                unavailable = true
                return
            }
            neighbourSource.roomId = roomId
            neighbourSource.openMessage = onScrollToMessage
            neighbourSource.timeline = made
            neighbourSource.service = matrixService
            viewModel = made
            await made.loadTimeline()
        }
    }

    private var kindPicker: some View {
        Picker("Kind", selection: $kind) {
            ForEach(Kind.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
    }

    /// At the end of the list: loads what is older for as long as it is in view.
    @ViewBuilder
    private var older: some View {
        if let viewModel, !viewModel.hasReachedStart, !errorReporter.needsSignIn {
            if stalled {
                Button("Load older media") { stalled = false }.padding()
            } else {
                ProgressView()
                    .padding()
                    .onScrollVisibilityChange(threshold: 0.1) { isAtEnd = $0 }
                    .task(id: isAtEnd) {
                        var emptyPages = 0
                        while isAtEnd && !viewModel.hasReachedStart && !Task.isCancelled {
                            if viewModel.isLoading || viewModel.isLoadingMore {
                                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                                continue
                            }
                            let before = viewModel.messagesVersion
                            let page = viewModel.historyPageVersion
                            await viewModel.loadMoreHistory()
                            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                            guard !viewModel.hasReachedStart else { return }
                            emptyPages = before == viewModel.messagesVersion ? emptyPages + 1 : 0
                            if (page == viewModel.historyPageVersion && emptyPages > 0) || emptyPages >= 4 {
                                stalled = true
                                return
                            }
                        }
                    }
            }
        }
    }
}

/// In place of a picture Low Data Mode holds back: a tap loads it.
struct HeldMediaLabel: View {
    var body: some View {
        VStack(spacing: UIArea.media.gap(6)) {
            Image(systemName: "arrow.down.circle").font(.title2)
            Text("Low Data Mode").font(.caption)
        }
        .foregroundStyle(.secondary)
    }
}

private struct GalleryTile: View {
    @Environment(\.mediaNeighbours) private var mediaNeighbours
    let message: TimelineMessage
    let refresh: Int
    var onScrollToMessage: ((String) -> Void)?

    @Environment(\.matrixService) private var matrixService
    @Environment(\.mediaAutoReveal) private var autoReveal
    @Environment(\.mediaReveals) private var mediaReveals
    @State private var image: NSImage?
    @State private var loadedMedia: TimelineMessage.MediaInfo?
    private struct LoadRequest: Equatable {
        let media: TimelineMessage.MediaInfo?
        let refresh: Int
        let isHeld: Bool
    }
    @State private var thumbnailFailed = false

    private var isAsked: Bool { mediaReveals?.contains(message.id, source: message.mediaInfo?.mxcURL ?? "") == true }
    private var isVisible: Bool { autoReveal || message.isOutgoing || isAsked }
    private var isHeld: Bool { !isAsked && !SystemConditions.shared.now.mayDownloadMedia }

    var body: some View {
        Button(action: open) {
            Rectangle()
                .fill(.fill.tertiary)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image, isVisible, loadedMedia == message.mediaInfo {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        if isVisible, !thumbnailFailed {
                            ProgressView().controlSize(.small)
                        } else if isVisible, isHeld {
                            HeldMediaLabel()
                        } else {
                            Image(systemName: isVisible ? "photo.badge.exclamationmark" : "eye.slash")
                                .font(.title3).foregroundStyle(.secondary)
                        }
                    }
                }
                .clipShape(.rect(cornerRadius: Radius.medium, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("gallery.photo." + message.id)
        .overlay(alignment: .topTrailing) {
            if let onScrollToMessage {
                Button { onScrollToMessage(message.eventID) } label: {
                    Image(systemName: "text.bubble.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(7)
                        .background(.black.opacity(0.65), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show in conversation")
                .padding(4)
            }
        }
        .accessibilityLabel("\(isVisible ? "Photo" : "Hidden photo") from \(message.displayName), \(message.timestamp.formatted(date: .abbreviated, time: .shortened))")
        .accessibilityHint(!thumbnailFailed ? "" : isHeld ? "Loads the photo" : "Opens the original photo")
        .task(id: LoadRequest(media: isVisible ? message.mediaInfo : nil, refresh: refresh, isHeld: isHeld)) {
            guard isVisible, let info = message.mediaInfo else { image = nil; return }
            if loadedMedia != info {
                loadedMedia = info
                image = nil
            }
            guard image == nil else { return }
            thumbnailFailed = false
            let result = await info.previewImage(using: matrixService, pixels: 384, allowOriginal: true, asked: isAsked)
            guard !Task.isCancelled else { return }
            if let result { image = result }
            thumbnailFailed = image == nil
        }
    }

    private func open() {
        guard let info = message.mediaInfo else { return }
        guard isVisible, image != nil || !isHeld || mediaReveals == nil else {
            mediaReveals?.reveal(message.id, source: info.mxcURL)
            return
        }
        // The standalone case keeps the viewer's file-backed fallback too.
        let neighbours = mediaNeighbours(message.id)
            ?? MediaNeighbours(messages: [message], selectedID: message.id, service: matrixService)
        if let neighbours {
            MediaViewer.show(.image(Data()), title: info.filename, neighbours: neighbours)
        }
    }
}

extension TimelineMessage.MediaInfo {
    /// Do not ask a server to resize ciphertext. Prefer the sender's
    /// independently encrypted poster, then the homeserver thumbnail.
    @MainActor
    var separatePosterURL: String? {
        thumbnailURL.flatMap { $0.hasPrefix("mxc://") && $0 != mxcURL ? $0 : nil }
    }

    /// - Parameter asked: Tapped on; otherwise Low Data Mode holds back what is
    ///   not on this device.
    func previewImage(using service: any MatrixServiceProtocol, pixels: CGFloat, allowOriginal: Bool,
                      isVideo: Bool = false, asked: Bool = false,
                      conditions: SystemConditions = .shared) async -> NSImage? {
        await conditions.load(asked: asked) {
            await loadPreview(using: service, pixels: pixels, allowOriginal: allowOriginal, isVideo: isVideo)
        }
    }

    private func loadPreview(using service: any MatrixServiceProtocol, pixels: CGFloat, allowOriginal: Bool,
                             isVideo: Bool) async -> NSImage? {
        let side = UInt64(min(2048, max(1, pixels.isFinite ? pixels : 384)))
        let poster = separatePosterURL
        if let poster, let image = await service.localMediaPreview(mxcURL: poster, mediaSourceJSON: thumbnailSourceJSON,
                                                                  expectedSize: nil, pixels: side) { return image }
        if !isVideo, let image = await service.localMediaPreview(mxcURL: mxcURL, mediaSourceJSON: mediaSourceJSON,
                                                       expectedSize: size, pixels: side) { return image }
        guard !Task.isCancelled else { return nil }
        if let poster,
           let data = await service.mediaContent(mxcURL: poster, mediaSourceJSON: thumbnailSourceJSON),
           !Task.isCancelled, let image = await ImageDecoding.decodedThumbnail(from: data, maxPixelSize: CGFloat(side)) {
            return image
        }
        guard !Task.isCancelled else { return nil }
        if let data = await service.mediaThumbnail(mxcURL: mxcURL, mediaSourceJSON: mediaSourceJSON, width: side, height: side),
           !Task.isCancelled, let image = await ImageDecoding.decodedThumbnail(from: data, maxPixelSize: CGFloat(side)) {
            return image
        }
        // A gallery scroll must never fetch a movie or a large original.
        guard allowOriginal, let size, size > 0, size <= 8_000_000, !Task.isCancelled,
              let data = await service.mediaContent(mxcURL: mxcURL, mediaSourceJSON: mediaSourceJSON),
              !Task.isCancelled else { return nil }
        return await ImageDecoding.decodedThumbnail(from: data, maxPixelSize: CGFloat(side))
    }
}
