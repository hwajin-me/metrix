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

import PDFKit
import RelayInterface
import RelayKit
import UniformTypeIdentifiers
import AVKit
import ObjectiveC
import SwiftUI

/// Renders a file attachment as a compact bubble with a system document icon,
/// filename, file size, and download button on hover. Double-click opens a PDF
/// in Metrix's own viewer, and offers to save any other file.
struct FileMessageView: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    let message: TimelineMessage

    @State private var isLoadingMedia = false
    @State private var isHovering = false
    @AppStorage(MessageBubbleStyle.key) private var bubbleStyle = MessageBubbleStyle.standard

    private var mediaInfo: TimelineMessage.MediaInfo {
        message.mediaInfo!
    }

    private var style: BubbleStyle {
        .message(for: message, style: bubbleStyle)
    }

    /// The resolved UTType for this file, derived from the MIME type or filename extension.
    private var resolvedContentType: UTType {
        if let mime = mediaInfo.mimetype, let type = UTType(mimeType: mime) {
            return type
        }
        let ext = (mediaInfo.filename as NSString).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            return type
        }
        return .data
    }

    #if os(macOS)
    /// The system icon for this file type, looked up via NSWorkspace.
    private var fileIcon: Image {
        Image(nsImage: NSWorkspace.shared.icon(for: resolvedContentType))
    }
    #else
    /// iOS lends no per-type document icons; the closest SF Symbol stands in.
    private var fileIcon: Image {
        let type = resolvedContentType
        let symbol = if type.conforms(to: .pdf) { "doc.richtext.fill" }
            else if type.conforms(to: .archive) { "doc.zipper" }
            else if type.conforms(to: .audio) { "waveform" }
            else if type.conforms(to: .movie) { "film.fill" }
            else if type.conforms(to: .image) { "photo.fill" }
            else if type.conforms(to: .text) { "doc.text.fill" }
            else { "doc.fill" }
        return Image(systemName: symbol)
    }
    #endif

    var body: some View {
        HStack(spacing: 10) {
            fileIcon
                .resizable()
                .scaledToFit()
                .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 2) {
                Text(mediaInfo.filename)
                    .font(.callout)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let size = mediaInfo.size, size > 0 {
                    Text(formatFileSize(size))
                        .font(.caption)
                        .foregroundStyle(style.usesWhiteText ? .white.opacity(0.7) : .secondary)
                }
            }

            Spacer(minLength: 0)

            if isHovering {
                downloadButton
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minWidth: 200, maxWidth: 300)
        .background(style.backgroundColor)
        .foregroundStyle(style.usesWhiteText ? .white : .primary)
        .onTapGesture(count: 2) {
            Task { await openAttachment() }
        }
        .overlay {
            if isLoadingMedia {
                BubbleStyle.shape
                    .fill(.ultraThinMaterial)
                    .overlay { ProgressView() }
            }
        }
        .onHover { isHovering = $0 }
        .animation(.easeInOut(duration: 0.15), value: isHovering)
    }

    private var downloadButton: some View {
        Button {
            Task { await saveMedia() }
        } label: {
            Image(systemName: "arrow.down.circle.fill")
                .font(.title2)
                .symbolRenderingMode(.palette)
                .foregroundStyle(
                    style.usesWhiteText ? .white : .primary,
                    style.usesWhiteText ? .white.opacity(0.25) : Color(.systemGray).opacity(0.2)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Save…")
        .help("Save…")
    }

    /// Opens PDFs from a temporary file and offers other documents for saving.
    private func openAttachment() async {
        guard isPDF else {
            await saveMedia(
                message: "Metrix keeps attachments in memory and never writes them to disk on its own. Save this file to open it in another app."
            )
            return
        }
        guard !isLoadingMedia else { return }
        isLoadingMedia = true
        defer { isLoadingMedia = false }

        guard let file = try? await AttachmentFiles.download(mediaInfo, service: matrixService),
              let document = PDFDocument(url: file.url) else {
            errorReporter.report(.mediaPreviewFailed(filename: mediaInfo.filename, reason: "The PDF could not be opened."))
            return
        }
        objc_setAssociatedObject(document, &AttachmentFiles.retentionKey, file, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        MediaViewer.show(.pdf(document), title: mediaInfo.filename)
    }

    private var isPDF: Bool {
        mediaInfo.mimetype == "application/pdf" || mediaInfo.filename.lowercased().hasSuffix(".pdf")
    }

    private func saveMedia(message: String? = nil) async {
        do {
            try await AttachmentFiles.saveToFile(
                mediaInfo: mediaInfo, matrixService: matrixService,
                contentTypes: [resolvedContentType], message: message
            )
        } catch {
            errorReporter.report(.mediaSaveFailed(filename: mediaInfo.filename, reason: error.readableDescription))
        }
    }

    private func formatFileSize(_ bytes: UInt64) -> String {
        Int64(clamping: bytes).formatted(.byteCount(style: .file))
    }
}

@MainActor
enum AttachmentFiles {
    static var retentionKey: UInt8 = 0

    static func download(_ info: TimelineMessage.MediaInfo, service: any MatrixServiceProtocol) async throws -> DownloadedMediaFile {
        guard let service = service as? MatrixService else { throw URLError(.unsupportedURL) }
        return try await service.attachmentFile(mxcURL: info.mxcURL, mediaSourceJSON: info.mediaSourceJSON,
                                                filename: info.filename, mimeType: info.mimetype)
    }

    static func saveToFile(mediaInfo: TimelineMessage.MediaInfo, matrixService: any MatrixServiceProtocol,
                           contentTypes: [UTType], data: Data? = nil, message: String? = nil) async throws {
        let file = try await download(mediaInfo, service: matrixService)
        defer { withExtendedLifetime(file) {} }
        #if os(macOS)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = mediaInfo.filename
        panel.message = message ?? ""
        panel.allowedContentTypes = contentTypes
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        // Replace only after the save panel has confirmed the destination.
        let staging = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: file.url, to: staging)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
        } else {
            try FileManager.default.moveItem(at: staging, to: destination)
        }
        #else
        try await DocumentExporter.export(file.url, filename: mediaInfo.filename)
        #endif
    }

    static func playVideo(_ file: DownloadedMediaFile, title: String) {
        #if os(macOS)
        MediaViewer.show(.fileVideo(file), title: title)
        #else
        let controller = AVPlayerViewController()
        controller.player = AVPlayer(url: file.url)
        objc_setAssociatedObject(controller, &retentionKey, file, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        UIApplication.shared.topViewController?.present(controller, animated: true) { controller.player?.play() }
        #endif
    }
}
