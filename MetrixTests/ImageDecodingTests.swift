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

import AppKit
import UniformTypeIdentifiers
import Foundation
import RelayInterface
import enum RelayKit.ConversationPreferences
import Testing
@testable import Metrix

/// Pins that a received image is decoded at display size, whatever size the
/// sender gave it.
struct ImageDecodingTests {

    /// A flat grey PNG: tiny to send, large once decoded.
    private func png(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0
        ))
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        return try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }

    @Test("An oversized image is decoded no larger than it is shown")
    func boundedDecode() throws {
        let data = try png(width: 6_000, height: 3_000)
        let image = try #require(ImageDecoding.thumbnail(from: data, maxPixelSize: 600))
        // The bitmap actually held. NSImage's representation reports pixel
        // counts at the screen's backing scale, which says nothing about memory.
        let bitmap = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(max(bitmap.width, bitmap.height) <= 600)
        #expect(bitmap.width == 2 * bitmap.height, "the aspect ratio survives")
    }

    @Test("Dimensions are read from the header, without decoding")
    func headerSize() throws {
        #expect(ImageDecoding.pixelSize(of: try png(width: 640, height: 480)) == CGSize(width: 640, height: 480))
        #expect(ImageDecoding.pixelSize(of: Data("not an image".utf8)) == nil)
    }

    @Test("Only reasonably sized images are animated at full size")
    func animationBound() throws {
        #expect(ImageDecoding.canAnimate(try png(width: 480, height: 270)))
        #expect(!ImageDecoding.canAnimate(try png(width: 4_000, height: 4_000)))
        #expect(!ImageDecoding.canAnimate(Data("not an image".utf8)))
    }

    @Test("Garbage is not an image")
    func garbage() {
        #expect(ImageDecoding.thumbnail(from: Data(repeating: 0xAB, count: 4_096), maxPixelSize: 300) == nil)
    }
}

extension ImageDecodingTests {
    @Test func convertedAvatarFormats() async throws {
        #expect(AvatarUpload.acceptedTypes.contains(.svg))
        #expect(AvatarUpload.acceptedTypes.contains(.webP))
        let svg = Data("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 20 10'><rect width='10' height='10' fill='red'/></svg>".utf8)
        let webp = try #require(Data(base64Encoded: "UklGRh4AAABXRUJQVlA4TBEAAAAvAQAAAA+w//Mf8x8VMqL/AQA="))
        for (ext, input, size) in [("SVG", svg, CGSize(width: 1024, height: 512)), ("webp", webp, CGSize(width: 2, height: 1))] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
            defer { try? FileManager.default.removeItem(at: url) }
            try input.write(to: url)
            let payload = try await AvatarUpload.load(url)
            #expect(payload.mimeType == "image/png")
            #expect(payload.data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
            #expect(ImageDecoding.pixelSize(of: payload.data) == size)
            if ext == "SVG" {
                let bitmap = try #require(NSBitmapImageRep(data: payload.data))
                #expect(bitmap.colorAt(x: 50, y: 50)?.alphaComponent == 1)
                #expect(bitmap.colorAt(x: 900, y: 50)?.alphaComponent == 0)
            }
        }
    }

    @Test func pickedAvatarUsesFileContents() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try png(width: 128, height: 64).write(to: url)
        let upload = try await AvatarUpload.load(url)
        #expect(upload.mimeType == "image/png")
        #expect(ImageDecoding.pixelSize(of: upload.data) == CGSize(width: 128, height: 64))
    }

    @Test func profileImage() throws {
        let payload = try AvatarUpload(png(width: 3200, height: 1600))
        #expect(payload.mimeType == "image/png")
        #expect(ImageDecoding.pixelSize(of: payload.data) == CGSize(width: 1024, height: 512))
        #expect(throws: (any Error).self) { try AvatarUpload(Data("not a photo".utf8)) }
    }
}

extension ImageDecodingTests {
    @MainActor @Test func privateRoomIconIsScopedAndSquare() async throws {
        let owner = "@icon-test-" + UUID().uuidString + ":example.org"
        let key = ConversationIcon.key(owner: owner, room: "!one:example.org")
        #expect(key != ConversationIcon.key(owner: owner, room: "!two:example.org"))
        #expect(key != ConversationIcon.key(owner: "@other:example.org", room: "!one:example.org"))
        #expect(key.hasSuffix(".icon"))
        let data = try await ConversationIcon.thumbnail(png(width: 2400, height: 1600))
        let size = try #require(ImageDecoding.pixelSize(of: data))
        #expect(size.width == size.height)
        #expect(size.width > 0 && size.width <= 768)
        let url = ConversationPreferences.photoURL(key: key)
        defer { try? FileManager.default.removeItem(at: url) }
        try ConversationIcon.save(data, key: key)
        #expect(try Data(contentsOf: url) == data)
        let thumbnail = await ImageDecoding.decodedThumbnail(file: url, maxPixelSize: 384)
        #expect(thumbnail != nil)
        do {
            _ = try await ConversationIcon.thumbnail(Data("invalid".utf8))
            Issue.record("Invalid icon was accepted")
        } catch {}
    }
}
