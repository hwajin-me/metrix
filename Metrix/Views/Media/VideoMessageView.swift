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

import AVFoundation
import RelayInterface
import SwiftUI
import UniformTypeIdentifiers

/// Renders a video attachment with a thumbnail preview, play button overlay,
/// download button, and a click that plays it in Metrix's own player.
struct VideoMessageView: View {
    let message: TimelineMessage
    var inGallery = false

    private struct Source: Hashable {
        let id: String
        let video: String
        let poster: String?
    }

    var body: some View {
        if let media = message.mediaInfo {
            // A recycled tile must never inherit a different video's poster
            // or its tap-to-reveal state, including a replaced thumbnail.
            VideoSurface(message: message, mediaInfo: media, inGallery: inGallery)
                .id(Source(id: message.id, video: media.mxcURL, poster: media.thumbnailURL))
        }
    }
}

private struct VideoSurface: View {
    @Environment(\.mediaNeighbours) private var mediaNeighbours
    @Environment(\.matrixService) private var matrixService
    @Environment(\.mediaAutoReveal) private var autoReveal
    @Environment(\.errorReporter) private var errorReporter
    let message: TimelineMessage
    let mediaInfo: TimelineMessage.MediaInfo
    let inGallery: Bool

    @State private var thumbnail: NSImage?
    @State private var viewport = MediaViewport()
    @State private var isLoading = false
    @State private var isHovering = false
    @State private var isLoadingMedia = false
    @State private var isRevealed = false

    private var displaySize: CGSize {
        mediaInfo.displaySize(defaultHeight: 180)
    }

    private var shouldShow: Bool { autoReveal || isRevealed }

    var body: some View {
        if inGallery {
            GeometryReader { geometry in
                playerSurface(size: CGSize(width: geometry.size.width, height: geometry.size.width * 9 / 16))
                    .frame(width: geometry.size.width, height: geometry.size.width * 9 / 16)
                    .overlay(alignment: .bottomLeading) {
                        Text(mediaInfo.filename)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .foregroundStyle(.white)
                            .background(.black.opacity(0.58), in: .capsule)
                            .padding(10)
                            .allowsHitTesting(false)
                    }
                    .clipShape(.rect(cornerRadius: Radius.large, style: .continuous))
                    .contentShape(.rect)
                    .overlay {
                        RoundedRectangle(cornerRadius: Radius.large, style: .continuous)
                            .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
                            .allowsHitTesting(false)
                    }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .accessibilityElement(children: .contain)
        } else {
            playerSurface(size: displaySize)
        }
    }

    private func playerSurface(size: CGSize) -> some View {
        ZStack {
            if shouldShow {
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size.width, height: size.height)
                        .clipped()
                } else {
                    Rectangle()
                        .fill(Color(.systemGray).opacity(0.15))
                        .frame(width: size.width, height: size.height)
                        .overlay {
                            if isLoading {
                                ProgressView()
                            }
                        }
                }
            } else {
                // A button rather than a tap gesture: hidden media is a safety
                // setting, and revealing it has to work from the keyboard and
                // with VoiceOver too.
                Button {
                    isRevealed = true
                } label: {
                    Rectangle()
                        .fill(Color(.systemGray).opacity(0.15))
                        .frame(width: size.width, height: size.height)
                        .overlay {
                            VStack(spacing: UIArea.media.gap(6)) {
                                Image(systemName: "eye.slash")
                                    .font(.title2)
                                    .foregroundStyle(.secondary)
                                Text("Media Hidden")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show Hidden Media")
            }
        }
        .overlay {
            if shouldShow, !isLoadingMedia, !isLoading {
                MediaPlayBadge()
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if shouldShow {
                HStack(spacing: UIArea.media.gap(4)) {
                    if let duration = mediaInfo.duration, duration > 0 {
                        Text(duration.formattedDuration)
                            .monospacedDigit()
                            .mediaLabel()
                    }
                    if isHovering {
                        MediaSaveButton { Task { await saveMedia() } }
                    }
                }
                .padding(UIArea.media.gap(8))
            }
        }
        .overlay(alignment: .bottomLeading) {
            if shouldShow, let caption = mediaInfo.caption, !caption.isEmpty {
                Text(caption)
                    .mediaLabel()
                    .padding(UIArea.media.gap(8))
            }
        }
        .onTapGesture {
            if shouldShow {
                Task { await openPlayer() }
            }
        }
        .accessibilityActions {
            if shouldShow {
                #if os(iOS)
                Button("Open Video") { Task { await openPlayer() } }
                #else
                Button("Play Video") { Task { await openPlayer() } }
                #endif
            }
        }
        .overlay {
            if isLoadingMedia {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay { ProgressView() }
            }
        }
        .onHover { isHovering = $0 }
        .animation(.easeInOut(duration: 0.15), value: isHovering)
        .background { MediaProbe(viewport: viewport).allowsHitTesting(false) }
        .task(id: shouldShow ? mediaInfo.mxcURL : nil) {
            guard shouldShow, thumbnail == nil else { return }
            guard !Task.isCancelled else { return }
            guard await viewport.waitForVisibility() else { return }
            isLoading = true

            let decoded = await mediaInfo.previewImage(using: matrixService, pixels: max(size.width, size.height) * 2,
                                                       allowOriginal: false)
            guard !Task.isCancelled else { return }
            thumbnail = decoded

            isLoading = false
            guard decoded == nil, await viewport.waitForVisibility(requireStill: true),
                  let bytes = await matrixService.videoPrefix(mxcURL: mediaInfo.mxcURL,
                                                             mediaSourceJSON: mediaInfo.mediaSourceJSON),
                  !Task.isCancelled, let frame = await Self.firstFrame(bytes), !Task.isCancelled else { return }
            #if os(macOS)
            thumbnail = NSImage(cgImage: frame, size: .zero)
            #else
            thumbnail = UIImage(cgImage: frame)
            #endif
        }
    }

    // Only local bytes are available to AVFoundation, even when metadata is missing.
    @concurrent
    private static func firstFrame(_ bytes: Data) async -> CGImage? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try bytes.write(to: url)
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 720, height: 720)
            return try await generator.image(at: .zero).image
        } catch { return nil }
    }

    private func openPlayer() async {
        if let neighbours = mediaNeighbours(message.id) {
            MediaViewer.show(.image(Data()), title: mediaInfo.filename, neighbours: neighbours)
            return
        }
        guard !isLoadingMedia else { return }
        isLoadingMedia = true
        defer { isLoadingMedia = false }

        guard let file = try? await AttachmentFiles.download(mediaInfo, service: matrixService) else {
            errorReporter.report(.mediaPreviewFailed(filename: mediaInfo.filename, reason: "The video could not be downloaded."))
            return
        }
        AttachmentFiles.playVideo(file, title: mediaInfo.filename)
    }

    private func saveMedia() async {
        do {
            try await AttachmentFiles.saveToFile(
                mediaInfo: mediaInfo, matrixService: matrixService,
                contentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie]
            )
        } catch {
            errorReporter.report(.mediaSaveFailed(filename: mediaInfo.filename, reason: error.readableDescription))
        }
    }
}
