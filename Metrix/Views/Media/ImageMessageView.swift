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

import AVKit
import RelayInterface
import RelayKit
import SwiftUI
import UniformTypeIdentifiers

/// Renders an image attachment with thumbnail loading, tap-to-reveal for hidden media,
/// click-to-zoom preview in Metrix's own viewer, and a download/save button on hover.
struct ImageMessageView: View {
    @Environment(\.mediaNeighbours) private var mediaNeighbours
    @Environment(\.matrixService) private var matrixService
    @Environment(\.mediaAutoReveal) private var autoReveal
    @Environment(\.mediaReveals) private var mediaReveals
    @Environment(\.errorReporter) private var errorReporter
    @Environment(\.gifAnimationOverride) private var gifAnimationOverride
    @Environment(\.webPAnimationOverride) private var webPAnimationOverride
    #if os(iOS)
    @Environment(\.accessibilityPlayAnimatedImages) private var playsAnimatedImages
    #endif
    @AppStorage("behavior.animateGIFs") private var globalAnimateGIFs = GIFAnimationMode.onHover
    @AppStorage("behavior.animateWebP") private var globalAnimateWebP = GIFAnimationMode.always

    private var animateGIFs: GIFAnimationMode {
        if let override = gifAnimationOverride, let mode = GIFAnimationMode(rawValue: override) {
            return mode
        }
        return globalAnimateGIFs
    }
    let message: TimelineMessage

    @State private var image: NSImage?
    @State private var imageData: Data?
    @State private var viewport = MediaViewport()
    @State private var isLoading = false
    @State private var isHovering = false
    @State private var isLoadingFullImage = false
    @State private var isRevealed = false

    private var mediaInfo: TimelineMessage.MediaInfo {
        message.mediaInfo!
    }

    /// The longest side to decode at: the displayed size, at Retina scale.
    private var maxPixelSize: CGFloat {
        max(displaySize.width, displaySize.height) * 2
    }

    private var displaySize: CGSize {
        mediaInfo.displaySize()
    }

    private var animatedImageFormat: AnimatedImageFormat? {
        AnimatedImageFormat.identify(mimeType: mediaInfo.mimetype, filename: mediaInfo.filename, data: imageData)
    }

    /// Whether the GIF should currently be animating, based on the user preference.
    private var shouldAnimateGIF: Bool {
        switch animateGIFs {
        case .always: true
        case .onHover:
            #if os(iOS)
            // No pointer: they play, unless iOS is set to keep them still.
            playsAnimatedImages
            #else
            isHovering
            #endif
        case .never: false
        }
    }

    private var shouldAnimateWebP: Bool {
        let mode = webPAnimationOverride.flatMap(GIFAnimationMode.init(rawValue:)) ?? globalAnimateWebP
        return switch mode {
        case .always: true
        case .onHover:
            #if os(iOS)
            playsAnimatedImages
            #else
            isHovering
            #endif
        case .never: false
        }
    }

    @State private var loadedSource: String?
    /// Nothing could be shown: tried again as the network comes back, not
    /// only once the message has been scrolled away and back.
    @State private var loadFailed = false
    private var loadID: String? {
        guard shouldShow else { return nil }
        return mediaInfo.mxcURL + (animatedImageFormat == .webP && shouldAnimateWebP ? "#play" : "#still")
            + (loadFailed && matrixService.isNetworkConnected ? "#retry" : "") + (isHeld ? "#held" : "")
    }
    private var isAsked: Bool { isRevealed || mediaReveals?.contains(message.id, source: mediaInfo.mxcURL) == true }
    private var shouldShow: Bool { autoReveal || isAsked }
    /// Low Data Mode: only what is on this device shows, until tapped on.
    private var isHeld: Bool { !isAsked && !SystemConditions.shared.now.mayDownloadMedia }

    private func reveal() {
        if let mediaReveals {
            mediaReveals.reveal(message.id, source: mediaInfo.mxcURL)
        } else {
            isRevealed = true
        }
    }

