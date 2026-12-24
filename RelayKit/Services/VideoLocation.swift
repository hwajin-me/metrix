// Copyright 2026 Denis Florent Media Group SRL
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

@preconcurrency import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The location identifiers a camera writes into a movie.
private nonisolated let locationIdentifiers: Set<AVMetadataIdentifier> = [
    .quickTimeMetadataLocationISO6709,
    .quickTimeUserDataLocationISO6709,
    .commonIdentifierLocation,
]

/// AVFoundation does not surface the ISO 3GPP location box in MP4/M4V.
/// Inspect only the box headers, skipping compressed samples (mdat) by offset.
/// A truncated structure must never be taken as proof that location is absent.
@concurrent
private func containsLocationBox(_ url: URL) async throws -> Bool {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    let length = try file.seekToEnd()
    var remaining = 65_536

    func containsLocation(in range: Range<UInt64>, depth: Int) throws -> Bool {
        guard depth <= 6 else { throw CocoaError(.fileReadCorruptFile) }
        var offset = range.lowerBound
        while offset < range.upperBound {
            try Task.checkCancellation()
            remaining -= 1
            let available = range.upperBound - offset
            guard remaining >= 0, available >= 8 else { throw CocoaError(.fileReadCorruptFile) }
            try file.seek(toOffset: offset)
            guard let header = try file.read(upToCount: 16), header.count >= 8 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let size = header.prefix(4).reduce(UInt64.zero) { ($0 << 8) | UInt64($1) }
            let type = header[4..<8].reduce(UInt32.zero) { ($0 << 8) | UInt32($1) }
            let headerSize: UInt64 = size == 1 ? 16 : 8
            let bytes: UInt64
            if size == 1 {
                guard header.count == 16 else { throw CocoaError(.fileReadCorruptFile) }
                bytes = header.suffix(8).reduce(UInt64.zero) { ($0 << 8) | UInt64($1) }
            } else {
                bytes = size == 0 ? available : size
            }
            guard bytes >= headerSize, bytes <= available else { throw CocoaError(.fileReadCorruptFile) }
            let end = offset + bytes
            switch type {
            case 0x6C6F6369, 0xA978797A: return true // loci, ©xyz
            case 0x6D6F6F76, 0x7472616B, 0x75647461: // moov, trak, udta
                if try containsLocation(in: (offset + headerSize)..<end, depth: depth + 1) { return true }
            default: break
            }
            offset = end
        }
        return false
    }
    guard length > 0 else { throw CocoaError(.fileReadCorruptFile) }
    return try containsLocation(in: 0..<length, depth: 0)
}

nonisolated func videoHasLocation(_ url: URL) async throws -> Bool {
    let asset = AVURLAsset(url: url)
    let items = try await asset.load(.metadata)
    if items.contains(where: { $0.identifier.map(locationIdentifiers.contains) ?? false }) { return true }
    guard ["mp4", "m4v", "mov", "3gp", "3g2"].contains(url.pathExtension.lowercased()) else { return false }
    return try await containsLocationBox(url)
}

/// Writes the movie at `source` to `destination` without its location and
/// other personal metadata.
///
/// The export passes the audio and video samples through untouched; only
/// the metadata is filtered, with the filter AVFoundation provides for
/// sharing.
nonisolated func exportVideoRemovingLocation(from source: URL, to destination: URL) async throws {
    let asset = AVURLAsset(url: source)
    guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
        throw CocoaError(.fileWriteUnknown)
    }
    session.metadataItemFilter = .forSharing()
    let type: AVFileType = switch destination.pathExtension.lowercased() {
    case "mp4": .mp4
    case "m4v": .m4v
    default: .mov
    }
    try await session.export(to: destination, as: type)
    guard try await !videoHasLocation(destination) else { throw CocoaError(.fileWriteUnknown) }
}

/// A generated still has no camera metadata. Rooms can render this poster
/// without downloading the whole video or relying on server-side decoding.
nonisolated struct VideoPoster: Sendable {
    let bytes: Data
    let width: UInt64
    let height: UInt64

    @concurrent
    static func make(from url: URL) async -> Self? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 512, height: 512)
        guard !Task.isCancelled, let image = try? await generator.image(at: .zero).image,
              !Task.isCancelled else { return nil }
        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.76] as CFDictionary)
        guard CGImageDestinationFinalize(dest), buffer.length <= 512 * 1024 else { return nil }
        return Self(bytes: buffer as Data, width: UInt64(image.width), height: UInt64(image.height))
    }
}
