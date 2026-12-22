import Testing
@testable import RelayKit

struct ComposeKeyTests {
    @Test func returnMode() {
        #expect(ComposeKeyDecision.decide(key: "\r", setting: .return, hasMarkedText: false, mentionOpen: false) == .send)
        for modifiers in [(true, false, false), (false, true, false), (false, false, true)] {
            #expect(ComposeKeyDecision.decide(key: "\r", shift: modifiers.0, option: modifiers.1,
                                            command: modifiers.2, setting: .return,
                                            hasMarkedText: false, mentionOpen: false) == .newline)
        }
    }
    @Test func commandMode() {
        #expect(ComposeKeyDecision.decide(key: "\r", setting: .commandReturn, hasMarkedText: false, mentionOpen: false) == .newline)
        #expect(ComposeKeyDecision.decide(key: "\r", command: true, setting: .commandReturn, hasMarkedText: false, mentionOpen: false) == .send)
    }
    @Test func modifiedCommandReturn() {
        #expect(ComposeKeyDecision.decide(key: "\r", shift: true, command: true, setting: .commandReturn, hasMarkedText: false, mentionOpen: false) == .newline)
        #expect(ComposeKeyDecision.decide(key: "\r", option: true, command: true, setting: .commandReturn, hasMarkedText: false, mentionOpen: false) == .newline)
        #expect(ComposeKeyDecision.decide(key: "\r", control: true, setting: .return, hasMarkedText: false, mentionOpen: false) == .passThrough)
    }
    @Test func compositionAndMentions() {
        for setting in ComposeSendKey.allCases {
            #expect(ComposeKeyDecision.decide(key: "\r", command: true, setting: setting, hasMarkedText: true, mentionOpen: false) == .passThrough)
        }
        #expect(ComposeKeyDecision.decide(key: "\r", setting: .return, hasMarkedText: false, mentionOpen: true) == .passThrough)
        #expect(ComposeKeyDecision.decide(key: "x", setting: .return, hasMarkedText: false, mentionOpen: false) == .passThrough)
    }
}
