import Foundation
import RelayInterface
import Testing
import UserNotifications
@testable import Metrix

@MainActor struct AlertChoiceTests {
    private func store() -> (AlertStore, UserDefaults, UserDefaults) {
        let defaults = UserDefaults(suiteName: "alerts-\(UUID())")!
        let mirror = UserDefaults(suiteName: "alerts-mirror-\(UUID())")!
        return (AlertStore(defaults: defaults, mirror: mirror), defaults, mirror)
    }

    @Test("The person comes before the conversation, its Space and the default")
    func precedence() {
        var choices = AlertChoices()
        #expect(choices.resolved(room: "!r", sender: "@a:x").tone == .system)
        choices[.everything].tone = .bell
        choices[.space("!s")].tone = .drop
        choices.spaceRooms["!s"] = ["!r"]
        #expect(choices.resolved(room: "!r", sender: "@a:x").tone == .drop)
        #expect(choices.resolved(room: "!other", sender: "@a:x").tone == .bell)
        choices[.room("!r")].tone = .glass
        #expect(choices.resolved(room: "!r", sender: "@a:x").tone == .glass)
        choices[.person("@a:x")].tone = .pulse
        #expect(choices.resolved(room: "!r", sender: "@a:x").tone == .pulse)
        #expect(choices.resolved(room: "!r", sender: nil).tone == .glass)
    }

    @Test("Sound and vibration are followed each by themselves")
    func independent() {
        var choices = AlertChoices()
        choices[.person("@a:x")].haptic = .long
        choices[.room("!r")].tone = .chime
        let result = choices.resolved(room: "!r", sender: "@a:x")
        #expect(result.tone == .chime)
        #expect(result.haptic == .long)
    }

    @Test("No sound is no sound on the Mac, which does not vibrate")
    func silent() {
        var choices = AlertChoices()
        #expect(choices.sound(room: "!r", sender: nil) == .default)
        choices[.everything].tone = .silent
        #expect(choices.sound(room: "!r", sender: nil) == nil)
        choices[.everything].haptic = .off
        #expect(choices.sound(room: "!r", sender: nil) == nil)
    }

    @Test("Every tone is in the app")
    func files() {
        for tone in AlertTone.allCases {
            guard let file = tone.file else { continue }
            #expect(Bundle.main.url(forResource: file, withExtension: "caf") != nil, "\(file)")
        }
        #expect(Bundle.main.url(forResource: "ToneSilent", withExtension: "caf") != nil)
    }

    @Test("A Space's conversations reach the notification extension")
    func spaces() {
        let (store, _, mirror) = store()
        let rooms = [RoomSummary(id: "!r", name: "R", parentSpaceIds: ["!s"]), RoomSummary(id: "!q", name: "Q")]
        store.set(AlertChoice(tone: .rise), for: .space("!s"), rooms: rooms)
        #expect(AlertChoices.load(from: mirror).resolved(room: "!r", sender: nil).tone == .rise)
        #expect(AlertChoices.load(from: mirror).resolved(room: "!q", sender: nil).tone == .system)
        // A conversation added later is found too; an empty list changes nothing.
        store.update(rooms: rooms + [RoomSummary(id: "!n", name: "N", parentSpaceIds: ["!s"])])
        store.update(rooms: [])
        #expect(AlertChoices.load(from: mirror).resolved(room: "!n", sender: nil).tone == .rise)
    }

    @Test("Signing out keeps only what is for everything")
    func signOut() {
        let (store, defaults, mirror) = store()
        store.set(AlertChoice(tone: .bell), for: .everything)
        store.set(AlertChoice(tone: .drop), for: .person("@a:x"))
        store.set(AlertChoice(tone: .drop), for: .room("!r"))
        store.set(AlertChoice(), for: .room("!r"))
        #expect(store.choices.rooms.isEmpty)
        store.forgetAccount()
        for saved in [defaults, mirror] {
            #expect(AlertChoices.load(from: saved) == AlertChoices(everything: AlertChoice(tone: .bell)))
        }
    }
}
