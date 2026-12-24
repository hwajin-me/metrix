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
import QuickLook
import SwiftUI

/// Renders a file attachment as a compact bubble with a system document icon,
/// filename, file size, and download button on hover. Tapped, it asks whether to
/// open the file, save it or, on iPhone and iPad, share it.
struct FileMessageView: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    let message: TimelineMessage
    var inGallery = false

    @State private var isLoadingMedia = false
    @State private var isHovering = false
    @State private var isChoosing = false
    #if os(macOS)
    @State private var preview: URL?
    @State private var previewed: DownloadedMediaFile?
    #endif
    @AppStorage(MessageBubbleStyle.key) private var bubbleStyle = MessageBubbleStyle.standard

    private var mediaInfo: TimelineMessage.MediaInfo {
        message.mediaInfo!
    }

    private var style: BubbleStyle {
        .message(for: message, style: bubbleStyle)
    }

    /// The resolved UTType for this file, derived from the MIME type or filename extension.
    private var resolvedContentType: UTType {
        if let mime = mediaInfo.mimetype, let type = UTType(mimeType: mime), type != .data {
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
        HStack(spacing: UIArea.media.gap(10)) {
            fileIcon
                .resizable()
                .scaledToFit()
                .frame(width: UIArea.media.size(28), height: UIArea.media.size(32))
                .padding(7)
                .background(.primary.opacity(0.065), in: .rect(cornerRadius: 11))

            VStack(alignment: .leading, spacing: 2) {
                Text(mediaInfo.filename)
                    .font(.callout)
                    .fontWeight(.medium)
                    .lineLimit(inGallery ? 2 : 1)
                    .truncationMode(.middle)

                if let size = mediaInfo.size, size > 0 {
                    Text(formatFileSize(size))
                        .font(.caption)
                        .foregroundStyle(!inGallery && style.usesWhiteText ? .white.opacity(0.7) : .secondary)
                }
            }

            Spacer(minLength: 0)

            #if os(macOS)
            if isHovering { downloadButton }
            #else
            Image(systemName: "ellipsis.circle")
                .font(.title3).opacity(0.72).accessibilityHidden(true)
            #endif
        }
        .padding(.horizontal, BubbleStyle.horizontalPadding)
        // A little more than around a line of text.
        .padding(.vertical, BubbleStyle.verticalPadding + 3)
        .frame(minWidth: 130, maxWidth: inGallery ? .infinity : 300)
        .background {
            if inGallery {
                RoundedRectangle(cornerRadius: Radius.large, style: .continuous).fill(.regularMaterial)
            } else {
                BubbleStyle.shape.fill(style.backgroundColor)
            }
        }
        .foregroundStyle(!inGallery && style.usesWhiteText ? .white : .primary)
        .contentShape(.rect)
        .onTapGesture { if !isLoadingMedia { isChoosing = true } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if !isLoadingMedia { isChoosing = true } }
        .accessibilityIdentifier("file.attachment")
        .confirmationDialog(mediaInfo.filename, isPresented: $isChoosing, titleVisibility: .visible) {
            Button("Open") { Task { await openAttachment() } }
            #if os(iOS)
            Button("Save to Files…") { Task { await saveMedia() } }
            Button("Share…") { Task { await shareAttachment() } }
            #else
            Button("Save…") { Task { await saveMedia() } }
            #endif
            Button("Cancel", role: .cancel) {}
        } message: {
            if let size = mediaInfo.size, size > 0 { Text(formatFileSize(size)) }
        }
        #if os(macOS)
        .quickLookPreview($preview)
        .onChange(of: preview) { if preview == nil { previewed = nil } }
        #endif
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
                    !inGallery && style.usesWhiteText ? .white : .primary,
                    !inGallery && style.usesWhiteText ? .white.opacity(0.25) : Color(.systemGray).opacity(0.2)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Save…")
        .help("Save…")
    }

    private func download() async -> DownloadedMediaFile? {
        guard !isLoadingMedia else { return nil }
        isLoadingMedia = true
        defer { isLoadingMedia = false }
        do {
            return try await AttachmentFiles.download(mediaInfo, service: matrixService)
        } catch {
            errorReporter.report(.mediaPreviewFailed(filename: mediaInfo.filename, reason: error.readableDescription))
            return nil
        }
    }

    #if os(iOS)
    private func shareAttachment() async {
        guard let file = await download() else { return }
        AttachmentFiles.share(file)
    }
    #endif

    /// Opens a PDF in Metrix's own viewer, whose links go through the link
    /// policy, and other files in Quick Look, from a temporary file that is
    /// removed once closed.
    private func openAttachment() async {
        guard let file = await download() else { return }
        guard isPDF else {
            #if os(iOS)
            AttachmentFiles.preview(file, title: mediaInfo.filename)
            #else
            previewed = file
            preview = file.url
            #endif
            return
        }
        guard let document = PDFDocument(url: file.url) else {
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
        #if DEBUG && os(iOS) && targetEnvironment(simulator)
        if service is PreviewMatrixService, ProcessInfo.processInfo.arguments.contains("-metrix-video-fixture"),
           info.mxcURL == "mxc://example.org/qa-video",
           let fixture = DownloadedMediaFile.simulatorVideoFixture() { return fixture }
        #endif
        guard let service = service as? MatrixService else { throw URLError(.unsupportedURL) }
        return try await service.attachmentFile(mxcURL: info.mxcURL, mediaSourceJSON: info.mediaSourceJSON,
                                                filename: info.filename, mimeType: info.mimetype, expectedSize: info.size)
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

    #if os(iOS)
    static func preview(_ file: DownloadedMediaFile, title: String) {
        let controller = QLPreviewController()
        let source = PreviewSource(file: file, title: title)
        controller.dataSource = source
        // The controller does not keep its data source, nor the file.
        objc_setAssociatedObject(controller, &retentionKey, source, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        UIApplication.shared.topViewController?.present(controller, animated: true)
    }

    static func share(_ file: DownloadedMediaFile) {
        guard let presenter = UIApplication.shared.topViewController else { return }
        let controller = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        objc_setAssociatedObject(controller, &retentionKey, file, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        // iPad shows it as a popover, which needs a place.
        controller.popoverPresentationController?.sourceView = presenter.view
        controller.popoverPresentationController?.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
        controller.popoverPresentationController?.permittedArrowDirections = []
        presenter.present(controller, animated: true)
    }

    private final class PreviewSource: NSObject, QLPreviewControllerDataSource {
        final class Item: NSObject, QLPreviewItem {
            let previewItemURL: URL?
            let previewItemTitle: String?
            init(url: URL, title: String) { previewItemURL = url; previewItemTitle = title }
        }
        let file: DownloadedMediaFile
        let item: Item
        init(file: DownloadedMediaFile, title: String) { self.file = file; item = Item(url: file.url, title: title) }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem { item }
    }
    #endif

    static func playVideo(_ file: DownloadedMediaFile, title: String) {
        #if os(macOS)
        MediaViewer.show(.fileVideo(file), title: title)
        #else
        let controller = AVPlayerViewController()
        controller.player = AVPlayer(url: file.url)
        objc_setAssociatedObject(controller, &retentionKey, file, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        UIApplication.shared.topViewController?.present(controller, animated: true) {
            if MessagePlayback.autoplay { controller.player?.play() }
        }
        #endif
    }
}
