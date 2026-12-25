import Foundation
import Testing
@testable import RelayKit

@MainActor
struct RealtimeChatTests {
    @Test func tuwunelIdentityVector() throws {
        // tuwunel-ext upstream/src/service/livekit/tests.rs, MSC4195 appendix.
        let identity = "M3VnsLXrkbxIDINXO64u8PZzFyD9ZYFiQULR2dshWYs"
        let packet = ChatPacket(sender: "@alice:example.com", member: "memberABC", event: "$example", typing: nil)
        let data = try JSONEncoder().encode(packet)
        let decoded = try JSONDecoder().decode(ChatPacket.self, from: data)
        #expect(decoded.matches(identity))
        #expect(!decoded.matches("other"))
        let ambiguous = ChatPacket(sender: packet.sender, member: packet.member, event: "$example", typing: true)
        #expect(!ambiguous.matches(identity))
        let typing = ChatPacket(sender: packet.sender, member: packet.member, event: nil, typing: false)
        #expect(typing.matches(identity))
        #expect(ChatPacket.slot != "m.call#ROOM")
    }

    @Test func previewValidation() throws {
        let identity = "M3VnsLXrkbxIDINXO64u8PZzFyD9ZYFiQULR2dshWYs"
        var packet = ChatPacket(sender: "@alice:example.com", member: "memberABC", event: nil, typing: nil)
        #expect(!packet.matches(identity))
        packet.preview = "hello"
        #expect(packet.matches(identity))
        packet.preview = String(repeating: "가", count: 1400)
        #expect(!packet.matches(identity))
    }

    @Test func nativeTransportDiscovery() throws {
        for key in ["transports", "rtc_transports"] {
            let data = Data("""
            {"\(key)":[{"type":"livekit","livekit_service_url":"https://auth.example.org"},
            {"type":"livekit","url":"wss://legacy.example.org"},
            {"type":"m.livekit","url":"ws://sfu.example.org"},{"type":"m.livekit","url":"wss://sfu.example.org"}]}
            """.utf8)
            let url = try LiveKitCredentialService.chatTransport(data)
            #expect(url == "wss://sfu.example.org")
        }
        let local = Data(#"{"transports":[{"type":"m.livekit","url":"wss://127.0.0.1"}]}"#.utf8)
        #expect(throws: LiveKitCredentialError.self) { try LiveKitCredentialService.chatTransport(local) }
    }
}
