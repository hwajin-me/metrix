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

import Foundation
import UniformTypeIdentifiers

/// Hands shared items over to the main app through the app group container.
///
/// The extension copies each item into the container, records which room it
/// is for, and names that record in a signal file. The main app picks the
/// record up when it next becomes active and stages the files in that room's
/// compose bar.
enum ShareHandoff {

    /// Copies the shared items into the container and records them for
    /// `roomId`. Throws when nothing could be handed over.
    static func handOver(_ inputItems: [NSExtensionItem], to roomId: String) async throws {
        guard let pendingDir = pendingSharesDirectoryURL() else {
            throw ShareError.containerUnavailable
        }

        var savedFilenames: [String] = []
        var committed = false
        defer {
            if !committed {
                for filename in savedFilenames {
                    try? FileManager.default.removeItem(at: pendingDir.appending(path: filename))
                }
            }
        }
        var texts: [String] = []
        var failed = 0
        for inputItem in inputItems {
            for provider in inputItem.attachments ?? [] {
                if let text = await sharedText(provider: provider) {
                    // A page often comes as its link and as "Title link": the
                    // link once. Other words are all kept.
                    texts.removeAll { isLink($0) && containsLink($0, in: text) }
                    if !texts.contains(where: { isLink(text) && containsLink(text, in: $0) }) { texts.append(text) }
                } else if savedFilenames.count >= 20 {
                    throw ShareError.limitExceeded
                } else if let filename = try await copyAttachment(provider: provider, to: pendingDir) {
                    savedFilenames.append(filename)
                } else {
                    failed += 1
                }
            }
        }
        // Words written with the items, such as a photo's caption or a page's
        // title, first.
        if let words = inputItems.lazy.compactMap({ item -> String? in
               // Without the placeholders that stand for attachments.
               let words = item.attributedContentText?.string
                   .replacingOccurrences(of: "\u{FFFC}", with: "")
                   .trimmingCharacters(in: .whitespacesAndNewlines)
               return words?.isEmpty == false ? words : nil
           }).first,
           !texts.contains(where: { holdsLines(words, in: $0) }) {
            texts.removeAll { isLink($0) ? containsLink($0, in: words) : holdsLines($0, in: words) }
            texts.insert(words, at: 0)
        }
        var sharedText = texts.joined(separator: "\n")
        var textInMessage = !sharedText.isEmpty
        // More than a message holds goes as a text file instead.
        if sharedText.utf8.count > maximumSharedTextBytes {
            let filename = "\(UUID().uuidString)-Shared Text.txt"
            let data = Data(sharedText.utf8)
            guard savedFilenames.count < 20 else { throw ShareError.limitExceeded }
            try checkCapacity(bytes: data.count, directory: pendingDir)
            if (try? writeProtected(data, to: pendingDir.appending(path: filename))) != nil {
                savedFilenames.append(filename)
                sharedText = ""
            } else {
                failed += 1
            }
            textInMessage = false
        }
        // All of what was chosen or none of it: a share that quietly left
        // items out would look complete to the person who sent it.
        guard failed == 0 else {
            for filename in savedFilenames {
                try? FileManager.default.removeItem(at: pendingDir.appending(path: filename))
            }
            throw savedFilenames.isEmpty && texts.isEmpty
                ? ShareError.noAttachments
                // The words go as one item: in the message, or in the file
                // that is already counted, saved or failed.
                : ShareError.incomplete(failed: failed, total: failed + savedFilenames.count + (textInMessage ? 1 : 0))
        }
        guard !savedFilenames.isEmpty || !sharedText.isEmpty else { throw ShareError.noAttachments }

        let share = PendingShare(
            roomId: roomId, filenames: savedFilenames, text: sharedText.isEmpty ? nil : sharedText
        )
        do {
            try savePendingShare(share)
            committed = true
        } catch {
            // Nothing points at the copies, so nothing would ever remove them.
            for filename in savedFilenames {
                try? FileManager.default.removeItem(at: pendingDir.appending(path: filename))
            }
            throw error
        }
        // Only a hint which to open first: the app takes every share it finds,
        // and an error here would have the person share the same files twice.
        try? writeLatestShareId(share.id)
    }

