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
        var texts: [String] = []
        var failed = 0
        for inputItem in inputItems {
            for provider in inputItem.attachments ?? [] {
                if let text = await sharedText(provider: provider) {
                    texts.append(text)
                } else if let filename = await copyAttachment(provider: provider, to: pendingDir) {
                    savedFilenames.append(filename)
                } else {
                    failed += 1
                }
            }
        }
        // Text that came with the items, such as a page's title, when nothing
        // else carried words.
        if texts.isEmpty, let title = inputItems.lazy.compactMap({ $0.attributedContentText?.string }).first,
           !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, savedFilenames.isEmpty {
            texts.append(title)
        }
        let sharedText = texts.joined(separator: "\n")
        // All of what was chosen or none of it: a share that quietly left
        // items out would look complete to the person who sent it.
        guard failed == 0 else {
            for filename in savedFilenames {
                try? FileManager.default.removeItem(at: pendingDir.appending(path: filename))
            }
            throw savedFilenames.isEmpty && texts.isEmpty
                ? ShareError.noAttachments
                : ShareError.incomplete(failed: failed, total: failed + savedFilenames.count)
        }
        guard !savedFilenames.isEmpty || !sharedText.isEmpty else { throw ShareError.noAttachments }

        let share = PendingShare(
            roomId: roomId, filenames: savedFilenames, text: sharedText.isEmpty ? nil : sharedText
        )
        do {
            try savePendingShare(share)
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

    /// A web link, or plain words, shared as text rather than as a file. Nil
    /// for anything that is a file, which ``copyAttachment`` takes.
    private static func sharedText(provider: NSItemProvider) async -> String? {
        let fileTypes: [UTType] = [.image, .movie, .audio, .pdf, .fileURL]
        guard !fileTypes.contains(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) else {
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

    private static func copyAttachment(provider: NSItemProvider, to directory: URL) async -> String? {
        let supportedTypes: [UTType] = [.image, .movie, .audio, .pdf, .data]
        guard let matchingType = supportedTypes.first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) else {
            return nil
        }

        return await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: matchingType.identifier) { url, error in
                guard let url, error == nil else {
                    continuation.resume(returning: nil)
                    return
                }
                let filename = "\(UUID().uuidString)-\(url.lastPathComponent)"
                let destination = directory.appending(path: filename)
                do {
                    try FileManager.default.copyItem(at: url, to: destination)
                    continuation.resume(returning: filename)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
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
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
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
            existing.append(share)
            do {
                try JSONEncoder().encode(existing).write(to: manifestURL, options: .atomic)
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
        try id.uuidString.write(to: url, atomically: true, encoding: .utf8)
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
    case containerUnavailable
    case noAttachments
    case cancelled
    /// Some of the items could not be read; nothing was handed over.
    case incomplete(failed: Int, total: Int)

    var errorDescription: String? {
        switch self {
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
