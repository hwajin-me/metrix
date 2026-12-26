import AppIntents
import Foundation
import RelayInterface
import Testing
import UserNotifications
@testable import Metrix

@MainActor
struct FocusAudienceTests {
    private let owner = "@me:server.test"
    private let alice = "@Alice:server.test"
    private let room = "!work:server.test"

    @Test func editingAndConcurrentChanges() throws {
        let initial = FocusAudience(owner: owner, name: "Work", senders: [alice], rooms: [room])
        var whole = initial
        whole.mode = .account
        let updated = try #require(FocusLists.updating(whole, expected: initial, in: [initial]))
        #expect(updated.first?.senders == initial.senders)
        #expect(updated.first?.rooms == initial.rooms)
        #expect(FocusLists.updating(initial, expected: initial, in: updated) == nil)
        #expect(FocusLists.updating(initial, expected: initial, in: []) == nil)
        var duplicate = FocusAudience(owner: owner, name: "  wORK  ", mode: .account)
        #expect(FocusLists.updating(duplicate, expected: nil, in: updated) == nil)
        duplicate.name = "  Personal  "
        let appended = try #require(FocusLists.updating(duplicate, expected: nil, in: updated))
        #expect(appended.last?.name == "Personal")
        let restored = try #require(FocusLists.updating(initial, expected: whole, in: appended))
        #expect(restored.first == initial)
        #expect(restored.last == appended.last)
    }

    @Test func recheckBeforeDelayedDelivery() throws {
        let suite = "FocusDelivery-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var list = FocusAudience(owner: owner, name: "Work", senders: [alice])
        func allowed(_ kind: MessageAlert) -> Bool {
            kind.allowsDelivery(in: defaults, owner: owner, sender: alice, room: room)
        }
        FocusAudience.activate(id: list.id, list: list, in: defaults)
        #expect(allowed(.group))
        defaults.set(MessageAlert.Filter.mentions.rawValue, forKey: MessageAlert.Filter.key)
        #expect(!allowed(.group))
        #expect(allowed(.mention))
        list.mode = .silence
        FocusAudience.activate(id: list.id, list: list, in: defaults)
        #expect(!allowed(.mention))
        FocusAudience.activate(id: nil, list: nil, in: defaults)
        #expect(allowed(.mention))
        #expect(!allowed(.direct))
    }

    @Test func accountSenderAndRoomAreScoped() {
        var list = FocusAudience(owner: owner, name: "Work", senders: [alice], rooms: [room])
        let allow = FocusAudience.Selection(list)
        #expect(allow.allows(owner: owner, sender: "@Alice:SERVER.TEST", room: "!other"))
        #expect(!allow.allows(owner: owner, sender: "@alice:server.test", room: "!other"))
        #expect(allow.allows(owner: owner, sender: nil, room: room))
        #expect(!allow.allows(owner: "@other:server.test", sender: alice, room: room))
        #expect(!allow.allows(owner: nil, sender: alice, room: room))
        list.mode = .silence
        let silence = FocusAudience.Selection(list)
        #expect(!silence.allows(owner: owner, sender: alice, room: "!else"))
        #expect(!silence.allows(owner: owner, sender: "@bob:test", room: room))
        #expect(silence.allows(owner: owner, sender: "@bob:test", room: "!else"))
        #expect(!silence.allows(owner: owner, sender: nil, room: "!else"))
        list.mode = .account
        let account = FocusAudience.Selection(list)
        #expect(account.allows(owner: owner, sender: nil, room: "!else"))
        #expect(!account.allows(owner: "@other:test", sender: alice, room: room))
    }

