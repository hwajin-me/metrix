import Foundation
import MatrixRustSDK
import RelayInterface
import Testing
@testable import Metrix
@testable import RelayKit

/// The numbers behind the Sync Status.
@MainActor
struct SessionFiguresTests {
    private let start = Date(timeIntervalSince1970: 0)

    @Test func outagesOfASessionAddUp() {
        var log = SyncDiagnostics()
        #expect(log.outages(now: start) == (0, 0))
        log.lost(.networkLost, now: start)
        log.lost(.connectionLost, now: start + 5)
        #expect(log.outages(now: start + 10) == (1, 10))
        log.recovered(now: start + 12)
        #expect(log.outages(now: start + 100) == (1, 12))
        // Asleep before it was over: only the time awake was an outage.
        log.lost(.connectionLost, now: start + 200)
        log.slept(now: start + 203)
        #expect(log.outages(now: start + 900) == (2, 15))
        #expect(log.reason == .connectionLost)
    }

    @Test func wakingIsAnOutageOnlyWhenTheFirstTryFails() {
        var log = SyncDiagnostics()
        log.lost(.wake, now: start)
        log.tried()
        log.recovered(now: start + 2)
        #expect(log.outages() == (0, 0) && log.recoverySeconds == 2)
        log.lost(.wake, now: start + 100)
        log.tried()
        log.tried()
        log.recovered(now: start + 130)
        #expect(log.outages() == (1, 30))
    }

    @Test func anOutageThatBeginsWithWakingShowsWhileItLasts() {
        var log = SyncDiagnostics()
        log.lost(.wake, now: start)
        log.tried()
        // The first try takes its moment, or is not over yet.
        #expect(log.outages(now: start + 5) == (0, 0))
        #expect(log.outages(now: start + 40) == (1, 40))
        log.recovered(now: start + 60)
        #expect(log.outages() == (1, 60))
    }

    @Test func messagesFromAnEarlierLaunchAreNotTimed() {
        let figures = SessionFigures(), now = SuspendingClock.now
        figures.willFollowQueue()
        figures.note(.newLocalEvent(transactionId: "early"), now: now)
        figures.followsQueue(now: now)
        figures.note(.newLocalEvent(transactionId: "old"), now: now + .seconds(1))
        figures.note(.newLocalEvent(transactionId: "new"), now: now + .seconds(5))
        for id in ["early", "old", "new"] { figures.note(.sentEvent(transactionId: id, eventId: "$" + id), now: now + .seconds(6)) }
        #expect(figures.deliveries.count == 1 && figures.deliveries.slowest == .seconds(1))
    }

    @Test func deliveryIsMeasuredFromTheQueueToTheAnswer() {
        var times = DeliveryTimes()
        let now = SuspendingClock.now
        #expect(times.median == nil && times.slowest == nil)
        // One left over from before this session has no beginning.
        times.arrived("old", now: now)
        #expect(times.count == 0)
        for (id, seconds) in [("a", 1), ("b", 9), ("c", 2)] {
            times.began(id, now: now)
            times.arrived(id, now: now + .seconds(seconds))
        }
        #expect(times.median == .seconds(2) && times.slowest == .seconds(9))
        // The old ones make room: the slowest is one of the last.
        for index in 0..<DeliveryTimes.kept {
            times.began("\(index)", now: now)
            times.arrived("\(index)", now: now + .milliseconds(100))
        }
        #expect(times.count == DeliveryTimes.kept && times.slowest == .milliseconds(100))
    }

    @Test func onlyMessagesThatWereSentCount() {
        let figures = SessionFigures()
        for id in ["sent", "cancelled", "refused", "picture", "waiting"] { figures.note(.newLocalEvent(transactionId: id)) }
        figures.note(.sentEvent(transactionId: "sent", eventId: "$1"))
        figures.note(.cancelledLocalEvent(transactionId: "cancelled"))
        figures.note(.sendError(transactionId: "refused", error: .genericApiError(msg: ""), isRecoverable: false))
        figures.note(.mediaUpload(relatedTo: "picture", file: nil, index: 0, progress: .init(current: 1, total: 2)))
        for id in ["cancelled", "refused", "picture"] { figures.note(.sentEvent(transactionId: id, eventId: "$2")) }
        #expect(figures.deliveries.count == 1)
        // Tried again by the SDK, it took that long all the same.
        figures.note(.sendError(transactionId: "waiting", error: .genericApiError(msg: ""), isRecoverable: true))
        figures.note(.sentEvent(transactionId: "waiting", eventId: "$3"))
        #expect(figures.deliveries.count == 2)
        figures.reset()
        #expect(figures.deliveries == DeliveryTimes())
    }

    @Test func aRepeatedEventCountsOnce() {
        let figures = SessionFigures()
        for event in ["$a", "$b", "$a", "$a"] { figures.noteRepeat(event) }
        #expect(figures.repeatsLeftOut == 2)
        figures.reset()
        #expect(figures.repeatsLeftOut == 0)
    }

    @Test func theRouteSaysWhyItLastChanged() {
        var route = ApiRoute()
        #expect(route.way == .https && route.reason == .turnedOff)
        route.remains(for: .notOffered)
        #expect(route.reason == .notOffered && route.changedAt == nil)
        route.change(to: .tunnel, for: .connected, now: start)
        route.change(to: .tunnel, for: .connected, now: start + 60)
        #expect(route.way == .tunnel && route.changedAt == start)
        route.change(to: .https, for: .lost, now: start + 100)
        // The next try fails too: that is not why requests go by HTTPS.
        route.remains(for: .unreachable)
        #expect(route.way == .https && route.reason == .lost && route.changedAt == start + 100)
    }

    @Test func eachAttemptHasItsOwnID() {
        let events = ActivityLog(), log = AttemptLog(events)
        func note() { log.log(category: .sync, severity: .info, source: "Test", summary: "Line", roomId: "!a:x") }
        log.begin()
        note(); note()
        log.begin()
        note()
        let ids = events.events.map { $0.metadata[AttemptLog.key] }
        #expect(ids[0] == ids[1] && ids[1] != ids[2])
        #expect(ids.allSatisfy { $0?.wholeMatch(of: /[0-9a-f]{6}/) != nil })
        // Made of nothing that an exported log hides.
        let exported = ActivityLogRedactor.redact(events.events, rooms: ["!a:x": "Family"])
        #expect(exported.map { $0.metadata[AttemptLog.key] } == ids)
    }

    @Test func theProcessKnowsWhatItUses() throws {
        let before = try #require(ProcessUsage.now())
        #expect(before.memory > 1 << 20)
        var sum = 0.0
        for number in 0..<2_000_000 { sum += Double(number).squareRoot() }
        #expect(sum > 0)
        #expect(try #require(ProcessUsage.now()).processor > before.processor)
    }

    @Test func onlyCountsOfTheSystemsReportAreKept() throws {
        let name = "SessionFiguresTests." + UUID().uuidString, defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(SystemReport.last(in: defaults) == nil)
        SystemReport(crashes: 1, hangs: 3, until: start).keep(in: defaults)
        #expect(SystemReport.last(in: defaults) == SystemReport(crashes: 1, hangs: 3, until: start))
    }
}