    // MARK: - Text Handling

    /// Whether shared text is just a link.
    private static func isLink(_ value: String) -> Bool {
        URL(string: value)?.scheme != nil && !value.contains(" ")
    }

    /// Whether `link` stands in `text` as a word of its own, not as the start
    /// of a longer link.
    /// Whether `part` appears in `text` as whole lines, so a short text is
    /// not taken for a piece of a longer word.
    private static func holdsLines(_ part: String, in text: String) -> Bool {
        let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        let wanted = trimmed.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        guard wanted.count <= lines.count else { return false }
        return (0...(lines.count - wanted.count)).contains { Array(lines[$0..<($0 + wanted.count)]) == wanted }
    }

    private static func containsLink(_ link: String, in text: String) -> Bool {
        text.split(whereSeparator: \.isWhitespace).contains { $0 == link }
    }

    /// The most shared text put in the compose bar; more is sent as a file.
    private static let maximumSharedTextBytes = 32 * 1024

    /// A web link, or plain words, shared as text rather than as a file. Nil
    /// for anything that is a file, which ``copyAttachment`` takes.
    private static func sharedText(provider: NSItemProvider) async -> String? {
        let fileTypes: [UTType] = [.image, .movie, .audio, .pdf, .fileURL]
        guard !fileTypes.contains(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) else {
            return nil
        }
        // A document from Files, named and with an extension, stays a file.
        if let name = provider.suggestedName, !(name as NSString).pathExtension.isEmpty,
           !provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            return nil
        }
        for type in [UTType.url, .plainText] where provider.hasItemConformingToTypeIdentifier(type.identifier) {
            let text: String? = await withCheckedContinuation { continuation in
                provider.loadItem(forTypeIdentifier: type.identifier) { item, _ in
                    switch item {
                    case let url as URL where !url.isFileURL:
                        continuation.resume(returning: url.absoluteString)
                    case let string as String where !string.isEmpty:
                        continuation.resume(returning: string)
                    case let attributed as NSAttributedString where attributed.length > 0:
                        continuation.resume(returning: attributed.string)
                    case let data as Data:
                        let string = String(data: data, encoding: .utf8)
                        continuation.resume(returning: string?.isEmpty == false ? string : nil)
                    default:
                        continuation.resume(returning: nil)
                    }
                }
            }
            if let text { return text }
        }
        return nil
    }

    // MARK: - File Handling

    private static func copyAttachment(provider: NSItemProvider, to directory: URL) async throws -> String? {
        let supportedTypes: [UTType] = [.image, .movie, .audio, .pdf, .data]
        guard let matchingType = supportedTypes.first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) else {
            return nil
        }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String?, Error>) in
            provider.loadFileRepresentation(forTypeIdentifier: matchingType.identifier) { url, error in
                guard let url, error == nil else {
                    continuation.resume(returning: nil)
                    return
                }
                let filename = "\(UUID().uuidString)-\(url.lastPathComponent)"
                let destination = directory.appending(path: filename)
                do {
                    let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                    guard values.isRegularFile == true, let size = values.fileSize else {
                        throw ShareError.limitExceeded
                    }
                    try checkCapacity(bytes: size, directory: directory)
                    try FileManager.default.copyItem(at: url, to: destination)
                    try protect(destination)
                    try FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: destination.path)
                    let copiedSize = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    guard copiedSize <= 200 * 1024 * 1024,
                          try pendingBytes(directory) <= 1024 * 1024 * 1024 else {
                        throw ShareError.limitExceeded
                    }
                    continuation.resume(returning: filename)
                } catch {
                    try? FileManager.default.removeItem(at: destination)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func pendingBytes(_ directory: URL) throws -> Int {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
            .reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
    }

    private static func checkCapacity(bytes: Int, directory: URL) throws {
        guard bytes >= 0, bytes <= 200 * 1024 * 1024,
              try pendingBytes(directory) <= 1024 * 1024 * 1024 - bytes else {
            throw ShareError.limitExceeded
        }
    }

    private static func protect(_ url: URL) throws {
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        #endif
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
    }

    private static func writeProtected(_ data: Data, to url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        try protect(url)
    }

    // MARK: - App Group Container

    private static let pendingSharesDir = {
        #if DEBUG
        "pending-shares-debug"
        #else
        "pending-shares"
        #endif
    }()

    private static let manifestFilename = {
        #if DEBUG
        "pending-shares-debug.json"
        #else
        "pending-shares.json"
        #endif
    }()

    private static func pendingSharesDirectoryURL() -> URL? {
        guard let container = AppGroup.containerURL else { return nil }
        let url = container.appending(
            path: pendingSharesDir,
            directoryHint: .isDirectory
        )
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try protect(url)
            let cutoff = Date.now.addingTimeInterval(-86_400)
            for file in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.contentModificationDateKey]) {
                if let date = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   date < cutoff { try FileManager.default.removeItem(at: file) }
            }
            return url
        } catch { return nil }
    }

    private static func savePendingShare(_ share: PendingShare) throws {
        guard let container = AppGroup.containerURL else { throw ShareError.containerUnavailable }
        let manifestURL = container.appending(path: manifestFilename)

        // Coordinated with the app, which removes records as it takes them.
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(
            writingItemAt: manifestURL, options: .forMerging, error: &coordinationError
        ) { _ in
            var existing: [PendingShare] = []
            if let data = try? Data(contentsOf: manifestURL) {
                existing = (try? JSONDecoder().decode([PendingShare].self, from: data)) ?? []
            }
            existing.removeAll { $0.timestamp < Date.now.addingTimeInterval(-86_400) }
            existing.append(share)
            do {
                try writeProtected(JSONEncoder().encode(existing), to: manifestURL)
            } catch {
                writeError = error
            }
        }
        if let error = writeError ?? coordinationError { throw error }
    }

    /// Writes the latest share ID to the app group container so the main app
    /// knows which pending share to pick up on activation.
    private static func writeLatestShareId(_ id: UUID) throws {
        guard let container = AppGroup.containerURL else { throw ShareError.containerUnavailable }
        let url = container.appending(path: "latest-share-id.txt")
        try writeProtected(Data(id.uuidString.utf8), to: url)
    }
}

