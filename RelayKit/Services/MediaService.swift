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

import Synchronization
import CoreGraphics
import CryptoKit
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import os
import RelayInterface

private let logger = Logger(subsystem: "RelayKit", category: "Media")

/// Caches and fetches Matrix media content (avatars, thumbnails, and full-resolution media).
///
/// ``MediaService`` wraps the SDK's media download APIs with a two-tier caching strategy:
///
/// 1. **In-memory** – `NSCache` for instant access to recently used images and data.
/// 2. **On-disk, avatars only** – `~/Library/Caches/Relay/avatar-cache/`, for persistence
///    across launches. Avatars are small (~2–10 KB each), rarely change, and are not
///    end-to-end encrypted. Full downloads also use the optional persistent archive.
///
/// Additionally, in-flight request deduplication ensures that multiple concurrent requests
/// for the same resource share a single network download rather than firing redundant requests
/// (the "thundering herd" problem that occurs during room switches and fast scrolling).
@MainActor
final class MediaService {
    weak var errorReporter: ErrorReporter?
    // Index only. The normal size/cost-limited cache still owns the images.
    private let avatarKeys: NSCache<NSString, NSString> = {
        let keys = NSCache<NSString, NSString>()
        keys.countLimit = 1_000
        return keys
    }()

    func cachedAvatar(mxcURL: String) -> PlatformImage? {
        guard let key = avatarKeys.object(forKey: mxcURL as NSString) else { return nil }
        return avatarCache.object(forKey: key)
    }

