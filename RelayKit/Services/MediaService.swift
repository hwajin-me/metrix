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
        let task = Task<PlatformImage?, Never> { [weak self] in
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

                // Write to disk cache in the background.
                await self.writeDiskCache(key: cacheKey, data: data)
                if Task.isCancelled {
                    // ``reset()`` may have emptied the directory before this
                    // write finished.
                    try? FileManager.default.removeItem(
                        at: self.diskCacheURL.appending(path: self.diskFileName(for: cacheKey))
                    )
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
    func mediaContent(mxcURL: String, mediaSourceJSON: String? = nil, client: any ClientProxyProtocol) async -> Data? {
        let cacheKey = Self.mediaKey(mxcURL, mediaSourceJSON)

        // 1. In-memory cache hit.
        if let cached = mediaCache.object(forKey: cacheKey as NSString) {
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
            if let data = await ContentArchive.shared.read(cacheKey, account: account), !Task.isCancelled {
                self.mediaCache.setObject(data as NSData, forKey: cacheKey as NSString, cost: data.count)
                PerformanceSignposts.media.endInterval(PerformanceSignposts.MediaName.mediaContent, state, "archive")
                return data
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
                self.mediaCache.setObject(data as NSData, forKey: cacheKey as NSString, cost: data.count)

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
                    self.mediaCache.setObject(restored as NSData, forKey: cacheKey as NSString, cost: restored.count)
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
                flight.task = Task { [weak self, weak flight] in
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