// MARK: - PendingShare (local copy)

/// Lightweight copy of the ``PendingShare`` model for the share extension.
///
/// The extension does not link RelayInterface, so it uses its own identical
/// Codable struct.
private struct PendingShare: Codable {
    let id: UUID
    let roomId: String
    let filenames: [String]
    let timestamp: Date
    /// A shared link or words, for the compose bar.
    let text: String?

    init(roomId: String, filenames: [String], text: String?) {
        self.id = UUID()
        self.roomId = roomId
        self.filenames = filenames
        self.timestamp = .now
        self.text = text
    }
}

// MARK: - Errors

enum ShareError: Error, LocalizedError {
    case limitExceeded
    case containerUnavailable
    case noAttachments
    case cancelled
    /// Some of the items could not be read; nothing was handed over.
    case incomplete(failed: Int, total: Int)

    var errorDescription: String? {
        switch self {
        case .limitExceeded:
            "Share up to 20 attachments, each at most 200 MB. Pending shares must fit within 1 GB."
        case .containerUnavailable:
            "Could not access shared container."
        case .noAttachments:
            "No attachments found to share."
        case .cancelled:
            "Share cancelled."
        case .incomplete(let failed, let total):
            "\(failed) of \(total) items could not be read, so nothing was shared. Try again, or share them separately."
        }
    }
}
