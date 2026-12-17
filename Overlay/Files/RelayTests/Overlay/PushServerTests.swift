// PushServerTests.swift (this fork's overlay)

import Testing
@testable import RelayKit

struct PushServerTests {
    @Test func hostBecomesNotifyURL() {
        #expect(PushServer.normalized("matrix.example.org") == "https://matrix.example.org/_matrix/push/v1/notify")
        #expect(PushServer.normalized(" https://push.example.org/ ") == "https://push.example.org/_matrix/push/v1/notify")
        #expect(PushServer.normalized("https://push.example.org:8448/_matrix/push/v1/notify")
            == "https://push.example.org:8448/_matrix/push/v1/notify")
    }

    @Test func refusesWhatIsNotAGateway() {
        for text in ["", "http://push.example.org", "https://push.example.org/other", "https://u:p@push.example.org",
                     "https://push.example.org/?q=1", "ftp://push.example.org"] {
            #expect(PushServer.normalized(text) == nil, "\(text)")
        }
    }

    @Test func noGatewayUnlessChosen() {
        #expect(PushServer.url(chosen: "") == nil)
        #expect(PushServer.url(chosen: "nope://x") == nil)
        #expect(PushServer.url(chosen: "b.org") == "https://b.org/_matrix/push/v1/notify")
        #expect(PushServer.url(chosen: "", builtIn: "https://a/_matrix/push/v1/notify") == "https://a/_matrix/push/v1/notify")
    }
}