    /// What VoiceOver says for the image: its caption when the sender wrote
    /// one, else its file name, which is often all there is.
    private var accessibilityDescription: String {
        if let caption = mediaInfo.caption, !caption.isEmpty { return "Image: \(caption)" }
        return "Image: \(mediaInfo.filename)"
    }

    var body: some View {
        ZStack {
            if shouldShow {
                if let format = animatedImageFormat, let imageData {
                    AnimatedImageView(data: imageData, isAnimating: format == .gif ? shouldAnimateGIF : shouldAnimateWebP,
                                      isWebP: format == .webP)
                        .frame(width: displaySize.width, height: displaySize.height)
                        .clipped()
                        .accessibilityElement()
                        .accessibilityLabel(accessibilityDescription)
                        .accessibilityAddTraits(.isImage)
                } else if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: displaySize.width, height: displaySize.height)
                        .clipped()
                        .accessibilityLabel(accessibilityDescription)
                } else if isHeld, !isLoading {
                    Button(action: reveal) {
                        Rectangle()
                            .fill(Color(.systemGray).opacity(0.15))
                            .frame(width: displaySize.width, height: displaySize.height)
                            .overlay { HeldMediaLabel() }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Load Picture")
                } else {
                    Rectangle()
                        .fill(Color(.systemGray).opacity(0.15))
                        .frame(width: displaySize.width, height: displaySize.height)
                        .overlay {
                            if isLoading {
                                ProgressView()
                            } else {
                                Image(systemName: "photo")
                                    .font(.title2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                }
            } else {
                // A button rather than a tap gesture: hidden media is a safety
                // setting, and revealing it has to work from the keyboard and
                // with VoiceOver too.
                Button(action: reveal) {
                    Rectangle()
                        .fill(Color(.systemGray).opacity(0.15))
                        .frame(width: displaySize.width, height: displaySize.height)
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
        .overlay(alignment: .bottomTrailing) {
            if shouldShow, image != nil {
                MediaSaveButton { Task { await saveImage() } }
                    .padding(UIArea.media.gap(8))
                    .opacity(isHovering ? 1 : 0)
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
                Task { await openViewer() }
            }
        }
        .accessibilityActions {
            if shouldShow {
                Button("Open Image") { Task { await openViewer() } }
            }
        }
        .overlay {
            if isLoadingFullImage {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay { ProgressView() }
            }
        }
        .onHover { isHovering = $0 }
        .animation(.easeInOut(duration: 0.15), value: isHovering)
        .background { MediaProbe(viewport: viewport).allowsHitTesting(false) }
        .task(id: loadID) {
            guard shouldShow else { return }
            if loadedSource != mediaInfo.mxcURL {
                loadedSource = mediaInfo.mxcURL
                image = nil
                imageData = nil
                loadFailed = false
            }
            guard image == nil || (animatedImageFormat == .webP && shouldAnimateWebP && imageData == nil) else {
                isLoading = false
                return
            }
            guard await viewport.waitForVisibility() else { return }
            isLoading = true
            defer { if !Task.isCancelled { isLoading = false } }
            let format = animatedImageFormat
            let shouldLoadAnimation = format == .gif || (format == .webP && shouldAnimateWebP)
            if shouldLoadAnimation, mediaInfo.size.map({ $0 <= 8_000_000 }) ?? true,
               let data = await SystemConditions.shared.load(asked: isAsked, {
                   await matrixService.mediaContent(
                       mxcURL: mediaInfo.mxcURL,
                       mediaSourceJSON: mediaInfo.mediaSourceJSON
                   )
               }) {
                guard !Task.isCancelled else { return }
                // ImageIO only builds frame animations within this bounded budget.
                let decoded = await ImageDecoding.decodedThumbnail(from: data, maxPixelSize: maxPixelSize)
                guard !Task.isCancelled else { return }
                let actualFormat = AnimatedImageFormat.identify(mimeType: mediaInfo.mimetype,
                                                                filename: mediaInfo.filename, data: data)
                let animates = data.count <= 8_000_000 && actualFormat != nil
                    && ImageDecoding.isAnimated(data) && ImageDecoding.canAnimate(data)
                imageData = animates ? data : nil
                image = decoded
            }
            if image == nil {
                let preview = await mediaInfo.previewImage(using: matrixService, pixels: maxPixelSize, allowOriginal: true, asked: isAsked)
                guard !Task.isCancelled else { return }
                image = preview
                if preview == nil, !isHeld { loadFailed = true }
            }
        }
    }

    /// Opens the full image in Metrix's own viewer, from memory.
    private func openViewer() async {
        if let neighbours = mediaNeighbours(message.id) {
            MediaViewer.show(.image(Data()), title: mediaInfo.filename, neighbours: neighbours)
            return
        }
        guard !isLoadingFullImage else { return }
        isLoadingFullImage = true
        defer { isLoadingFullImage = false }

        guard let data = await matrixService.mediaContent(
            mxcURL: mediaInfo.mxcURL, mediaSourceJSON: mediaInfo.mediaSourceJSON
        ) else {
            errorReporter.report(.mediaPreviewFailed(filename: mediaInfo.filename, reason: "The image could not be downloaded."))
            return
        }
        if await !MediaViewer.showImage(data, title: mediaInfo.filename, neighbours: mediaNeighbours(message.id)) {
            errorReporter.report(.mediaPreviewFailed(filename: mediaInfo.filename, reason: "The image could not be displayed."))
        }
    }

    private func saveImage() async {
        do {
            try await AttachmentFiles.saveToFile(
                mediaInfo: mediaInfo, matrixService: matrixService,
                contentTypes: [.image]
            )
        } catch {
            errorReporter.report(.mediaSaveFailed(filename: mediaInfo.filename, reason: error.readableDescription))
        }
    }
}

/// A snapshot of one conversation. Loaders retain metadata, never downloaded bytes.
struct MediaNeighbours {
    struct Item: Identifiable {
        enum Kind { case image, video }
        let id: String
        let kind: Kind
        let filename: String
        let sender: String
        let date: Date
        let mimeType: String?
        let load: @MainActor () async -> Data?
        var loadFile: (@MainActor () async -> DownloadedMediaFile?)? = nil
        var needsSignIn: @MainActor () -> Bool = { false }
        var size: UInt64?
        var eventID: String?
        var thumbnail: (@MainActor () async -> NSImage?)?

        /// A neighbour is loaded ahead; in Low Data Mode only one that is here.
        func load(isSelected: Bool, conditions: SystemConditions = .shared) async -> Data? {
            await MediaTransfer.$viewingPreview.withValue(isSelected) {
                await conditions.load(asked: isSelected) { await load() }
            }
        }

        var title: String {
            "\(filename) — \(sender), \(date.formatted(date: .abbreviated, time: .shortened))"
        }
    }
    var roomId: String?
    /// Returns to the conversation and focuses this attachment's event.
    var openMessage: ((String) -> Void)?
    let items: [Item]
    let index: Int

    init?(items: [Item], selectedID: String) {
        let ordered = items.enumerated().sorted {
            $0.element.date == $1.element.date ? $0.offset < $1.offset : $0.element.date < $1.element.date
        }.map(\.element)
        var seen = Set<String>()
        self.items = ordered.filter { seen.insert($0.id).inserted }
        guard let index = self.items.firstIndex(where: { $0.id == selectedID }) else { return nil }
        self.index = index
    }

    init?(messages: [TimelineMessage], selectedID: String, service: any MatrixServiceProtocol) {
        let account = service.userId()
        self.init(items: messages.compactMap { message in
            guard let info = message.mediaInfo, [.image, .sticker, .video].contains(message.kind) else { return nil }
            return Item(id: message.id, kind: message.kind == .video ? .video : .image,
                        filename: info.filename, sender: message.displayName, date: message.timestamp,
                        mimeType: info.mimetype, load: {
                guard service.userId() == account else { return nil }
                let content = await service.mediaContent(mxcURL: info.mxcURL, mediaSourceJSON: info.mediaSourceJSON)
                return service.userId() == account ? content : nil
            }, loadFile: {
                guard service.userId() == account else { return nil }
                let file = try? await AttachmentFiles.download(info, service: service)
                guard service.userId() == account else { return nil }
                if message.kind == .video, let file {
                    VideoPosterCache.remember(from: file, info: info, service: service)
                }
                return file
            }, needsSignIn: {
                (service as? MatrixService)?.errorReporter.needsSignIn == true
            }, size: info.size, eventID: message.eventID, thumbnail: {
                guard service.userId() == account else { return nil }
                let result = await info.previewImage(using: service, pixels: 120, allowOriginal: false,
                                                     isVideo: message.kind == .video)
                return service.userId() == account ? result : nil
            })
        }, selectedID: selectedID)
    }

    func window(around index: Int, radius: Int) -> [Int] {
        guard items.indices.contains(index), radius >= 0 else { return [] }
        return Array(max(0, index - radius)...min(items.count - 1, index + radius))
    }
}

/// Stable identity across cell updates. Only read the timeline when the
/// viewer opens, and do not keep a dismissed conversation alive.
@MainActor
final class MediaNeighbourSource {
    nonisolated static let empty = MediaNeighbourSource()
    nonisolated init() {}
    var roomId: String?
    var openMessage: ((String) -> Void)?
    weak var timeline: (any TimelineViewModelProtocol)?
    weak var service: (any MatrixServiceProtocol)?

    func callAsFunction(_ id: String) -> MediaNeighbours? {
        guard let timeline, let service else { return nil }
        var neighbours = MediaNeighbours(messages: timeline.messages, selectedID: id, service: service)
        neighbours?.roomId = roomId
        neighbours?.openMessage = openMessage
        return neighbours
    }
}

extension EnvironmentValues {
    @Entry var mediaNeighbours = MediaNeighbourSource.empty
}

struct MediaPagingViewer: View {
    let neighbours: MediaNeighbours
    var close: () -> Void
    var titleChanged: (String) -> Void = { _ in }
    var installNavigation: (@escaping (Int) -> Void) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var index: Int
    @State private var pages: [Int: LoadedMediaPage] = [:]
    @State private var failures: Set<Int> = []
    @State private var zoomed = false
    @State private var chrome = true
    @State private var retry = 0
    #if os(iOS)
    @AppStorage("behavior.animateWebP") private var playback = GIFAnimationMode.always
    @Environment(\.accessibilityPlayAnimatedImages) private var systemPlayback
    @State private var animation: (index: Int, image: UIImage)?
    private var playsWebP: Bool {
        let override = neighbours.roomId.flatMap { RoomBehaviorStore.shared.overrides(for: $0).animateWebP }
        let mode = override.flatMap(GIFAnimationMode.init(rawValue:)) ?? playback
        return mode == .always || (mode == .onHover && systemPlayback)
    }
    #endif
    @State private var sharing = false
    @State private var shareTask: Task<Void, Never>?
    @State private var shareFailed = false

    init(neighbours: MediaNeighbours, close: @escaping () -> Void, titleChanged: @escaping (String) -> Void = { _ in }, installNavigation: @escaping (@escaping (Int) -> Void) -> Void = { _ in }) {
        self.neighbours = neighbours
        self.close = close
        self.titleChanged = titleChanged
        self.installNavigation = installNavigation
        _index = State(initialValue: neighbours.index)
    }

    #if os(iOS)
    // Several pictures are held at once, and a phone has less memory: at
    // 4096 pixels one takes up to 64 MB.
    private static let retainedRadius = 1
    private static let maximumPixels: CGFloat = 4_096
    #else
    private static let retainedRadius = 2
    private static let maximumPixels = MediaViewer.maximumImagePixels
    #endif

    private var title: String { neighbours.items[index].title }

    var body: some View {
        NavigationStack {
            ZStack {
                Rectangle().fill(.mediaGround).ignoresSafeArea()
                #if os(iOS)
                GeometryReader { geometry in
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 0) {
                            ForEach(neighbours.items.indices, id: \.self) { number in
                                page(number).frame(width: geometry.size.width, height: geometry.size.height).id(number)
                            }
                        }.scrollTargetLayout()
                    }
                    .scrollIndicators(.hidden)
                    .scrollTargetBehavior(.paging)
                    .scrollPosition(id: Binding<Int?>(get: { index }, set: { if let value = $0 { index = value } }))
                    .scrollDisabled(zoomed)
                }
                .simultaneousGesture(TapGesture().onEnded { chrome.toggle() })
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if chrome && neighbours.items.count > 1 {
                        HStack(spacing: 8) {
                            Button { move(-1) } label: {
                                Image(systemName: "chevron.left").frame(width: 44, height: 54)
                            }
                            .disabled(index == 0)
                            .accessibilityLabel("Previous attachment")
                            ScrollViewReader { proxy in
                                ScrollView(.horizontal) {
                                    LazyHStack(spacing: 8) {
                                        ForEach(neighbours.items.indices, id: \.self) { number in
                                            Button { select(number) } label: {
                                                MediaStripImage(item: neighbours.items[number], loaded: pages[number]?.image)
                                                .frame(width: 48, height: 54)
                                                .background(.fill.tertiary)
                                                .clipShape(.rect(cornerRadius: 7))
                                                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(number == index ? Color.accentColor : .clear, lineWidth: 2))
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel("Attachment \(number + 1) of \(neighbours.items.count)")
                                            .accessibilityAddTraits(number == index ? .isSelected : [])
                                            .id(number)
                                        }
                                    }
                                }
                                .frame(height: 56)
                                .scrollIndicators(.hidden)
                                .onChange(of: index, initial: true) { _, selected in
                                    proxy.scrollTo(selected, anchor: .center)
                                }
                            }
                            Button { move(1) } label: {
                                Image(systemName: "chevron.right").frame(width: 44, height: 54)
                            }
                            .disabled(index == neighbours.items.count - 1)
                            .accessibilityLabel("Next attachment")
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 6)
                    }
                }
                #else
                page(index)
                    .id(index)
                    .transition(.opacity)
                if chrome && neighbours.items.count > 1 {
                    VStack {
                        Spacer()
                        HStack(spacing: 16) {
                            Button { move(-1) } label: { Image(systemName: "chevron.left") }
                                .disabled(index == 0).accessibilityLabel("Previous attachment")
                            Text("\(index + 1) of \(neighbours.items.count)")
                                .monospacedDigit()
                            Button { move(1) } label: { Image(systemName: "chevron.right") }
                                .disabled(index == neighbours.items.count - 1).accessibilityLabel("Next attachment")
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .padding(.bottom, 12)
                    }
                }
                #endif
            }
            #if os(macOS)
            .simultaneousGesture(TapGesture().onEnded { chrome.toggle() })
            #endif
            .simultaneousGesture(DragGesture().onEnded { value in
                guard !zoomed else { return }
                #if os(iOS)
                if value.translation.height > 120, abs(value.translation.width) < 80 { close() }
                #else
                if abs(value.translation.width) > 80 { move(value.translation.width < 0 ? 1 : -1) }
                #endif
            })
            // Read failure state outside the lazy pages. A cache miss can
            // finish before a page first appears and leave a stale spinner.
            .overlay {
                if failures.contains(index) { failedPage(index) }
            }
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .statusBarHidden(!chrome)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(MatrixName.short(neighbours.items[index].sender)).font(.subheadline.weight(.semibold)).truncationMode(.middle)
                        Text(neighbours.items[index].date, format: .dateTime.month().day().hour().minute())
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                }
            }
            .toolbar(chrome ? .visible : .hidden, for: .navigationBar)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", action: close) }
                if let open = neighbours.openMessage, let event = neighbours.items[index].eventID {
                    ToolbarItem(placement: .automatic) {
                        Button("Show in Conversation", systemImage: "text.bubble") {
                            #if os(macOS)
                            close()
                            #endif
                            open(event)
                        }
                        .accessibilityIdentifier("media.showMessage")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if let image = pages[index]?.image {
                        #if os(macOS)
                        ShareLink(item: Image(nsImage: image), preview: SharePreview(title, image: Image(nsImage: image)))
                        #else
                        if let original = neighbours.items[index].loadFile {
                            Button("Share Original", systemImage: "square.and.arrow.up") {
                                let selected = index
                                sharing = true
                                shareTask = Task {
                                    defer { sharing = false }
                                    let file = await original()
                                    guard selected == index, !Task.isCancelled else { return }
                                    if let file { AttachmentFiles.share(file) } else { shareFailed = true }
                                }
                            }.disabled(sharing)
                        } else {
                            ShareLink(item: Image(uiImage: image), preview: SharePreview(title, image: Image(uiImage: image)))
                        }
                        #endif
                    } else if let source = pages[index]?.source {
                        ShareLink(item: source.url, preview: SharePreview(title))
                    }
                }
            }
        }
        #if os(macOS)
        // On black, whatever the app's appearance.
        .preferredColorScheme(.dark)
        .focusable()
        .onAppear { installNavigation { move($0) } }
        .onKeyPress(.leftArrow) { move(-1); return .handled }
        .onKeyPress(.rightArrow) { move(1); return .handled }
        #endif
        .onDisappear {
            #if os(iOS)
            shareTask?.cancel()
            #endif
        }
        .alert("Original unavailable", isPresented: $shareFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check your connection and sign-in, then try again.")
        }
        .task(id: "\(index)-\(retry)") {
            zoomed = false
            titleChanged(title)
            let retained = Set(neighbours.window(around: index, radius: Self.retainedRadius))
            pages = pages.filter { retained.contains($0.key) }
            failures = failures.intersection(retained)
            let selected = index
            let targets = [selected] + neighbours.window(around: selected, radius: 1).filter { $0 != selected }
            for target in targets {
                guard !Task.isCancelled, selected == index else { return }
                guard pages[target] == nil, !failures.contains(target) else { continue }
                let item = neighbours.items[target]
                // A swipe must not automatically download adjacent movies
                // or cache failures for pages the user has not opened.
                if target != index, (item.kind == .video || (item.size ?? .max) > 8_000_000) { continue }
                if item.kind == .video {
                    let file = await MediaTransfer.$viewingPreview.withValue(true, operation: { await item.loadFile?() })
                    guard !Task.isCancelled else { return }
                    if let file { pages[target] = LoadedMediaPage(source: file) }
                    else if target == index { failures.insert(target) }
                    continue
                }
                // Open large originals directly from disk. A truncated in-memory
                // copy must also pass through the size-checked file path.
                let fromDisk = (item.size ?? 0) > 8_000_000 && item.loadFile != nil
                let data = fromDisk ? nil : await item.load(isSelected: target == selected)
                guard !Task.isCancelled else { return }
                if let data, item.size == nil || item.size == 0 || item.size == UInt64(data.count),
                   let image = await ImageDecoding.decodedThumbnail(from: data, maxPixelSize: Self.maximumPixels) {
                    guard !Task.isCancelled else { return }
                    var page = LoadedMediaPage(image: image)
                    #if os(iOS)
                    if data.count <= 8_000_000,
                       AnimatedImageFormat.identify(mimeType: item.mimeType, filename: item.filename, data: data) == .webP,
                       ImageDecoding.isAnimated(data) { page.webP = data }
                    #endif
                    pages[target] = page
                } else if target == index, !Task.isCancelled {
                    if let file = await MediaTransfer.$viewingPreview.withValue(true, operation: { await item.loadFile?() }) {
                        defer { withExtendedLifetime(file) {} }
                        let image = await ImageDecoding.decodedThumbnail(file: file.url, maxPixelSize: Self.maximumPixels)
                        guard !Task.isCancelled else { return }
                        if let image {
                            pages[target] = LoadedMediaPage(image: image)
                            continue
                        }
                    }
                    if !Task.isCancelled { failures.insert(target) }
                }
            }
        }
    }

    @ViewBuilder private func page(_ number: Int) -> some View {
        if let page = pages[number] {
            if let image = page.image {
                #if os(iOS)
                ZoomingImage(image: animation?.index == number && number == index && playsWebP ? animation?.image ?? image : image,
                             description: neighbours.items[number].title, zoomed: $zoomed)
                    .task(id: number == index && playsWebP) {
                        guard number == index else { return }
                        animation = nil
                        guard playsWebP, let data = page.webP,
                              let result = await AnimatedImageView.animatedImage(from: data, isWebP: true),
                              !Task.isCancelled, number == index else { return }
                        animation = (number, result)
                    }
                #else
                MediaMacImage(image: image).id(number)
                #endif
            } else if let source = page.source {
                MediaPageVideo(source: source, active: number == index)
            }
        } else if !failures.contains(number) {
            ProgressView().accessibilityLabel("Loading attachment")
        }
    }

    @ViewBuilder private func failedPage(_ number: Int) -> some View {
        let expired = neighbours.items[number].needsSignIn()
        let symbol = neighbours.items[number].kind == .video ? "video.slash" : "photo"
        VStack(spacing: 14) {
            Image(systemName: expired ? "person.crop.circle.badge.exclamationmark" : symbol)
                .font(.system(size: 38, weight: .light)).foregroundStyle(.secondary)
            Text(expired ? "Sign In Again" : "Attachment Unavailable").font(.headline)
            Text(expired ? "Return to the conversation and sign in to download this attachment."
                 : "Check your connection. The original may no longer be available.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button {
                if expired { close() } else { failures.remove(number); retry += 1 }
            } label: {
                Label(expired ? "Close" : "Retry", systemImage: expired ? "xmark" : "arrow.clockwise")
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: 300).padding(24)
        .background(.regularMaterial, in: .rect(cornerRadius: 28))
        .padding(16)
    }

    private func move(_ delta: Int) {
        select(index + delta)
    }

    private func select(_ target: Int) {
        guard neighbours.items.indices.contains(target), target != index else { return }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) { index = target }
    }
}

#if os(iOS)
private struct MediaStripImage: View {
    let item: MediaNeighbours.Item
    let loaded: UIImage?
    @State private var thumbnail: UIImage?
    var body: some View {
        Group {
            if let image = loaded ?? thumbnail {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: item.kind == .video ? "video.fill" : "photo").foregroundStyle(.secondary)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if item.kind == .video {
                Image(systemName: "play.fill").font(.caption2).foregroundStyle(.white)
                    .padding(4).background(.black.opacity(0.7), in: Circle())
            }
        }
        .task(id: item.id) {
            guard loaded == nil, thumbnail == nil else { return }
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            let result = await item.thumbnail?()
            if !Task.isCancelled { thumbnail = result }
        }
        .onDisappear { thumbnail = nil }
    }
}
#endif

private struct LoadedMediaPage {
    #if os(macOS)
    var image: NSImage?
    #else
    var image: UIImage?
    var webP: Data?
    #endif
    var source: DownloadedMediaFile?
}

private struct MediaPageVideo: View {
    let source: DownloadedMediaFile
    let active: Bool
    @State private var player: AVPlayer?
    @State private var failed = false