    private let avatarCache: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.countLimit = 1_000
        // And by size: a thousand large profile pictures are gigabytes.
        cache.totalCostLimit = 128 * 1024 * 1024
        return cache
    }()
    /// Limited by size: one video can be as large as hundreds of photos. What
    /// is dropped is read again from the SDK's encrypted store.
    private let mediaCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        #if os(iOS)
        cache.totalCostLimit = 64 * 1_024 * 1_024
        #else
        cache.totalCostLimit = 256 * 1_024 * 1_024
        #endif
        return cache
    }()

    /// In-flight avatar download tasks keyed by cache key, used to deduplicate
    /// concurrent requests for the same thumbnail.
    private var avatarInflight: [String: Task<PlatformImage?, Never>] = [:]

    /// Counts ``reset()`` calls: a write begun before one is not kept.
    private var resets = 0

    /// In-flight media download tasks keyed by cache key.
    private let mediaInflight = MediaDownloads()

    /// The on-disk cache directory, which holds avatar thumbnails only.
    ///
    /// Avatars are not end-to-end encrypted in Matrix — the homeserver and every
    /// room member see them — so a plain copy on disk exposes nothing new.
    /// Message media is the opposite, and is kept in memory here and in the
    /// SDK's encrypted store, never in this directory.
    private let budget = AvatarCacheBudget()
    private let diskCacheURL: URL = {
        #if DEBUG
        let subdirectory = "Relay/avatar-cache-debug"
        let legacy = "Relay/media-cache-debug"
        #else
        let subdirectory = "Relay/avatar-cache"
        let legacy = "Relay/media-cache"
        #endif
        // The directory this replaced held decrypted message media in the
        // clear. It is removed outright rather than migrated: nothing in it is
        // worth keeping that the SDK's store and a re-fetch do not provide.
        try? FileManager.default.removeItem(
            at: URL.cachesDirectory.appending(path: legacy, directoryHint: .isDirectory)
        )
        let url = URL.cachesDirectory.appending(path: subdirectory, directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// Returns a SHA-256 hex digest of the cache key, safe for use as a filename.
    nonisolated private func diskFileName(for cacheKey: String) -> String {
        let digest = SHA256.hash(data: Data(cacheKey.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Reads data from the on-disk cache, returning `nil` on miss.
    @concurrent
    private func readDiskCache(key: String) async -> Data? {
        let path = diskCacheURL.appending(path: diskFileName(for: key))
        guard let date = try? path.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              date >= (AvatarCacheBudget.expiry() ?? .distantPast),
              let data = try? Data(contentsOf: path) else { return nil }
        if Date().timeIntervalSince(date) > 60 {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
        }
        return data
    }

    /// Writes data to the on-disk cache. Errors are silently ignored.
    @concurrent
    private func writeDiskCache(key: String, data: Data) async {
        // A server decides what it sends as a thumbnail. One too large to be
        // one is shown but not kept, and the folder as a whole has a ceiling.
        guard data.count <= Self.diskCacheItemLimit else { return }
        let path = diskCacheURL.appending(path: diskFileName(for: key))
        guard !Task.isCancelled, (try? data.write(to: path, options: .atomic)) != nil else { return }
        await budget.charge(data.count, in: diskCacheURL)
    }

    func maintainAvatars() async {
        await budget.charge(0, in: diskCacheURL, force: true)
    }

    nonisolated static let diskCacheItemLimit = 2 * 1024 * 1024
    nonisolated static let diskCacheLimit = 256 * 1024 * 1024

    nonisolated static func trimDiskCache(at directory: URL, to limit: Int) {
        _ = AvatarCacheBudget.trim(directory, limit: limit, expiry: nil)
    }

    /// Returns cached avatar image data from the on-disk cache, if available.
    ///
    /// Does not trigger a network download. Used by the room cache writer to
    /// include avatar data in the share extension's room list without blocking.
    ///
    /// - Parameters:
    ///   - mxcURL: The `mxc://` URL of the avatar.
    ///   - size: The display size in points (the cache key uses 2x scale).
    /// - Returns: The cached image data, or `nil` if not cached.
    func cachedAvatarData(mxcURL: String, size: CGFloat) async -> Data? {
        guard size.isFinite, size > 0 else { return nil }
        let px = UInt64(min(size, 2048) * 2.0)
        let cacheKey = "\(mxcURL)_\(px)"
        return await readDiskCache(key: cacheKey)
    }

    // MARK: - Avatar Thumbnails

    /// Downloads and returns a thumbnail of a Matrix media URL as an `NSImage`.
    ///
    /// Uses a three-tier lookup: in-memory cache → on-disk cache → network download.
    /// Concurrent requests for the same thumbnail are deduplicated so only one network
    /// request is made.
    ///
    /// - Parameters:
    ///   - mxcURL: The `mxc://` URL of the media.
    ///   - size: The desired display size in points (the actual download is at 2x scale).
    ///   - client: The authenticated client proxy.
    /// - Returns: The thumbnail image, or `nil` if the download failed.
    func avatarThumbnail(mxcURL: String, size: CGFloat, client: any ClientProxyProtocol) async -> PlatformImage? {
        let scale = 2.0
        // swiftlint:disable:next identifier_name
        guard size.isFinite, size > 0 else { return nil }
        let px = UInt64(min(size, 2048) * scale)
        let cacheKey = "\(mxcURL)_\(px)"

        // 1. In-memory cache hit.
        if let cached = avatarCache.object(forKey: cacheKey as NSString) {
            PerformanceSignposts.media.emitEvent(
                PerformanceSignposts.MediaName.avatarThumbnail,
                "memory hit: \(size)pt"
            )
            return cached
        }

        // 2. Join an in-flight request if one exists for this key.
        if let inflight = avatarInflight[cacheKey] {
            PerformanceSignposts.media.emitEvent(
                PerformanceSignposts.MediaName.avatarThumbnail,
                "joined inflight: \(size)pt"
            )
            return await inflight.value
        }

        // 3. Start a new download task (covers disk check + network).
        let task = Task<PlatformImage?, Never>(priority: .background) { [weak self] in
            guard let self else { return nil }

            let state = PerformanceSignposts.media.beginInterval(
                PerformanceSignposts.MediaName.avatarThumbnail,
                "loading: \(size)pt"
            )

            // 3a. Check on-disk cache (runs off main actor).
            if let diskData = await self.readDiskCache(key: cacheKey),
               diskData.count <= MediaDownloadLimits.imageBytes,
               let image = await ImageDecoding.decodedThumbnail(from: diskData, maxPixelSize: CGFloat(px)),
               !Task.isCancelled {
                self.avatarCache.setObject(image, forKey: cacheKey as NSString, cost: Self.cost(of: image))
                self.avatarKeys.setObject(cacheKey as NSString, forKey: mxcURL as NSString)
                PerformanceSignposts.media.endInterval(
                    PerformanceSignposts.MediaName.avatarThumbnail,
                    state,
                    "disk hit: \(diskData.count) bytes"
                )
                return image
            }

            // 3b. Download from the network.
            do {
                let source = try MediaSource.fromUrl(url: mxcURL)
                let data = try await client.getMediaThumbnail(mediaSource: source, width: px, height: px)
                guard data.count <= MediaDownloadLimits.imageBytes else {
                    throw NSError(domain: "MediaLimit", code: 1, userInfo: [NSLocalizedDescriptionKey: "Media exceeds the 50 MB in-memory limit."])
                }
                guard !Task.isCancelled else {
                    PerformanceSignposts.media.endInterval(
                        PerformanceSignposts.MediaName.avatarThumbnail, state, "cancelled"
                    )
                    return nil
                }
                // The hosting server chooses the size — for someone's own
                // avatar, that can be their server. Decode no larger than shown.
                guard let image = await ImageDecoding.decodedThumbnail(from: data, maxPixelSize: CGFloat(px)) else {
                    PerformanceSignposts.media.endInterval(
                        PerformanceSignposts.MediaName.avatarThumbnail,
                        state,
                        "failed: invalid image data"
                    )
                    return nil
                }
                // Signed out while decoding: the caches are no longer this
                // account's to fill.
                guard !Task.isCancelled else {
                    PerformanceSignposts.media.endInterval(
                        PerformanceSignposts.MediaName.avatarThumbnail, state, "cancelled"
                    )
                    return nil
                }
                self.avatarCache.setObject(image, forKey: cacheKey as NSString, cost: Self.cost(of: image))
                self.avatarKeys.setObject(cacheKey as NSString, forKey: mxcURL as NSString)

                // Write to disk cache in the background: the picture is shown
                // without waiting for it.
                let session = self.resets
                Task(priority: .utility) {
                    guard session == self.resets else { return }
                    await self.writeDiskCache(key: cacheKey, data: data)
                    if session != self.resets {
                        // ``reset()`` may have emptied the directory before this
                        // write finished.
                        try? FileManager.default.removeItem(
                            at: self.diskCacheURL.appending(path: self.diskFileName(for: cacheKey))
                        )
                    }
                }

                PerformanceSignposts.media.endInterval(
                    PerformanceSignposts.MediaName.avatarThumbnail,
                    state,
                    "downloaded \(data.count) bytes"
                )
                return image
            } catch {
                PerformanceSignposts.media.endInterval(
                    PerformanceSignposts.MediaName.avatarThumbnail,
                    state,
                    "error: \(error.localizedDescription)"
                )
                return nil
            }
        }

        avatarInflight[cacheKey] = task
        let result = await task.value
        if avatarInflight[cacheKey] == task { avatarInflight[cacheKey] = nil }
        return result
    }

    // MARK: - Full Media Content

    /// Downloads the full-resolution content of a Matrix media URL.
    ///
    /// Results are cached in memory and on disk. Concurrent requests are deduplicated.
    ///
    /// - Parameters:
    ///   - mxcURL: The `mxc://` URL of the media.
    ///   - mediaSourceJSON: Optional JSON-serialized media source with encryption metadata.
    ///   - client: The authenticated client proxy.
    /// - Returns: The raw media data, or `nil` if the download failed.
    func localMediaPreview(mxcURL: String, mediaSourceJSON: String?, expectedSize: UInt64?,
                           pixels: UInt64, account: String) async -> PlatformImage? {
        let side = CGFloat(min(2048, max(1, pixels)))
        for key in Self.compatibleLocalKeys(mxcURL, mediaSourceJSON) {
            guard !Task.isCancelled else { return nil }
            if let cached = mediaCache.object(forKey: "\(key)_thumb_\(pixels)x\(pixels)" as NSString),
               let thumbnail = await ImageDecoding.decodedThumbnail(from: cached as Data, maxPixelSize: side) {
                return thumbnail
            }
            if let cached = mediaCache.object(forKey: ContentArchive.hash(key) as NSString),
               MatrixService.attachmentSizeMatches(actual: cached.length, expected: expectedSize),
               let thumbnail = await ImageDecoding.decodedThumbnail(from: cached as Data, maxPixelSize: side) {
                return thumbnail
            }
            if let file = await ContentArchive.shared.localMediaURL(key, account: account, expectedSize: expectedSize),
               let thumbnail = await ImageDecoding.decodedThumbnail(file: file, maxPixelSize: side) {
                return thumbnail
            }
        }
        return nil
    }

    func discardLocalOriginal(id: String) {
        mediaCache.removeObject(forKey: id as NSString)
    }

    func mediaContent(mxcURL: String, mediaSourceJSON: String? = nil, client: any ClientProxyProtocol) async -> Data? {
        let cacheKey = Self.mediaKey(mxcURL, mediaSourceJSON)
        let memoryKey = ContentArchive.hash(cacheKey) as NSString

        // 1. In-memory cache hit.
        if let cached = mediaCache.object(forKey: memoryKey) {
            PerformanceSignposts.media.emitEvent(
                PerformanceSignposts.MediaName.mediaContent,
                "memory hit: \(cached.count) bytes"
            )
            let data = cached as Data
            Task(priority: .utility) { [account = client.userID] in
                await ContentArchive.shared.reused(cacheKey, account: account, data: data)
            }
            return data
        }

        return await mediaInflight.fetch(cacheKey) { [weak self] in
            guard !Task.isCancelled else { return nil }
            guard let self else { return nil }

            let state = PerformanceSignposts.media.beginInterval(
                PerformanceSignposts.MediaName.mediaContent,
                "loading"
            )

            let account = client.userID
            let keys = Self.compatibleLocalKeys(mxcURL, mediaSourceJSON)
            let local = await ContentArchive.shared.readLocalMedia(keys, account: account)
            let archived: Data?
            if let local {
                archived = local
            } else {
                archived = await ContentArchive.shared.read(cacheKey, account: account)
            }
            if let data = archived, !Task.isCancelled {
                self.mediaCache.setObject(data as NSData, forKey: memoryKey, cost: data.count)
                PerformanceSignposts.media.endInterval(PerformanceSignposts.MediaName.mediaContent, state, "archive")
                return data
            }
            guard !MediaTransfer.localOnly else {
                PerformanceSignposts.media.endInterval(PerformanceSignposts.MediaName.mediaContent, state, "held back")
                return nil
            }
            do {
                let source = try Self.makeMediaSource(mxcURL: mxcURL, json: mediaSourceJSON)
                try Task.checkCancellation()
                let data = try await client.getMediaContent(mediaSource: source)
                guard data.count <= MediaDownloadLimits.contentBytes else {
                    throw NSError(domain: "MediaLimit", code: 1, userInfo: [NSLocalizedDescriptionKey: "Media exceeds the 50 MB decoding limit."])
                }
                // A logout cancels in-flight fetches. One finishing afterwards
                // must not put the previous session's media back in memory.
                guard !Task.isCancelled else {
                    PerformanceSignposts.media.endInterval(
                        PerformanceSignposts.MediaName.mediaContent, state, "cancelled"
                    )
                    return nil
                }
                Task(priority: .utility) {
                    await ContentArchive.shared.save(cacheKey, account: account, data: data)
                }
                self.mediaCache.setObject(data as NSData, forKey: memoryKey, cost: data.count)

                PerformanceSignposts.media.endInterval(
                    PerformanceSignposts.MediaName.mediaContent,
                    state,
                    "downloaded \(data.count) bytes"
                )
                return data
            } catch {
                if !Task.isCancelled, ErrorReporter.rejectedRefresh(error.localizedDescription) {
                    self.errorReporter?.sessionDoubted()
                }
                if !Task.isCancelled,
                   let restored = await ContentArchive.shared.read(cacheKey, account: account, waitForDrive: true),
                   !Task.isCancelled {
                    self.mediaCache.setObject(restored as NSData, forKey: memoryKey, cost: restored.count)
                    PerformanceSignposts.media.endInterval(PerformanceSignposts.MediaName.mediaContent, state, "restored")
                    return restored
                }
                PerformanceSignposts.media.endInterval(
                    PerformanceSignposts.MediaName.mediaContent,
                    state,
                    "error"
                )
                return nil
            }
        }
    }

    // MARK: - Media Thumbnails

    /// Downloads a thumbnail of a Matrix media URL at the specified pixel dimensions.
    ///
    /// Results are cached in memory only.
    ///
    /// - Parameters:
    ///   - mxcURL: The `mxc://` URL of the media.
    ///   - mediaSourceJSON: Optional JSON-serialized media source with encryption metadata.
    ///   - width: The desired thumbnail width in pixels.
    ///   - height: The desired thumbnail height in pixels.
    ///   - client: The authenticated client proxy.
    /// - Returns: The thumbnail data, or `nil` if the download failed.
    func mediaThumbnail(mxcURL: String, mediaSourceJSON: String? = nil, width: UInt64, height: UInt64, client: any ClientProxyProtocol) async -> Data? {
        let cacheKey = "\(Self.mediaKey(mxcURL, mediaSourceJSON))_thumb_\(width)x\(height)"

        if let cached = mediaCache.object(forKey: cacheKey as NSString) {
            PerformanceSignposts.media.emitEvent(
                PerformanceSignposts.MediaName.avatarThumbnail,
                "thumb memory hit: \(width)x\(height)"
            )
            return cached as Data
        }

        // The SDK does not say whether it has one: it would fetch it.
        guard !MediaTransfer.localOnly else { return nil }

        return await mediaInflight.fetch(cacheKey) { [weak self] in
            guard !Task.isCancelled else { return nil }
            guard let self else { return nil }

            let state = PerformanceSignposts.media.beginInterval(
                PerformanceSignposts.MediaName.avatarThumbnail,
                "thumb loading: \(width)x\(height)"
            )

            // Derived thumbnails stay in memory and the SDK cache.
            // Only full downloads enter the persistent archive.
            do {
                let source = try Self.makeMediaSource(mxcURL: mxcURL, json: mediaSourceJSON)
                // An encrypted source can make the SDK fetch the entire
                // attachment. Only a separate poster is safe in that case.
                guard source.toJson() == (try MediaSource.fromUrl(url: mxcURL)).toJson() else {
                    PerformanceSignposts.media.endInterval(PerformanceSignposts.MediaName.avatarThumbnail, state, "encrypted")
                    return nil
                }
                let data = try await client.getMediaThumbnail(mediaSource: source, width: width, height: height)
                guard data.count <= MediaDownloadLimits.imageBytes else {
                    throw NSError(domain: "MediaLimit", code: 1, userInfo: [NSLocalizedDescriptionKey: "Media exceeds the 50 MB in-memory limit."])
                }
                guard !Task.isCancelled else {
                    PerformanceSignposts.media.endInterval(
                        PerformanceSignposts.MediaName.avatarThumbnail, state, "thumb cancelled"
                    )
                    return nil
                }
                self.mediaCache.setObject(data as NSData, forKey: cacheKey as NSString, cost: data.count)

                PerformanceSignposts.media.endInterval(
                    PerformanceSignposts.MediaName.avatarThumbnail,
                    state,
                    "thumb downloaded \(data.count) bytes"
                )
                return data
            } catch {
                if !Task.isCancelled, ErrorReporter.rejectedRefresh(error.localizedDescription) {
                    self.errorReporter?.sessionDoubted()
                }
                PerformanceSignposts.media.endInterval(
                    PerformanceSignposts.MediaName.avatarThumbnail,
                    state,
                    "thumb error"
                )
                return nil
            }
        }
    }

    // Distinguish different encrypted sources and avoid retaining raw keys in cache names.
    nonisolated static func mediaKey(_ url: String, _ json: String?) -> String {
        let source = json.map { Data(SHA256.hash(data: Data($0.utf8))).base64EncodedString() } ?? ""
        return "\(url.utf8.count):\(url):\(source)"
    }

    // Older plain attachments may use either the URL or its serialized
    // Matrix source. Encrypted sources must always match their exact key.
    nonisolated static func compatibleLocalKeys(_ url: String, _ json: String?) -> [String] {
        let key = mediaKey(url, json)
        guard let plain = try? MediaSource.fromUrl(url: url) else { return [key] }
        let canonical = plain.toJson()
        guard let json else { return [key, mediaKey(url, canonical)] }
        guard let parsed = try? MediaSource.fromJson(json: json), parsed.toJson() == canonical else { return [key] }
        let alternatives = [mediaKey(url, nil), mediaKey(url, canonical)].filter { $0 != key }
        return [key] + alternatives
    }

    // MARK: - Media Source Construction

    /// Creates a ``MediaSource`` from either a JSON-serialized source (preserving encryption
    /// metadata) or a plain `mxc://` URL.
    ///
    /// Encrypted media requires the full JSON representation (containing keys, IV, and hashes)
    /// to be decrypted after download. When `json` is `nil`, falls back to constructing a
    /// plain source from the URL alone.
    nonisolated private static func makeMediaSource(mxcURL: String, json: String?) throws -> MediaSource {
        if let json {
            return try MediaSource.fromJson(json: json)
        }
        return try MediaSource.fromUrl(url: mxcURL)
    }

    // MARK: - Cache Management

    /// Removes all cached avatars and media data (in-memory and on disk).
    ///
    /// Called during logout to ensure stale media from the previous session
    /// is not served after the next login.
    func reset() {
        resets &+= 1
        // Cancelled rather than merely forgotten: a fetch still running would
        // otherwise complete after this and repopulate the caches with the
        // session being signed out of.
        avatarInflight.values.forEach { $0.cancel() }
        mediaInflight.cancelAll()
        avatarCache.removeAllObjects()
        avatarKeys.removeAllObjects()
        mediaCache.removeAllObjects()
        avatarInflight.removeAll()

        // The disk cache is moved aside at once and removed off the main
        // thread: thousands of files would hold the sign-out up.
        let fm = FileManager.default
        let aside = diskCacheURL.deletingLastPathComponent()
            .appendingPathComponent("\(diskCacheURL.lastPathComponent)-removed-\(UUID().uuidString)")
        if (try? fm.moveItem(at: diskCacheURL, to: aside)) != nil {
            try? fm.createDirectory(at: diskCacheURL, withIntermediateDirectories: true)
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: aside) }
        } else if let contents = try? fm.contentsOfDirectory(at: diskCacheURL, includingPropertiesForKeys: nil) {
            for fileURL in contents { try? fm.removeItem(at: fileURL) }
        }
    }

    /// Roughly the bytes an image takes decoded.
    private static func cost(of image: PlatformImage) -> Int {
        #if os(macOS)
        let pixels = image.representations.first.map { $0.pixelsWide * $0.pixelsHigh } ?? 0
        return max(1, pixels > 0 ? pixels * 4 : Int(image.size.width * image.size.height * 4))
        #else
        return max(1, Int(image.size.width * image.scale * image.size.height * image.scale * 4))
        #endif
    }
}

/// Each consumer can leave independently. A completion from an old session
/// must never finish a replacement request for the same resource.
@MainActor
final class MediaDownloads {
    private final class Flight {
        var waiters: [UUID: CheckedContinuation<Data?, Never>] = [:]
        var task: Task<Void, Never>?
    }
    private var active: [String: Flight] = [:]

    func fetch(_ key: String, load: @escaping @MainActor () async -> Data?) async -> Data? {
        guard !Task.isCancelled else { return nil }
        // One that may not download must not answer for one that may.
        let key = MediaTransfer.localOnly ? key + "#local" : key
        let id = UUID()
        let result: Data? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let flight = active[key] {
                    flight.waiters[id] = continuation
                    return
                }
                let flight = Flight()
                active[key] = flight
                flight.waiters[id] = continuation
                flight.task = Task(priority: MediaTransfer.priority) { [weak self, weak flight] in
                    guard !Task.isCancelled else { return }
                    let data = await load()
                    guard let self, let flight, self.active[key] === flight else { return }
                    self.active[key] = nil
                    for waiter in flight.waiters.values { waiter.resume(returning: data) }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let flight = self.active[key],
                      let waiter = flight.waiters.removeValue(forKey: id) else { return }
                if flight.waiters.isEmpty {
                    self.active[key] = nil
                    flight.task?.cancel()
                }
                waiter.resume(returning: nil)
            }
        }
        return Task.isCancelled ? nil : result
    }

    func cancelAll() {
        for flight in active.values {
            flight.task?.cancel()
            for waiter in flight.waiters.values { waiter.resume(returning: nil) }
        }
        active.removeAll()
    }
}

/// Owns the SDK temporary file until its last consumer releases it.
public final class DownloadedMediaFile: Sendable {
    public let url: URL
    private let handle: MediaFileHandle?

    init(archived url: URL) {
        self.url = url
        handle = nil
    }

    #if DEBUG && os(iOS) && targetEnvironment(simulator)
    /// Test videos are staged by the simulator UI harness into the app sandbox.
    public static func simulatorVideoFixture() -> DownloadedMediaFile? {
        let url = URL.temporaryDirectory.appending(path: "metrix-ui/qa-video.mp4")
        let copy = URL.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
        do { try FileManager.default.copyItem(at: url, to: copy) } catch { return nil }
        return DownloadedMediaFile(archived: copy)
    }
    #endif

    deinit {
        if handle == nil { try? FileManager.default.removeItem(at: url) }
    }

    init(handle: MediaFileHandle) throws {
        self.handle = handle
        self.url = URL(fileURLWithPath: try handle.path())
    }
}

extension MatrixService {
    nonisolated static func attachmentSizeMatches(actual: Int?, expected: UInt64?) -> Bool {
        guard let actual, actual >= 0 else { return false }
        if actual == 0 { return expected == 0 }
        return expected.map { $0 == 0 || UInt64(actual) == $0 } ?? true
    }

    @concurrent
    private static func attachmentSize(at url: URL) async -> Int? {
        try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
    }

    public func attachmentFile(mxcURL: String, mediaSourceJSON: String?, filename: String, mimeType: String?,
                               expectedSize: UInt64? = nil) async throws -> DownloadedMediaFile {
        guard let client = currentClient else { throw URLError(.userAuthenticationRequired) }
        if mxcURL.hasPrefix(TimelineViewModel.livePicturePrefix) {
            // Held in memory until the event comes. The copy goes when it is let go.
            guard let data = await mediaContent(mxcURL: mxcURL, mediaSourceJSON: nil) else { throw URLError(.resourceUnavailable) }
            let type = (filename as NSString).pathExtension.filter { $0.isLetter || $0.isNumber }.prefix(8)
            let url = URL.temporaryDirectory.appending(path: UUID().uuidString + (type.isEmpty ? "" : "." + type))
            try data.write(to: url, options: .completeFileProtectionUnlessOpen)
            return DownloadedMediaFile(archived: url)
        }
        let key = MediaService.mediaKey(mxcURL, mediaSourceJSON)
        let account = client.userID
        if let url = await ContentArchive.shared.preview(key, account: account, filename: filename,
                                                         expectedSize: expectedSize) {
            let copy = DownloadedMediaFile(archived: url)
            try Task.checkCancellation()
            guard currentClient === client else { throw CancellationError() }
            return copy
        }
        try Task.checkCancellation()
        guard currentClient === client else { throw CancellationError() }
        let source: MediaSource
        if let json = mediaSourceJSON {
            source = try MediaSource.fromJson(json: json)
        } else {
            source = try MediaSource.fromUrl(url: mxcURL)
        }
        let type = mimeType ?? "application/octet-stream"
        var handle: MediaFileHandle
        do {
            handle = try await client.getMediaFile(mediaSource: source, filename: filename, mimeType: type)
        } catch {
            guard !Task.isCancelled, currentClient === client,
                  let url = await ContentArchive.shared.preview(key, account: account, filename: filename,
                                                                waitForDrive: true, expectedSize: expectedSize)
            else { throw error }
            let copy = DownloadedMediaFile(archived: url)
            try Task.checkCancellation()
            guard currentClient === client else { throw CancellationError() }
            return copy
        }
        var file = try DownloadedMediaFile(handle: handle)
        var size = await Self.attachmentSize(at: file.url)
        try Task.checkCancellation()
        guard currentClient === client else { throw CancellationError() }
        if !Self.attachmentSizeMatches(actual: size, expected: expectedSize) {
            handle = try await client.getMediaFile(mediaSource: source, filename: filename, mimeType: type,
                                                   useCache: false)
            file = try DownloadedMediaFile(handle: handle)
            size = await Self.attachmentSize(at: file.url)
            try Task.checkCancellation()
            guard currentClient === client else { throw CancellationError() }
        }
        let downloaded = file
        guard Self.attachmentSizeMatches(actual: size, expected: expectedSize) else {
            throw NSError(domain: "MediaIntegrity", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Downloaded attachment size does not match its message metadata."])
        }
        // Keep the SDK handle alive even if Quick Look closes before the copy finishes.
        Task(priority: .utility) {
            defer { withExtendedLifetime(downloaded) {} }
            await ContentArchive.shared.save(key, account: account, source: downloaded.url,
                                             replacingExisting: true)
        }
        return downloaded
    }
}

/// One queue per signed-in client. A transfer finishes after the SDK download
/// and any enabled archive copy have both completed.
@MainActor
final class IncomingMediaQueue {
    private let download: (MediaSource) async throws -> Void
    private var waiting: ArraySlice<(String, MediaSource)> = []
    private var active: [String: Task<Void, Never>] = [:]
    private var known = Set<String>()
    private var recent: [String] = []
    private var stopped = false
    private var rooms: [String: Room] = [:]
    private var scanner: Task<Void, Never>?
    private var inspections: [String: Task<Void, Never>] = [:]
    private var deferredSources: [String: MediaSource] = [:]
    private var recovery: Task<Void, Never>?
    var canRetry: () -> Bool = { true }
    /// While not, what came in waits. Whoever says so calls ``goOn()`` after.
    var mayDownload: () -> Bool = { true }
    enum Pending: Hashable { case room(String), file(String) }
    var onIncomplete: ((Pending) -> Void)?
    var onRecovered: ((Pending) -> Void)?
    var archiveSnapshot: ((String, [TimelineItem], Date) async -> Void)?
    let started = Date.now

    init(download: @escaping (MediaSource) async throws -> Void) {
        self.download = download
    }

    func stop() {
        stopped = true
        scanner?.cancel()
        recovery?.cancel()
        deferredSources.removeAll()
        for operation in inspections.values { operation.cancel() }
        inspections.removeAll()
        rooms.removeAll()
        for task in active.values { task.cancel() }
        active.removeAll()
        waiting.removeAll()
        known.removeAll()
        recent.removeAll()
    }

    func receive(_ type: MessageType) {
        switch type {
        case .image(let image): enqueue(image.source)
        case .video(let video): enqueue(video.source)
        case .file(let file): enqueue(file.source)
        case .audio(let audio): enqueue(audio.source)
        case .gallery(let gallery):
            for item in gallery.itemtypes {
                switch item {
                case .image(let image): enqueue(image.source)
                case .video(let video): enqueue(video.source)
                case .file(let file): enqueue(file.source)
                case .audio(let audio): enqueue(audio.source)
                case .other: break
                }
            }
        default: break
        }
    }

    // Coalesced unread updates can hide all but the last attachment in
    // muted rooms. Scan a single recent page at a time, separate from the UI.
    func scan(_ room: Room) {
        guard !stopped else { return }
        rooms[room.id()] = room
        startScanner()
    }

    private func startScanner() {
        guard !stopped, mayDownload(), scanner == nil, inspections.count < 2, !rooms.isEmpty else { return }
        scanner = Task(priority: .background) { [weak self] in
            guard let self else { return }
            defer { self.scanner = nil }
            while !Task.isCancelled, self.inspections.count < 2,
                  let id = self.rooms.keys.first(where: { self.inspections[$0] == nil }),
                  let next = self.rooms.removeValue(forKey: id) {
                self.inspections[id] = Task { [weak self] in
                    guard let self else { return }
                    let deadline = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(15)) } catch { return }
                        guard !Task.isCancelled else { return }
                        guard let self, !self.stopped, let operation = self.inspections[id] else { return }
                        // Some SDK calls outlive Swift cancellation. Flag the gap
                        // immediately so a full pass can reconcile it independently.
                        self.onIncomplete?(.room(id))
                        operation.cancel()
                    }
                    defer {
                        deadline.cancel()
                        self.inspections[id] = nil
                        self.startScanner()
                    }
                    for attempt in 0...2 {
                        if await self.inspect(next), !Task.isCancelled {
                            self.onRecovered?(.room(id))
                            return
                        }
                        guard !self.stopped, !Task.isCancelled, self.rooms[id] == nil else { break }
                        if attempt < 2 {
                            try? await Task.sleep(for: .milliseconds(attempt == 0 ? 350 : 1200))
                            if Task.isCancelled || self.rooms[id] != nil { break }
                        }
                    }
                    if !self.stopped, !Task.isCancelled, self.rooms[id] == nil { self.onIncomplete?(.room(id)) }
                }
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            }
        }
    }

    private func inspect(_ room: Room) async -> Bool {
        guard let timeline = try? await room.timelineWithConfiguration(configuration: MatrixService.historyConfiguration),
              !Task.isCancelled else { return false }
        let reachedStart = try? await timeline.paginateBackwards(numEvents: 100)
        guard !Task.isCancelled else { return false }
        // A page can return before the SDK projects its trailing events. Re-read
        // a fresh snapshot after deltas instead of applying positional edits twice.
        for attempt in 0..<4 {
            let observed = Date.now
            let (stream, sink) = AsyncStream<[TimelineDiff]>.makeStream(bufferingPolicy: .bufferingOldest(1))
            let changed = Mutex(false)
            let listener = SDKListener<[TimelineDiff]> { diffs in
                if case .dropped = sink.yield(diffs) { changed.withLock { $0 = true } }
            }
            let handle = await timeline.addListener(listener: listener)
            defer { sink.finish(); handle.cancel() }
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return false }
            sink.finish()
            var iterator = stream.makeAsyncIterator()
            guard let diffs = await iterator.next(), !Task.isCancelled else { return false }
            let unstable = changed.withLock { $0 }
            if unstable && attempt < 3 { continue }
            var sawRemote = false
            for diff in diffs {
                let items: [TimelineItem]
                switch diff {
                case .reset(let batch), .append(let batch): items = batch
                case .pushFront(let item), .pushBack(let item), .insert(_, let item), .set(_, let item): items = [item]
                default: continue
                }
                if !items.isEmpty {
                    await archiveSnapshot?(room.id(), items, observed)
                }
                for (index, item) in items.enumerated() {
                    if index.isMultiple(of: 64) { await Task.yield() }
                    guard !Task.isCancelled else { return false }
                    if let event = item.asEvent() {
                        if event.isRemote { sawRemote = true }
                        receive(event, snapshot: true)
                    }
                }
            }
            return !unstable && reachedStart != nil && (sawRemote || reachedStart == true)
        }
        return false
    }

    static func accepts(remote: Bool, own: Bool, origin: EventItemOrigin?, snapshot: Bool,
                        timestamp: Date, started: Date) -> Bool {
        guard remote else { return false }
        // Live diffs have already passed the initial snapshot. Trust sync
        // origin over wall clocks, which can disagree between homeservers.
        if !snapshot { return origin == .sync }
        return (origin == .sync || origin == .cache) && timestamp >= started
    }

    func receive(_ event: EventTimelineItem, snapshot: Bool = false) {
        guard Self.accepts(remote: event.isRemote, own: event.isOwn, origin: event.origin,
                           snapshot: snapshot, timestamp: Date(timeIntervalSince1970: Double(event.timestamp) / 1000),
                           started: started),
              case .msgLike(let content) = event.content,
              case .message(let message) = content.kind else { return }
        receive(message.msgType)
    }

    func enqueue(_ source: MediaSource) {
        guard !stopped, source.url().hasPrefix("mxc://") else { return }
        let key = MediaService.mediaKey(source.url(), source.toJson())
        guard known.insert(key).inserted else { return }
        deferredSources[key] = nil
        waiting.append((key, source))
        pump()
    }

    private func scheduleRecovery() {
        guard recovery == nil, mayDownload() else { return }
        recovery = Task(priority: .background) { [weak self] in
            var delay = 5
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, !self.stopped, !Task.isCancelled else { return }
                self.retryDeferred()
                if self.deferredSources.isEmpty && self.active.isEmpty && self.waiting.isEmpty {
                    self.recovery = nil
                    return
                }
                delay = min(delay * 2, 180)
            }
        }
    }

    func retryDeferred() {
        guard !stopped, !deferredSources.isEmpty, canRetry() else { return }
        let pending = deferredSources
        deferredSources.removeAll()
        for source in pending.values { enqueue(source) }
    }

    var isRecovering: Bool { recovery != nil }

    /// Called when what ``mayDownload`` says may have changed. While files are
    /// held back nothing wakes to look.
    func goOn() {
        guard mayDownload() else {
            recovery?.cancel()
            recovery = nil
            return
        }
        if !deferredSources.isEmpty { scheduleRecovery() }
        startScanner()
        pump()
    }

    private func pump() {
        while !stopped, mayDownload(), active.count < 2, !waiting.isEmpty {
            let (key, source) = waiting.removeFirst()
            if waiting.isEmpty { waiting = [] }
            else if waiting.startIndex >= 256 && waiting.startIndex >= waiting.count {
                waiting = ArraySlice(Array(waiting))
            }
            active[key] = Task(priority: .background) { [weak self, download] in
                do {
                    try Task.checkCancellation()
                    for attempt in 0...2 {
                        do {
                            try await MediaTransfer.$viewingPreview.withValue(false) { try await download(source) }
                            break
                        } catch {
                            guard attempt < 2, !(error is CancellationError) else { throw error }
                            try await Task.sleep(for: .milliseconds(attempt == 0 ? 250 : 1000))
                            try Task.checkCancellation()
                        }
                    }
                    guard let self, !self.stopped else { return }
                    self.onRecovered?(.file(key))
                    self.recent.append(key)
                    if self.recent.count > 512 { self.known.remove(self.recent.removeFirst()) }
                } catch {
                    self?.known.remove(key)
                    if let self, !self.stopped, !Task.isCancelled {
                        self.onIncomplete?(.file(key))
                        if self.deferredSources.count < 256 {
                            self.deferredSources[key] = source
                            self.scheduleRecovery()
                        }
                    }
                }
                self?.active[key] = nil
                self?.pump()
            }
        }
    }
}
