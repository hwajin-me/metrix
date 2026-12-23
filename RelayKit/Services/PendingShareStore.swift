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
import os
import RelayInterface

private nonisolated let logger = Logger(subsystem: "RelayKit", category: "PendingShareStore")

/// Manages pending share records and files in the app group container.
///
/// The share extension writes shared files and ``PendingShare`` records to the
/// app group container. The main app reads them, sends the attachments, and
/// removes the records once complete.
public enum PendingShareStore: Sendable {

    /// The name of the directory inside the app group container that holds
    /// pending share files.
    static let pendingSharesDirectory = {
        #if DEBUG
        "pending-shares-debug"
        #else
        "pending-shares"
        #endif
    }()

    /// The filename for the JSON manifest of pending share records.
    static let manifestFilename = {
        #if DEBUG
        "pending-shares-debug.json"
        #else
        "pending-shares.json"
        #endif
    }()

    /// The name of the file inside the app group container that holds the
    /// room list cache for the share extension.
    static let roomCacheFilename = {
        #if DEBUG
        "shareable-rooms-debug.json"
        #else
        "shareable-rooms.json"
        #endif
    }()

    // MARK: - Container URLs

    /// Returns the directory URL for pending share files, creating it if needed.
    static var pendingSharesDirectoryURL: URL? {
        guard let container = AppGroup.containerURL else {
            logger.error("App group container not available")
            return nil
        }
        let url = container.appending(
            path: pendingSharesDirectory,
            directoryHint: .isDirectory
        )
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            logger.error("Failed to create pending shares directory: \(error)")
            return nil
        }
        return url
    }

    // MARK: - Pending Share Records

    /// Saves a pending share record to the manifest.
    public static func save(_ share: PendingShare) {
        coordinated {
            var all = loadAll()
            all.append(share)
            writeManifest(all)
        }
    }

    /// Loads all pending share records.
    public static func loadAll() -> [PendingShare] {
        guard let container = AppGroup.containerURL else { return [] }
        let manifestURL = container.appending(path: manifestFilename)
        guard let data = try? Data(contentsOf: manifestURL) else { return [] }
        do {
            return try JSONDecoder().decode([PendingShare].self, from: data)
        } catch {
            logger.error("Failed to decode pending shares manifest: \(error)")
            return []
        }
    }

    /// Removes a pending share record by ID and deletes its associated files.
    public static func remove(id: UUID) {
        var removed: PendingShare?
        coordinated {
            var all = loadAll()
            guard let index = all.firstIndex(where: { $0.id == id }) else { return }
            removed = all.remove(at: index)
            writeManifest(all)
        }
        guard let share = removed else { return }

        // Clean up the shared files.
        guard let dir = pendingSharesDirectoryURL else { return }
        for filename in share.filenames {
            guard let fileURL = fileURL(for: filename) else { continue }
            try? FileManager.default.removeItem(at: fileURL)
        }
        _ = dir
    }

    /// The share the extension handed over last, if it is still waiting.
    ///
    /// The extension names it in a signal file; reading it consumes the
    /// signal, so each share is taken once. The caller stages the files,
    /// which copies them out, then calls ``remove(id:)``.
    public static func takeLatestShare() -> PendingShare? {
        guard let container = AppGroup.containerURL else { return nil }
        let signalURL = container.appending(path: "latest-share-id.txt")
        guard let idString = try? String(contentsOf: signalURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
            let shareId = UUID(uuidString: idString)
        else { return nil }
        try? FileManager.default.removeItem(at: signalURL)

        guard let share = loadAll().first(where: { $0.id == shareId }) else {
            logger.warning("Pending share not found: \(idString)")
            return nil
        }
        return share
    }

    /// Called once `staged` files have been copied out of the container. The
    /// rest, as on a full disk, stay with their record and are tried again.
    public static func finish(_ share: PendingShare, staged: [URL]) {
        for url in staged { try? FileManager.default.removeItem(at: url) }
        let waiting = share.filenames.compactMap { fileURL(for: $0) }
            .contains { FileManager.default.fileExists(atPath: $0.path) }
        if !waiting { remove(id: share.id) }
    }

    /// Returns the full file URL for a pending share's file within the container.
    /// Nil for a name that is not a plain file name: the manifest is shared
    /// with another process, and nothing outside the folder may be reached.
    public static func fileURL(for filename: String) -> URL? {
        let name = (filename as NSString).lastPathComponent
        guard name == filename, !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return nil }
        return pendingSharesDirectoryURL?.appending(path: name)
    }

    /// The app and the share extension both rewrite the manifest; one at a
    /// time, or the later write drops the other's record.
    private static func coordinated(_ change: () -> Void) {
        guard let container = AppGroup.containerURL else { return }
        var error: NSError?
        NSFileCoordinator().coordinate(
            writingItemAt: container.appending(path: manifestFilename), options: .forMerging, error: &error
        ) { _ in change() }
        if let error { logger.error("Failed to coordinate the pending shares manifest: \(error)") }
    }

    private static func writeManifest(_ shares: [PendingShare]) {
        guard let container = AppGroup.containerURL else { return }
        let manifestURL = container.appending(path: manifestFilename)
        do {
            let data = try JSONEncoder().encode(shares)
            try data.write(to: manifestURL, options: .atomic)
        } catch {
            logger.error("Failed to write pending shares manifest: \(error)")
        }
    }

    // MARK: - Room Cache

    /// Clearing the room list must leave unconsumed shares and their files alone.
    static func removeRoomCache(in container: URL? = AppGroup.containerURL) {
        guard let container else { return }
        try? FileManager.default.removeItem(at: container.appending(path: roomCacheFilename))
    }

    /// Writes the shareable room list cache to the app group container.
    ///
    /// Called by the main app after the room list is loaded or updated so the
    /// share extension has a recent snapshot of available rooms.
    public static func writeRoomCache(_ data: Data) {
        guard let container = AppGroup.containerURL else { return }
        let cacheURL = container.appending(path: roomCacheFilename)
        do {
            try data.write(to: cacheURL, options: .atomic)
        } catch {
            logger.error("Failed to write room cache: \(error)")
        }
    }

    /// The room list as ``writeRoomCache(_:)`` stores it.
    @concurrent
    public static func encodeRoomCache(_ rooms: [ShareableRoom]) async -> Data? {
        do {
            return try JSONEncoder().encode(rooms)
        } catch {
            logger.error("Failed to encode room cache: \(error)")
            return nil
        }
    }

    /// Loads the shareable room list cache from the app group container.
    ///
    /// Called by the share extension on launch to display the room picker.
    public static func loadRoomCache() -> [ShareableRoom] {
        guard let container = AppGroup.containerURL else { return [] }
        let cacheURL = container.appending(path: roomCacheFilename)
        guard let data = try? Data(contentsOf: cacheURL) else { return [] }
        do {
            return try JSONDecoder().decode([ShareableRoom].self, from: data)
        } catch {
            logger.error("Failed to decode room cache: \(error)")
            return []
        }
    }

    // MARK: - Sign-Out

    /// Deletes what the app group holds about the signed-in account: the room
    /// list the share extension offers, and any shares not yet sent.
    ///
    /// The room list sits outside the encrypted stores, with each room's name,
    /// avatar and last activity. Left behind, the share extension would keep
    /// offering the previous account's rooms after sign-out.
    ///
    /// - Parameter container: The app group container; a parameter so tests
    ///   can use a directory of their own.
    public static func removeAll(in container: URL? = AppGroup.containerURL) {
        guard let container else { return }
        for name in [roomCacheFilename, manifestFilename, pendingSharesDirectory] {
            try? FileManager.default.removeItem(at: container.appending(path: name))
        }
    }
}
