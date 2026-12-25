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

import AVFoundation
import Foundation
import ImageIO
@testable import RelayKit
import Testing

/// Pins that a movie leaves for the server without the place it was filmed.
struct VideoLocationTests {

    /// Two frames, 16 × 16, located at the Eiffel Tower.
    private let located = URL(filePath: #filePath)
        .deletingLastPathComponent()
        .appending(path: "Fixtures/located.mov")

    @Test func posterIsOneUprightFrame() async throws {
        let rotated = located.deletingLastPathComponent().appending(path: "located-rotated.mp4")
        let poster = try #require(await VideoPoster.make(from: rotated))
        let source = try #require(CGImageSourceCreateWithData(poster.bytes as CFData, nil))
        #expect(CGImageSourceGetCount(source) == 1)
        #expect(poster.width == 32)
        #expect(poster.height == 64)
        #expect(poster.bytes.count <= 512 * 1024)
    }

    @Test func fixtureHasALocation() async throws {
        #expect(try await videoHasLocation(located))
    }

    @Test func exportRemovesTheLocation() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appending(path: "clip.mov")

        try await exportVideoRemovingLocation(from: located, to: output)

        #expect(try await !videoHasLocation(output))
        let tracks = try await AVURLAsset(url: output).loadTracks(withMediaType: .video)
        #expect(tracks.count == 1)
    }
}

extension VideoLocationTests {
    /// Synthetic 64 × 32 H.264 + silent AAC with a 90° display transform
    /// and ISO 3GPP location metadata, which AVFoundation can omit from .metadata.
    @Test(arguments: ["mp4", "m4v"])
    func rotatedMovieWithLocation(_ ext: String) async throws {
        let source = located.deletingLastPathComponent().appending(path: "located-rotated.mp4")
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "input." + ext)
        try FileManager.default.copyItem(at: source, to: input)
        let output = folder.appending(path: "shared." + ext)
        #expect(try await videoHasLocation(input))
        try await exportVideoRemovingLocation(from: input, to: output)
        #expect(try await !videoHasLocation(output))
        let file = try Data(contentsOf: output)
        #expect(file.range(of: Data("loci".utf8)) == nil)
        let asset = AVURLAsset(url: output)
        let duration = try await asset.load(.duration)
        #expect(abs(duration.seconds - 1) < 0.05)
        let sound = try await asset.loadTracks(withMediaType: .audio)
        #expect(sound.count == 1)
        let poster = await VideoPoster.make(from: output)
        #expect(poster?.width == 32)
        #expect(poster?.height == 64)
        #expect(poster?.bytes.starts(with: [0xff, 0xd8]) == true)
    }

    @Test func shortOrInvalidBoxesCannotPassAsClean() async throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        for bytes: [UInt8] in [[], [0, 0, 0, 24, 109, 111, 111, 118], [0, 0, 0, 1, 109, 100, 97, 116]] {
            try Data(bytes).write(to: url)
            await #expect(throws: (any Error).self) { _ = try await videoHasLocation(url) }
        }
    }
}
