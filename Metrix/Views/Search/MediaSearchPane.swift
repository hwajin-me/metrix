import RelayInterface
import RelayKit
import SwiftUI
import Vision

/// The media timeline is separate from the conversation, so paging search
/// results never moves the reader's scroll position.
struct MediaSearchPane: View {
    let rooms: [RoomSummary]
    let initialRoom: String?
    let text: String
    let select: (String, String) -> Void
    @State private var picked: String?
    @State private var choosing = false

    var body: some View {
        let room = rooms.first { $0.id == (picked ?? initialRoom) }
        VStack(spacing: 0) {
            Button { choosing = true } label: {
                HStack(spacing: UIArea.search.gap(10)) {
                    if let room {
                        AvatarView(name: room.name, mxcURL: room.avatarURL, size: UIArea.search.size(22), symbol: room.avatarSymbol)
                    } else {
                        Image(systemName: "bubble.left.and.bubble.right")
                    }
                    Text(room?.name ?? String(localized: "Choose a room")).lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold))
                }
                .padding(.horizontal, UIArea.search.gap(4))
            }
            .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.large)
            .accessibilityIdentifier("media.chooseRoom")
            .padding(.horizontal, UIArea.search.gap(12)).padding(.vertical, UIArea.search.gap(8))
            .disabled(rooms.isEmpty)
            .sheet(isPresented: $choosing) {
                MediaRoomPicker(rooms: rooms, selected: room?.id) { picked = $0 }
            }
            if let room {
                RoomMediaResults(room: room, text: text) { select(room.id, $0) }
                    .id(room.id)
            } else {
                ContentUnavailableView("Search media", systemImage: "photo.on.rectangle.angled",
                    description: Text("Choose a room to search filenames, captions and text in images."))
            }
        }
    }
}

/// Keep the media query intact while filtering a large room list separately.
private struct MediaRoomPicker: View {
    let rooms: [RoomSummary]
    let selected: String?
    let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var index = RoomSearchIndex()
    @State private var matches: (query: RoomSearchQuery, offsets: [Int])?

