// MediaGallery.swift
//
// A room's pictures, videos and files, from the conversation's menu.

import RelayInterface
import RelayKit
import SwiftUI

struct MediaGallery: View {
    let roomId: String
    var onClose: (() -> Void)?

    private enum Kind: String, CaseIterable {
        case photos = "Photos", videos = "Videos", files = "Files"

        func includes(_ message: TimelineMessage) -> Bool {
            guard message.mediaInfo != nil else { return false }
            return switch self {
            case .photos: message.kind == .image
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
    @State private var stalled = false
    @State private var viewModel: (any TimelineViewModelProtocol)?
    @State private var neighbourSource = MediaNeighbourSource()
    @State private var kind = Kind.photos
    @State private var isAtEnd = false

    private var messages: [TimelineMessage] {
        (viewModel?.messages ?? []).filter(kind.includes).reversed()
    }

    var body: some View {
        RoomPanelFrame(title: "Media", onClose: onClose ?? { dismiss() }) {
            EmptyView()
        } content: {
            ScrollView {
                if kind == .photos {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: UIArea.media.gap(4))], spacing: UIArea.media.gap(4)) {
                        ForEach(messages) { GalleryTile(message: $0) }
                    }
                    .clipShape(.rect(cornerRadius: Radius.medium, style: .continuous))
                    .padding(.horizontal, UIArea.media.gap(12))
                } else {
                    LazyVStack(alignment: .leading, spacing: UIArea.media.gap(16)) {
                        ForEach(messages) { message in
                            VStack(alignment: .leading, spacing: UIArea.media.gap(6)) {
                                switch message.kind {
                                case .video: VideoMessageView(message: message)
                                case .audio: AudioMessageView(message: message)
                                default: FileMessageView(message: message)
                                }
                                Text("\(MatrixName.short(message.displayName)) · \(message.timestamp.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, UIArea.media.gap(16))
                }
                older
            }
            .overlay {
                if errorReporter.needsSignIn, messages.isEmpty {
                    ContentUnavailableView("Sign In Again", systemImage: "person.crop.circle.badge.exclamationmark",
                        description: Text("Your session expired. Sign in again to load attachments."))
                } else if unavailable {
                    ContentUnavailableView("Media Unavailable", systemImage: "photo.on.rectangle.angled")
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
        .environment(\.mediaNeighbours, neighbourSource)
        .task {
            guard viewModel == nil else { return }
            guard let made = matrixService.roomMedia(roomId) else {
                unavailable = true
                return
            }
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
                        while isAtEnd && !viewModel.hasReachedStart && !Task.isCancelled {
                            if viewModel.isLoading || viewModel.isLoadingMore {
                                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                                continue
                            }
                            let before = viewModel.messagesVersion
                            await viewModel.loadMoreHistory()
                            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                            if !viewModel.hasReachedStart && before == viewModel.messagesVersion {
                                stalled = true
                                return
                            }
                        }
                    }
            }
        }
    }
}

private struct GalleryTile: View {
    @Environment(\.mediaNeighbours) private var mediaNeighbours
    let message: TimelineMessage

    @Environment(\.matrixService) private var matrixService
    @Environment(\.mediaAutoReveal) private var autoReveal
    @Environment(\.errorReporter) private var errorReporter
    @State private var image: NSImage?
    @State private var isRevealed = false
    @State private var isOpening = false
    @State private var thumbnailFailed = false

    private var isVisible: Bool { autoReveal || isRevealed || message.isOutgoing }

    var body: some View {
        Button(action: open) {
            Rectangle()
                .fill(.fill.tertiary)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image, isVisible {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: isVisible ? (thumbnailFailed ? "exclamationmark.triangle" : "photo") : "eye.slash")
                            .foregroundStyle(.secondary)
                    }
                    if isOpening { ProgressView() }
                }
                .clipped()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(isVisible ? "Photo" : "Hidden photo") from \(message.displayName), \(message.timestamp.formatted(date: .abbreviated, time: .shortened))")
        .task(id: isVisible) {
            guard isVisible, image == nil, let info = message.mediaInfo else { return }
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            let data = await matrixService.mediaThumbnail(
                mxcURL: info.mxcURL, mediaSourceJSON: info.mediaSourceJSON, width: 300, height: 300
            )
            guard !Task.isCancelled else { return }
            if let data {
                let thumbnail = await ImageDecoding.decodedThumbnail(from: data, maxPixelSize: 300)
                guard !Task.isCancelled else { return }
                image = thumbnail
            }
            thumbnailFailed = image == nil
        }
    }

    private func open() {
        guard isVisible else {
            isRevealed = true
            return
        }
        guard let info = message.mediaInfo, !isOpening else { return }
        if let neighbours = mediaNeighbours(message.id) {
            MediaViewer.show(.image(Data()), title: info.filename, neighbours: neighbours)
            return
        }
        isOpening = true
        Task {
            defer { isOpening = false }
            guard let data = await matrixService.mediaContent(
                mxcURL: info.mxcURL, mediaSourceJSON: info.mediaSourceJSON
            ) else {
                errorReporter.report(.mediaPreviewFailed(filename: info.filename, reason: "The image could not be downloaded."))
                return
            }
            if await !MediaViewer.showImage(data, title: info.filename, neighbours: mediaNeighbours(message.id)) {
                errorReporter.report(.mediaPreviewFailed(filename: info.filename, reason: "The image could not be displayed."))
            }
        }
    }
}
