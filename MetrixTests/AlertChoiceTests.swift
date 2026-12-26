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

    @Test func roomIconsSurviveMirroringAndDoNotChangeAudio() throws {
        let (store, _, mirror) = store()
        mirror.set(NotificationIcon.appIcon.rawValue, forKey: NotificationIcon.key)
        store.set(AlertChoice(tone: .chime, haptic: .double, icon: .profile), for: .room("team"))
        store.set(AlertChoice(haptic: .off), for: .person("alice"))
        let values = AlertChoices.load(from: mirror)
        #expect(values.icon(room: "team", defaults: mirror) == .profile)
        #expect(values.icon(room: "other", defaults: mirror) == .appIcon)
        #expect(values.resolved(room: "team", sender: "alice") == (.chime, .off))
        #expect(values.resolved(room: "team", sender: "bob") == (.chime, .double))
        store.set(AlertChoice(icon: .space), for: .room("team"))
        #expect(!store.choices[.room("team")].isEmpty)
        store.set(AlertChoice(), for: .room("team"))
        #expect(AlertChoices.load(from: mirror).icon(room: "team", defaults: mirror) == .appIcon)
        let legacy = try JSONDecoder().decode(AlertChoice.self, from: Data(#"{"tone":"bell","haptic":"light"}"#.utf8))
        #expect(legacy == AlertChoice(tone: .bell, haptic: .light))
    }

    @Test func soundAndHapticSwitchesAreIndependentDuringHandoff() {
        var choices = AlertChoices()
        choices[.room("group")] = AlertChoice(tone: .bell, haptic: .triple)
        for sound in [false, true] {
            for vibration in [false, true] {
                let feedback = choices.feedback(room: "group", sender: "sender",
                                                soundEnabled: sound, hapticsEnabled: vibration)
                #expect(feedback.tone == (sound ? .bell : .silent))
                #expect(feedback.haptic == (vibration ? .triple : .off))
            }
        }
        #expect(choices.sound(room: "group", sender: nil, soundEnabled: false, hapticsEnabled: false) == nil)
    }

    @Test func privateArtworkIsScopedAndRemoved() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("synthetic icon".utf8)
        NotificationArtwork.set(bytes, root: root, owner: "a", room: "one")
        NotificationArtwork.set(bytes, root: root, owner: "b", room: "two")
        #expect(NotificationArtwork.read(root, owner: "a", room: "one") == bytes)
        #expect(NotificationArtwork.read(root, owner: "a", room: "two") == nil)
        #expect(NotificationArtwork.read(root, owner: "b", room: "one") == nil)
        NotificationArtwork.forget(root, owner: "a")
        #expect(NotificationArtwork.read(root, owner: "a", room: "one") == nil)
        #expect(NotificationArtwork.read(root, owner: "b", room: "two") == bytes)
        NotificationArtwork.set(nil, root: root, owner: "b", room: "two")
        #expect(NotificationArtwork.read(root, owner: "b", room: "two") == nil)
    }

    @Test func customConversationEmojiRendersForTheRightAccountOnly() throws {
        let owner = UUID().uuidString
        let key = ConversationIcon.key(owner: owner, room: "room")
        defer { UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.set("🌻", forKey: key)
        let image = try #require(ConversationIcon.notificationImage(owner: owner, room: "room"))
        #expect(image.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
        #expect(ConversationIcon.notificationImage(owner: "other", room: "room") == nil)
        UserDefaults.standard.set("", forKey: key)
        #expect(ConversationIcon.notificationImage(owner: owner, room: "room") == nil)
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
