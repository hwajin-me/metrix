import Foundation
import RelayInterface

/// The activity log, with a short ID beside each line that is new for each
/// attempt to connect: the lines of one attempt can be found by it. It is
/// random, and says nothing of the account, the room or the server.
@MainActor
final class AttemptLog {
    static let key = "attempt"

    private let activityLog: ActivityLog?
    private(set) var attempt = AttemptLog.newID()

    init(_ activityLog: ActivityLog?) { self.activityLog = activityLog }

    static func newID() -> String { String(format: "%06x", UInt32.random(in: 0..<1 << 24)) }

    func begin() { attempt = Self.newID() }

    func log(category: ActivityEvent.Category, severity: ActivityEvent.Severity, source: String, summary: String,
             detail: String? = nil, roomId: String? = nil) {
        activityLog?.log(category: category, severity: severity, source: source, summary: summary, detail: detail,
                         roomId: roomId, metadata: [Self.key: attempt])
    }
}