    @Test func editDeletionAndDeactivation() throws {
        let suite = "FocusAudience-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var list = FocusAudience(owner: owner, name: "Private list", senders: [alice])
        func allowed() -> Bool {
            FocusAudience.allows(in: defaults, owner: owner, sender: alice, room: room)
        }
        #expect(allowed())
        FocusAudience.activate(id: list.id, list: list, in: defaults)
        #expect(allowed())
        let payload = try #require(defaults.data(forKey: FocusAudience.dataKey))
        for text in [owner, alice, list.name] { #expect(payload.range(of: Data(text.utf8)) == nil) }
        let version = defaults.string(forKey: FocusAudience.revisionKey)
        FocusAudience.activate(id: list.id, list: list, in: defaults)
        #expect(version == defaults.string(forKey: FocusAudience.revisionKey))
        list.mode = .silence
        FocusAudience.activate(id: list.id, list: list, in: defaults)
        #expect(!allowed())
        FocusAudience.activate(id: list.id, list: nil, in: defaults)
        #expect(!allowed())
        FocusAudience.activate(id: nil, list: nil, in: defaults)
        #expect(allowed())
        #expect(defaults.data(forKey: FocusAudience.dataKey) == nil)
    }

    @Test func focusDelegatesExceptionsToTheSystemAndPreservesOff() {
        for style in InAppNotificationStyle.allCases {
            #expect(style.presentation(focusSilencesApp: false) == style)
            let expected: InAppNotificationStyle = style == .off ? .off : .system
            #expect(style.presentation(focusSilencesApp: true) == expected)
        }
        let muted = UNMutableNotificationContent()
        muted.sound = .default
        muted.interruptionLevel = .timeSensitive
        MessageAlert.mention.apply(to: muted, filter: .quiet)
        #expect(muted.sound == nil && muted.interruptionLevel == .passive)
    }

    @Test func systemPredicateAndLocalRestrictions() throws {
        let intent = MessageFocusIntent()
        intent.alerts = .standard
        intent.audience = FocusListEntity(id: "test", name: "Example")
        let predicate = try #require(intent.appContext.notificationFilterPredicate)
        #expect(predicate.evaluate(with: "call"))
        for kind in MessageAlert.allCases {
            #expect(predicate.evaluate(with: kind.criteria))
            let content = UNMutableNotificationContent()
            content.badge = 7
            content.interruptionLevel = .timeSensitive
            content.sound = .default
            kind.apply(to: content, filter: .standard, included: false)
            #expect(!predicate.evaluate(with: content.filterCriteria))
            #expect(content.sound == nil)
            #expect(content.interruptionLevel == .passive)
            #expect(content.badge == 7)
        }
    }

    @Test func multipleIDsOnOneCardAndManualInput() {
        let aliases = ["matrix:u/Alice:SERVER.TEST", "https://matrix.to/#/@second:server.test", "Alice"]
        let parsed = Set(aliases.compactMap(ContactMatcher.matrixID))
        #expect(parsed == [alice, "@second:server.test"])
        let list = FocusAudience(owner: owner, name: "Team", senders: parsed)
        let selection = FocusAudience.Selection(list)
        for id in parsed { #expect(selection.allows(owner: owner, sender: id, room: room)) }
        #expect(!selection.allows(owner: owner, sender: "Alice", room: room))
    }

    @Test func switchListsEditDeleteAndTurnOff() throws {
        let suite = "FocusTransitions-" + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let a = FocusAudience(owner: owner, name: "Work", senders: [alice])
        var b = FocusAudience(owner: owner, name: "Home", senders: ["@bob:server.test"])
        func switchTo(_ filter: MessageAlert.Filter, _ list: FocusAudience?) -> Bool {
            MessageFocusIntent.apply(filter, id: list?.id, list: list, in: store)
        }
        func allowed(_ kind: MessageAlert) -> Bool {
            kind.allowsDelivery(in: store, owner: owner, sender: alice, room: room)
        }
        func followUp(_ time: Double) -> Bool {
            RemoteMessageBurst.followUp(owner: owner, thread: room, store: store, now: time)
        }
        store.set(10, forKey: RemoteMessageBurst.key)
        #expect(!followUp(100))
        #expect(switchTo(.personal, a))
        #expect(allowed(.direct) && !allowed(.group))
        #expect(!followUp(101))
        #expect(!switchTo(.personal, a))
        #expect(followUp(102))
        #expect(switchTo(.personal, b))
        #expect(!allowed(.direct))
        b.senders.insert(alice)
        #expect(switchTo(.personal, b))
        #expect(allowed(.direct))
        #expect(MessageFocusIntent.apply(.personal, id: b.id, list: nil, in: store))
        #expect(!allowed(.mention))
        #expect(switchTo(.quiet, nil))
        #expect(!allowed(.direct))
        #expect(switchTo(.standard, nil))
        #expect(allowed(.group) && allowed(.direct) && allowed(.mention))
        #expect(!followUp(103))
    }

    @Test func mergedContactAcrossSpacesRetainsOriginalSenders() throws {
        let alias = "@alice:bridge.test"
        let stranger = "@Alice:another.test"
        let spaces: Set<String> = ["!a:test", "!b:test"]
        func dm(_ id: String, _ sender: String, _ parents: Set<String>) -> RoomSummary {
            var value = RoomSummary(id: id, name: "Alice", isDirect: true, parentSpaceIds: parents)
            value.directUserId = sender
            return value
        }
        let rooms = [dm("!1:test", alice, ["!a:test"]), dm("!2:test", alice, ["!b:test"]),
                     dm("!3:test", alias, spaces), dm("!4:test", stranger, spaces)]
        for ordered in [rooms, Array(rooms.reversed())] {
            let result = ContactGrouping.group(ordered) { $0.directUserId == stranger ? "other" : "linked" }
            #expect(result.shown.count == 2)
            let lead = try #require(result.shown.first { $0.directUserId != stranger })
            let linked = [lead] + (result.others[lead.id] ?? [])
            #expect(Set(linked.map(\.id)) == ["!1:test", "!2:test", "!3:test"])
            for ids: Set<String> in [[alice], [alice, alias]] {
                let selected = FocusAudience.Selection(FocusAudience(owner: owner, name: "Test", senders: ids))
                for dm in linked + [rooms[3]] {
                    let sender = try #require(dm.directUserId)
                    #expect(selected.allows(owner: owner, sender: sender, room: dm.id) == ids.contains(sender))
                }
            }
        }
    }

    @Test func systemCriteriaAgreeWithDeliveryAcrossFilters() throws {
        for filter in MessageAlert.Filter.allCases {
            let intent = MessageFocusIntent()
            intent.alerts = filter
            for hasList in [true, false] {
                intent.audience = hasList ? FocusListEntity(id: "list", name: "List") : nil
                let predicate = intent.appContext.notificationFilterPredicate
                for kind in MessageAlert.allCases {
                    for included in hasList ? [true, false] : [true] {
                        let content = UNMutableNotificationContent()
                        kind.apply(to: content, filter: filter, included: included)
                        let passes = predicate?.evaluate(with: content.filterCriteria) ?? true
                        #expect(passes == (included && filter.allows(kind)))
                    }
                }
            }
        }
    }

    @Test func messageDefaultsSurviveSystemOverridesAndEdits() throws {
        let suite = "ManualFocus-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let home = FocusAudience(owner: owner, name: "Home", senders: [alice])
        var work = FocusAudience(owner: owner, name: "Work", rooms: [room], alerts: .mentions)
        func resolve() -> (type: MessageAlert.Filter, id: String?, list: FocusAudience?, conditions: FocusAudience.Conditions?) {
            MessageFilterSettings.resolve(in: defaults, lists: [home, work])
        }
        #expect(resolve().type == .standard && resolve().id == nil)
        defaults.set(home.id, forKey: MessageFilterSettings.defaultID)
        defaults.set("personal", forKey: MessageFilterSettings.defaultType)
        #expect(resolve().type == .personal && resolve().list == home)
        MessageFilterSettings.record(.personal, id: work.id, in: defaults)
        #expect(resolve().type == .mentions && resolve().list == work)
        defaults.set("quiet", forKey: MessageFilterSettings.defaultType)
        work.alerts = .standard
        #expect(resolve().type == .personal && resolve().list == work)
        MessageFilterSettings.record(.standard, id: nil, in: defaults)
        #expect(resolve().type == .quiet && resolve().list == home)
        let missing = MessageFilterSettings.resolve(in: defaults, lists: [])
        #expect(missing.id == home.id && missing.list == nil)
        defaults.removeObject(forKey: MessageFilterSettings.defaultType)
        defaults.removeObject(forKey: MessageFilterSettings.defaultID)
        #expect(resolve().type == .standard && resolve().id == nil)
    }

    @Test func appleSenderAndBodyFilters() throws {
        let suite = "AppleCriteria-" + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let intent = MessageFocusIntent()
        intent.alerts = .standard
        intent.senderIDs = " @Alice:SERVER.TEST, @bob:test "
        intent.messageContains = " 긴급 Release "
        intent.silenceMatches = false
        let predicate = try #require(intent.appContext.notificationFilterPredicate)
        #expect(!predicate.evaluate(with: FocusAudience.suppressed))
        #expect(predicate.evaluate(with: "call"))
        func install(_ id: String? = nil, lists: [FocusAudience] = []) {
            MessageFilterSettings.record(.standard, id: id, in: store, conditions: intent.conditions)
            let rule = MessageFilterSettings.resolve(in: store, lists: lists)
            _ = MessageFocusIntent.apply(rule.type, id: rule.id, list: rule.list, in: store, conditions: rule.conditions)
        }
        func allowed(_ sender: String?, _ body: String?, _ revision: String? = nil) -> Bool {
            MessageAlert.direct.allowsDelivery(in: store, owner: owner, sender: sender, room: room,
                                               body: body, checkedRevision: revision)
        }
        install()
        let revision = try #require(store.string(forKey: FocusAudience.revisionKey))
        #expect(MessageAlert.Filter.restrictsPriority(in: store))
        #expect(allowed(alice, "오늘 긴급 RELEASE 입니다"))
        #expect(allowed("@bob:test", "긴급 release"))
        #expect(!allowed("@alice:server.test", "긴급 release"))
        #expect(!allowed(alice, "release"))
        #expect(!allowed(alice, nil))
        #expect(allowed(alice, nil, revision))
        #expect(!allowed("@unlisted:test", nil, revision))
        intent.messageContains = "review"
        install()
        #expect(!allowed(alice, nil, revision))
        intent.silenceMatches = true
        install()
        #expect(!allowed(alice, "REVIEW"))
        #expect(allowed(alice, "other"))
        #expect(allowed(alice, "")) // Media with no searchable text
        #expect(!allowed(alice, nil)) // Still encrypted
        #expect(!allowed(nil, "review"))
        intent.senderIDs = "Alice"
        install()
        #expect(!allowed(alice, "other"))
        intent.senderIDs = nil
        intent.silenceMatches = false
        let list = FocusAudience(owner: owner, name: "Team", senders: [alice])
        install(list.id, lists: [list])
        #expect(allowed(alice, "review"))
        #expect(!allowed("@bob:test", "review"))
        #expect(!allowed(alice, "different"))
        intent.messageContains = nil
        intent.senderIDs = alice
        install()
        #expect(allowed(alice, nil))
        #expect(!allowed("@bob:test", nil))
        intent.senderIDs = nil
        install()
        #expect(allowed("@bob:test", nil))
        #expect(store.data(forKey: MessageFilterSettings.conditionsKey) == nil)
        #expect(!MessageAlert.Filter.restrictsPriority(in: store))
    }

    @Test func longTextAndUnicodeMatchFoundation() throws {
        for phrase in ["API", "긴급", "Café", "straße", "i", "abc\r\n"] {
            let rule = try #require(FocusAudience.Conditions(senders: nil, phrase: phrase, silence: false))
            for suffix in ["aPI", "긴급", "CAFE\u{301}", "STRASSE", "abc", ""] {
                let body = String(repeating: "x", count: 2048) + suffix
                let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
                #expect(rule.allows(sender: nil, body: body) == (body.range(of: trimmed, options: .caseInsensitive) != nil))
            }
        }
    }

    @Test func incomingPushResetsLocalFocusDecision() {
        let content = UNMutableNotificationContent()
        content.userInfo = [FocusAudience.matchedKey: "previous", "room_id": room]
        PushPresentation(content.userInfo).prepare(content)
        #expect(content.userInfo[FocusAudience.matchedKey] == nil)
    }

    @Test func bannerKeepsDisplayedEventWhenMerging() {
        var first = InAppMessage(roomId: "!room:example.org", title: "", body: "", pictureName: "",
                                 isMention: true, eventId: "$first")
        var next = first
        next.eventId = "$next"
        next.isMention = false
        #expect(first.merging(next).eventId == "$first")
        first.isMention = false
        #expect(first.merging(next).eventId == "$next")
        #expect(InAppMessage.destination(room: first.roomId, event: nil) == nil)
        #expect(InAppMessage.destination(room: first.roomId, event: next.eventId) ==
                .event(roomId: first.roomId, eventId: "$next", via: []))
    }

    @Test func bannerUsesActiveWindow() {
        let banners = InAppBanners()
        let a = UUID(), b = UUID()
        let item = InAppMessage(roomId: room, title: "", body: "", pictureName: "",
                                pictureURL: nil, pictureID: nil, isMention: false)
        banners.register(a, open: { _ in }, eligible: { _ in false })
        banners.setActive(a, true)
        banners.register(b, open: { _ in }, eligible: { _ in true })
        #expect(!banners.eligible(item))
        banners.setActive(b, true)
        #expect(banners.eligible(item))
        banners.unregister(b)
        #expect(!banners.eligible(item))
        banners.unregister(a)
    }
}