    var body: some View {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = term.isEmpty ? nil : RoomSearchQuery(text: term, rooms: rooms.map(RoomSearchQuery.Entry.init))
        let pending = query != nil && matches?.query != query
        let items = query == nil ? rooms : (pending ? [] : (matches?.offsets ?? []).map { rooms[$0] })
        SheetStack(title: "Choose a Room", search: $text, searchPrompt: "Find a room") {
            List(items) { room in
                Button {
                    select(room.id)
                    dismiss()
                } label: {
                    HStack(spacing: UIArea.search.gap(12)) {
                        AvatarView(name: room.name, mxcURL: room.avatarURL, size: UIArea.search.size(36), symbol: room.avatarSymbol)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(room.name).font(.headline).lineLimit(1)
                            Text(room.topic ?? room.directUserId ?? room.canonicalAlias ?? room.id)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if selected == room.id { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }.frame(minHeight: 46).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("media.room." + room.id)
            }
            #if os(macOS)
            .listStyle(.inset)
            #endif
            .overlay {
                if pending { ProgressView() }
                else if items.isEmpty { ContentUnavailableView.search(text: term) }
            }
            .task(id: query) {
                guard let query else { matches = nil; await index.clear(); return }
                let offsets = await index.search(query)
                guard !Task.isCancelled else { return }
                matches = (query, offsets)
            }
        }
        .sheetFrame(width: 440, height: 520)
    }
}

nonisolated struct OCRSource: Hashable, Sendable {
    let eventID: String
    let url: String
    let source: String?

    init?(_ message: TimelineMessage, reveal: Bool) {
        guard message.kind == .image, reveal || message.isOutgoing, let media = message.mediaInfo else { return nil }
        eventID = message.eventID
        url = media.mxcURL
        source = media.mediaSourceJSON
    }
}

nonisolated struct MediaSearchSnapshot: Sendable {
    let attachments: [TimelineMessage]
    let images: [OCRSource]

    init(_ messages: [TimelineMessage], reveal: Bool) {
        var items: [TimelineMessage] = []
        var sources: [OCRSource] = []
        for message in messages.reversed() {
            if Task.isCancelled { break }
            guard message.mediaInfo != nil, message.eventID.hasPrefix("$") else { continue }
            items.append(message)
            if let id = OCRSource(message, reveal: reveal) { sources.append(id) }
        }
        attachments = items
        images = sources
    }

    func filtered(_ text: String, reveal: Bool, recognized: [OCRSource: String]) -> [TimelineMessage] {
        let terms = text.split(whereSeparator: { $0.isWhitespace }).map { (String($0), EastAsianSearch(String($0))) }
        guard !terms.isEmpty else { return attachments }
        var results: [TimelineMessage] = []
        for message in attachments {
            if Task.isCancelled { return [] }
            guard let info = message.mediaInfo else { continue }
            let text = OCRSource(message, reveal: reveal).flatMap { recognized[$0] }
            let fields = [info.filename, info.caption, message.displayName, message.body, text].compactMap { $0 }
            if terms.allSatisfy({ term, matcher in
                fields.contains { $0.localizedStandardContains(term) || matcher?.match($0) != nil }
            }) { results.append(message) }
        }
        return results
    }
}

private struct RoomMediaResults: View {
    let room: RoomSummary
    let text: String
    let select: (String) -> Void
    @Environment(\.matrixService) private var service
    @AppStorage(MediaPreviewMode.key) private var previewMode = MediaPreviewMode.standard
    @State private var timeline: (any TimelineViewModelProtocol)?
    @State private var unavailable = false
    @State private var scan = false
    @State private var recognized: [OCRSource: String] = [:]
    @State private var failed = Set<OCRSource>()
    @State private var reader = ImageTextReader()
    @State private var loadingOlder = false

    private var reveal: Bool {
        RoomBehaviorStore.shared.overrides(for: room.id).showMediaPreviews
            ?? (service is DemoMatrixService || previewMode.reveals(isPrivate: room.isDirect))
    }

    private struct Source: Equatable {
        let version: UInt?
        let reveal: Bool
    }
    private struct Request: Equatable {
        let source: Source?
        let query: String
        let scan: Bool
        let revision: Int
    }
    @State private var snapshot = MediaSearchSnapshot([], reveal: false)
    @State private var loaded: Source?
    @State private var displayed: Request?
    @State private var filtered: [TimelineMessage] = []
    @State private var revision = 0

    private func imageText(_ message: TimelineMessage, visible: Bool) -> String? {
        guard scan, let key = OCRSource(message, reveal: visible) else { return nil }
        // Keep empty results cached, but let the row fall back to its caption.
        guard let text = recognized[key], !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    var body: some View {
        let visible = reveal
        let source = Source(version: timeline?.messagesVersion, reveal: visible)
        let request = Request(source: loaded, query: text, scan: scan, revision: revision)
        let images = snapshot.images
        let scanned = recognized.count + failed.count
        // Keep the current page during a refresh, but never across privacy or query changes.
        let sameScope = displayed?.query == text && displayed?.source?.reveal == visible && displayed?.scan == scan
        let results = sameScope ? filtered : []
        List {
            Section {
                Toggle(isOn: $scan) {
                    Label("Text in images", systemImage: "text.viewfinder")
                }
                if scan && loaded == source && scanned < images.count {
                    ProgressView(value: Double(scanned), total: Double(images.count)) {
                        Text("Reading images · \(scanned) of \(images.count)").font(.caption)
                    }
                }
            } footer: {
                if scan {
                    Text("Reads image previews on this device. Hidden images are skipped.")
                    if !failed.isEmpty {
                        Text("Couldn’t read \(failed.count) images.")
                    }
                } else {
                    Text("Search filenames, captions and senders in loaded media.")
                }
            }
            if unavailable {
                Text("Media unavailable").foregroundStyle(.secondary)
            } else if timeline == nil || (results.isEmpty && (timeline?.isLoading == true || loaded != source || displayed != request)) {
                ProgressView().frame(maxWidth: .infinity)
            } else if results.isEmpty {
                if !scan || scanned == images.count {
                    ContentUnavailableView.search(text: text)
                }
            } else {
                Section("Media · \(results.count)") {
                    ForEach(results) { message in
                        Button { select(message.eventID) } label: { row(message, visible: visible) }
                            .buttonStyle(.plain)
                    }
                }
            }
            if let timeline, !timeline.hasReachedStart, !timeline.isLoading {
                Button {
                    loadingOlder = true
                } label: {
                    Label("Search older media", systemImage: "clock.arrow.circlepath")
                }
                .disabled(loadingOlder || timeline.isLoadingMore)
                .task(id: loadingOlder) {
                    guard loadingOlder else { return }
                    await timeline.loadMoreHistory()
                    loadingOlder = false
                }
            }
        }
        #if os(macOS)
        .listStyle(.sidebar)
        #else
        .listStyle(.plain)
        #endif
        .task {
            guard let model = service.roomMedia(room.id) else {
                unavailable = true
                return
            }
            timeline = model
            await model.loadTimeline()
        }
        .task(id: source) {
            guard let timeline else { return }
            let messages = timeline.messages
            let job = Task.detached(priority: .userInitiated) { MediaSearchSnapshot(messages, reveal: visible) }
            let value = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled, timeline.messagesVersion == source.version else { return }
            if value.images != snapshot.images {
                let current = Set(value.images)
                recognized = recognized.filter { current.contains($0.key) }
                failed.formIntersection(current)
            }
            snapshot = value
            loaded = source
        }
        .task(id: request) {
            guard loaded == source else { return }
            if displayed?.query != text && !text.isEmpty {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            }
            let index = snapshot
            let ocr = scan ? recognized : [:]
            let job = Task.detached(priority: .userInitiated) {
                index.filtered(request.query, reveal: visible, recognized: ocr)
            }
            let value = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled else { return }
            filtered = value
            displayed = request
        }
        // An unrelated text message must not restart an in-flight image download.
        .task(id: scan && loaded?.reveal == visible ? images : nil) {
            guard scan else {
                recognized.removeAll()
                failed.removeAll()
                return
            }
            guard loaded?.reveal == visible else { return }
            var pending = 0
            var lastRefresh = ContinuousClock.now
            for id in images {
                guard !Task.isCancelled else { return }
                guard recognized[id] == nil, !failed.contains(id) else { continue }
                let data = await service.mediaThumbnail(mxcURL: id.url, mediaSourceJSON: id.source,
                                                        width: 1280, height: 1280)
                guard !Task.isCancelled else { return }
                if let data, let content = await reader.read(data) {
                    guard !Task.isCancelled else { return }
                    recognized[id] = content
                    pending += 1
                } else if !Task.isCancelled {
                    failed.insert(id)
                }
                // Cache each success immediately. Coalesce only the result filtering.
                if pending > 0 && (recognized.count == 1 || pending >= 6 || lastRefresh.duration(to: .now) >= .milliseconds(250)) {
                    revision &+= 1
                    lastRefresh = .now
                    pending = 0
                }
            }
            if !Task.isCancelled && pending > 0 { revision &+= 1 }
        }
    }

    private func row(_ message: TimelineMessage, visible: Bool) -> some View {
        let icon = switch message.kind {
        case .image: "photo"
        case .video: "film"
        case .audio: "waveform"
        default: "doc"
        }
        return HStack(spacing: UIArea.search.gap(10)) {
            Image(systemName: icon).font(.title3).foregroundStyle(.tint)
                .frame(width: UIArea.search.size(38), height: UIArea.search.size(42)).background(.tint.opacity(0.1), in: .rect(cornerRadius: Radius.medium, style: .continuous))
            VStack(alignment: .leading, spacing: UIArea.search.gap(3)) {
                Text(message.mediaInfo?.filename ?? message.body).font(.headline).lineLimit(1)
                Text("\(message.displayName) · \(message.timestamp.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let snippet = (imageText(message, visible: visible))
                    ?? message.mediaInfo?.caption, !snippet.isEmpty {
                    Text(snippet).font(.callout).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, UIArea.search.gap(4)).contentShape(.rect)
    }
}

actor ImageTextReader {
    // The actor owns configuration, execution and results. Only Vision’s
    // cancellation signal may be sent concurrently with perform().
    private final class Cancellation: @unchecked Sendable {
        let request: VNRecognizeTextRequest
        nonisolated init(_ request: VNRecognizeTextRequest) { self.request = request }
        nonisolated func cancel() { request.cancel() }
    }

    func read(_ data: Data) async -> String? {
        guard !Task.isCancelled else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ko-KR", "ja-JP", "en-US"]
        request.usesLanguageCorrection = true
        let cancellation = Cancellation(request)
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return nil }
            return autoreleasepool {
                do {
                    try VNImageRequestHandler(data: data, options: [:]).perform([request])
                    guard !Task.isCancelled else { return nil }
                    return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                } catch { return nil }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}