    private func stop() {
        guard let player else { return }
        player.pause()
        player.replaceCurrentItem(with: nil)
        self.player = nil
    }

    var body: some View {
        Group {
            if failed {
                ContentUnavailableView("Can’t Play Video", systemImage: "video.slash",
                    description: Text("The video may be damaged or unsupported. Use Share to open the original in another app."))
            } else if let player, let item = player.currentItem {
                Group {
                    #if os(iOS)
                    MessageVideoPlayer(player: player)
                    #else
                    VideoPlayer(player: player)
                    #endif
                }
                    .accessibilityIdentifier("media.videoPlayer")
                    .onReceive(item.publisher(for: \.status)) { status in
                        if status == .failed { failed = true; stop() }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)) { _ in
                        failed = true
                        stop()
                    }
            } else if active {
                ProgressView()
            }
        }
        .task(id: active) {
            guard active else { stop(); return }
            failed = false
            let asset = AVURLAsset(url: source.url)
            let playable = try? await asset.load(.isPlayable)
            let track = try? await asset.loadTracks(withMediaType: .video).first
            guard !Task.isCancelled else { return }
            guard playable == true, track != nil else { failed = true; return }
            let next = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            player = next
            #if os(iOS)
            guard MessagePlayback.autoplay else { return }
            #endif
            next.play()
        }
        .onDisappear { stop() }
    }
}

