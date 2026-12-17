// MatrixFeatureTests.swift (this fork's overlay)

import CoreGraphics
import Foundation
import MatrixRustSDK
import Testing
@testable import Relay
@testable import RelayKit

/// What Plic reads out of a QR code has to be what went in, byte for byte.
struct QRPayloadTests {
    @Test(arguments: [20, 60, 125, 400, 900])
    func readsBackWhatWasDrawn(count: Int) throws {
        // Bytes over 0x7F and zeros: a sign-in code is keys, not text.
        let data = Data("MATRIX".utf8) + Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 200) }) + Data([0, 0])
        let image = try #require(QrCodeImage.draw(data))
        let scale = 8
        let size = (image.width + 8) * scale
        let context = try #require(CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 4 * scale, y: 4 * scale, width: image.width * scale, height: image.height * scale))
        #expect(QrCodeImage.read(try #require(context.makeImage())) == data)
    }

    @Test func survivesNonsense() {
        for length in 0..<40 {
            for byte in [UInt8(0), 0x10, 0x40, 0x4F, 0x7F, 0xFF] {
                _ = QRPayload.bytes(codewords: Data(repeating: byte, count: length), version: 1)
                _ = QRPayload.bytes(codewords: Data(repeating: byte, count: length), version: 40)
            }
        }
    }
}

struct WidgetTests {
    private func event(_ content: [String: Any], key: String = "w") -> [String: Any] {
        ["type": "im.vector.modular.widgets", "state_key": key, "sender": "@a:example.org", "content": content]
    }

    @Test func listsWhatCanBeOpened() {
        let widgets = MatrixService.widgets(in: [
            event(["type": "m.custom", "url": "https://example.org/w?u=$matrix_user_id", "name": "Board"]),
            event([:], key: "removed"),
            event(["type": "m.custom", "url": "http://example.org/"], key: "plain"),
            event(["type": "m.custom", "url": "javascript:alert(1)"], key: "script")
        ])
        #expect(widgets.map(\.name) == ["Board"])
        #expect(widgets.first?.host == "example.org")
    }

    @Test func givesNothingWithoutConsent() {
        let asked = WidgetCapabilities(
            read: [.messageLikeWithType(eventType: "m.room.message"), .stateWithType(eventType: "m.room.member")],
            send: [
                .messageLikeWithType(eventType: "m.room.message"), .messageLikeWithType(eventType: "m.room.redaction"),
                .stateWithType(eventType: "m.room.power_levels")
            ],
            requiresClient: true, updateDelayedEvent: true, sendDelayedEvent: true, downloadFiles: true
        )
        let none = WidgetPolicy(allowsRoomAccess: false).acquireCapabilities(capabilities: asked)
        #expect(none.read.isEmpty && none.send.isEmpty)
        let some = WidgetPolicy(allowsRoomAccess: true).acquireCapabilities(capabilities: asked)
        #expect(some.read.count == 1 && some.send.count == 1)
        for given in [none, some] {
            #expect(!given.requiresClient && !given.updateDelayedEvent && !given.sendDelayedEvent && !given.downloadFiles)
        }
    }
}

struct StickerPackTests {
    @Test func takesStickersOnly() {
        let pack = MatrixService.pack([
            "pack": ["display_name": "Cats"],
            "images": [
                "b": ["url": "mxc://example.org/b", "usage": ["sticker"], "info": ["w": 10, "h": 20]] as [String: Any],
                "a": ["url": "mxc://example.org/a"],
                "emoji": ["url": "mxc://example.org/e", "usage": ["emoticon"]] as [String: Any],
                "web": ["url": "https://example.org/track.png"]
            ] as [String: Any]
        ], id: "1", fallbackName: "Stickers", isOwn: false)
        #expect(pack.name == "Cats")
        #expect(pack.stickers.map(\.id) == ["a", "b"])
        #expect(pack.stickers.last?.height == 20)
    }
}

struct RegistrationTests {
    private func next(_ flows: [[String]], done: [String] = []) -> String? {
        Registration.nextStage(AuthChallenge(session: "s", flows: flows, completed: done, policies: [], message: nil))
    }

    @Test func prefersWhatPlicCanAskFor() {
        #expect(next([["m.login.recaptcha", "m.login.terms"], ["m.login.registration_token", "m.login.terms"]])
            == "m.login.registration_token")
        #expect(next([["m.login.dummy"]]) == "m.login.dummy")
        #expect(next([["m.login.recaptcha", "m.login.terms"]], done: ["m.login.recaptcha"]) == "m.login.terms")
        #expect(next([["m.login.dummy"]], done: ["m.login.dummy"]) == nil)
    }
}

struct MatrixHTTPTests {
    @Test func keepsIdentifiersInTheirSegment() throws {
        let http = try MatrixHTTP(homeserver: "https://example.org/base/", token: nil)
        let url = try http.url(["v3", "rooms", "!a/../../x?y#z:example.org", "state"])
        #expect(url.absoluteString
            == "https://example.org/base/_matrix/client/v3/rooms/%21a%2F..%2F..%2Fx%3Fy%23z%3Aexample.org/state")
        #expect(throws: (any Error).self) { try MatrixHTTP(homeserver: "http://example.org", token: nil) }
    }
}
