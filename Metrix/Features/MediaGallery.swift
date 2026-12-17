// MediaGallery.swift
//
// A room's pictures, videos and files, from the conversation's menu.

import RelayInterface
import RelayKit
import SwiftUI

struct MediaGallery: View {
    let roomId: String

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
    }

    @Environment(\.matrixService) private var matrixService
    @Environment(\.dismiss) private var dismiss
    @State private var viewModel: (any TimelineViewModelProtocol)?
    @State private var kind = Kind.photos
    @State private var isAtEnd = false

    private var messages: [TimelineMessage] {
        (viewModel?.messages ?? []).filter(kind.includes).reversed()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if kind == .photos {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 2)], spacing: 2) {
                        ForEach(messages) { GalleryTile(message: $0) }
                    }
                } else {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(messages) { message in
                            VStack(alignment: .leading, spacing: 4) {
                                switch message.kind {
                                case .video: VideoMessageView(message: message)
                                case .audio: AudioMessageView(message: message)
                                default: FileMessageView(message: message)
                                }
                                Text("\(message.displayName), \(message.timestamp.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding()
                }
                older
            }
            .overlay {
                if viewModel?.hasReachedStart == true, messages.isEmpty {
                    ContentUnavailableView("Nothing Here", systemImage: "photo.on.rectangle.angled")
                }
            }
            .navigationTitle("Media")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .principal) {
                    Picker("Kind", selection: $kind) {
                        ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            }
        }
        .environment(\.mediaNeighbours) { id in
            MediaNeighbours(messages: viewModel?.messages ?? [], selectedID: id, service: matrixService)
        }
        .sheetFrame(width: 560, height: 600)
        .task {
            guard viewModel == nil, let made = (matrixService as? MatrixService)?.makeMediaTimeline(roomId: roomId) else { return }
            viewModel = made
            await made.loadTimeline()
        }
    }

    /// At the end of the list: loads what is older for as long as it is in view.
    @ViewBuilder
    private var older: some View {
        if let viewModel, !viewModel.hasReachedStart {
            ProgressView()
                .padding()
                .onScrollVisibilityChange(threshold: 0.1) { isAtEnd = $0 }
                .task(id: isAtEnd) {
                    while isAtEnd, !Task.isCancelled, !viewModel.hasReachedStart {
                        let before = viewModel.messagesVersion
                        if !viewModel.isLoading, !viewModel.isLoadingMore { await viewModel.loadMoreHistory() }
                        // Time for the list to push this out of view, and more
                        // of it when nothing came, as without a connection.
                        try? await Task.sleep(for: .seconds(viewModel.messagesVersion == before ? 2 : 0.3))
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
    @State private var image: NSImage?
    @State private var isRevealed = false
    @State private var isOpening = false

    private var isVisible: Bool { autoReveal || isRevealed || message.isOutgoing }

    var body: some View {
        Button(action: open) {
            Color(.systemGray).opacity(0.15)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image, isVisible {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: isVisible ? "photo" : "eye.slash").foregroundStyle(.secondary)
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
            let data = await matrixService.mediaThumbnail(
                mxcURL: info.mxcURL, mediaSourceJSON: info.mediaSourceJSON, width: 300, height: 300
            )
            image = data.flatMap { NSImage(data: $0) }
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
            ) else { return }
            _ = MediaViewer.show(.image(data), title: info.filename, neighbours: mediaNeighbours(message.id))
        }
    }
}