#if os(macOS)
private final class PagingImageScrollView: ZoomingImageView {
    private var viewportSize = NSSize.zero
    override func layout() {
        super.layout()
        guard bounds.size != viewportSize, bounds.width > 0, bounds.height > 0 else { return }
        viewportSize = bounds.size
        fitToWindow()
    }
}

private struct MediaMacImage: NSViewRepresentable {
    let image: NSImage
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = PagingImageScrollView(image: image)
        return scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) {
        (view.documentView as? NSImageView)?.image = image
    }
}
#endif

/// Hosting cells can appear before they enter the viewport, including AppKit
/// measurement hosts. Sample only while waiting for a preview.
@MainActor
final class MediaViewport {
    #if os(macOS)
    weak var view: NSView?
    private var position: CGFloat? {
        guard let view, view.window != nil, !view.visibleRect.isEmpty,
              !view.isHiddenOrHasHiddenAncestor else { return nil }
        return view.convert(.zero as NSPoint, to: nil).y
    }
    #else
    weak var view: UIView?
    private var position: CGFloat? {
        guard let view, let window = view.window else { return nil }
        let frame = view.convert(view.bounds, to: window)
        var ancestor = view.superview
        var visible = frame.intersection(window.bounds)
        while let parent = ancestor {
            if parent.isHidden { return nil }
            if parent.clipsToBounds {
                visible = visible.intersection(parent.convert(parent.bounds, to: window))
            }
            ancestor = parent.superview
        }
        return visible.isEmpty ? nil : frame.minY
    }
    #endif

    func waitForVisibility(requireStill: Bool = false) async -> Bool {
        var dwell = MediaDwell()
        while !Task.isCancelled {
            if dwell.ready(y: position, at: .now, requireStill: requireStill) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }
}

#if os(macOS)
struct MediaProbe: NSViewRepresentable {
    let viewport: MediaViewport
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { viewport.view = view }
}
#else
struct MediaProbe: UIViewRepresentable {
    let viewport: MediaViewport
    func makeUIView(context: Context) -> UIView { UIView() }
    func updateUIView(_ view: UIView, context: Context) { viewport.view = view }
}
#endif

struct MediaDwell {
    private var entered: ContinuousClock.Instant?
    private var stationary: ContinuousClock.Instant?
    private var lastY: CGFloat?

    mutating func ready(y: CGFloat?, at now: ContinuousClock.Instant, requireStill: Bool) -> Bool {
        guard let y else {
            self = Self()
            return false
        }
        if entered == nil { entered = now }
        if lastY != y { stationary = now }
        lastY = y
        guard let entered, let stationary else { return false }
        if requireStill { return now - stationary >= .seconds(2) }
        return now - stationary >= .milliseconds(250) || now - entered >= .seconds(1)
    }
}
