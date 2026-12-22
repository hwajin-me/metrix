import Foundation
import Observation

/// Upload lifetime is independent of the visible timeline.
@Observable @MainActor
public final class UploadTracker {
    public static let shared = UploadTracker()
    public enum State: String, Sendable { case sending, waiting, done, failed, cancelled }
    public struct Snapshot: Equatable, Sendable {
        public var count: Int
        public var fraction: Double?
        public var state: State
        public var eligible: Bool
    }
    private struct Entry {
        var started: Date
        var bytes: Int
        var fraction: Double?
        var state: State = .sending
    }
    private var entries: [String: Entry] = [:]
    private var finished: Set<String> = []
    private var finishedBytes = 0.0
    private var finishedCompleted = 0.0
    private var unknownFailed: Set<String> = []
    private var doneCount = 0
    /// What each failed upload added to the totals: it may be sent again.
    private var failed: [String: (bytes: Double, completed: Double)] = [:]
    @ObservationIgnored public var onChange: (() -> Void)?
    private var batchFraction: Double = 0
    private var lastEmission: Date?
    private var lastSnapshot: Snapshot?
    public func media(room: String, transaction: String, current: UInt64, total: UInt64, now: Date = .now) {
        let id = room + "/" + transaction
        guard !finished.contains(id) else { return }
        if entries[id] == nil { begin(id, bytes: Int(clamping: total), now: now) }
        progress(id, current: current, total: total)
    }
    public init() {}
    public func begin(_ id: String, bytes: Int, now: Date = .now) {
        guard !finished.contains(id) else { return }
        if entries[id] != nil {
            entries[id]?.state = .sending
            return
        }
        if !entries.values.contains(where: { $0.state == .sending || $0.state == .waiting }) {
            clearBatch()
        }
        unknownFailed.remove(id)
        if let old = failed.removeValue(forKey: id) {
            finishedBytes -= old.bytes
            finishedCompleted -= old.completed
        }
        entries[id] = Entry(started: now, bytes: bytes)
        onChange?()
    }
    public struct Running: Identifiable, Sendable {
        public let id: String
        public let fraction: Double?
    }
    public var running: [Running] {
        entries.map { Running(id: $0.key, fraction: $0.value.fraction) }.sorted { $0.id < $1.id }
    }
    public private(set) var cancelling: Set<String> = []
    public private(set) var errors: [String: String] = [:]
    private var generation = UUID()
    public func cancel(_ id: String, abort: @MainActor () async throws -> Bool) async {
        guard entries[id] != nil, cancelling.insert(id).inserted else { return }
        let token = generation
        errors[id] = nil
        onChange?()
        do {
            let aborted = try await abort()
            guard generation == token else { return }
            if entries[id] != nil { setState(id, aborted ? .cancelled : .done) }
        } catch {
            guard generation == token else { return }
            if entries[id] != nil { errors[id] = "Could not cancel. Upload is still running." }
        }
        cancelling.remove(id)
        onChange?()
    }
    public func contains(_ id: String) -> Bool { entries[id] != nil }
    public func progress(_ id: String, current: UInt64, total: UInt64) {
        guard var entry = entries[id] else { return }
        guard entry.state == .sending || entry.state == .waiting else { return }
        entry.state = .sending
        if total > 0 {
            entry.bytes = Int(clamping: total)
            entry.fraction = max(entry.fraction ?? 0, min(1, Double(current) / Double(total)))
        }
        entries[id] = entry
        onChange?()
    }
    public func setState(_ id: String, _ state: State) {
        guard var entry = entries[id] else { return }
        if state == .done || state == .failed || state == .cancelled {
            // Keep only identities to reject delayed callbacks, and constant-size totals.
            if state != .failed { finished.insert(id) }
            entries[id] = nil
            if state == .done { doneCount += 1 }
            if state != .cancelled {
                if state == .failed && (entry.bytes == 0 || entry.fraction == nil) { unknownFailed.insert(id) }
                finishedBytes += Double(entry.bytes)
                let completed = Double(entry.bytes) * (state == .done ? 1 : (entry.fraction ?? 0))
                finishedCompleted += completed
                if state == .failed { failed[id] = (Double(entry.bytes), completed) }
            }
        } else {
            entry.state = state
            entries[id] = entry
        }
        onChange?()
    }
    private func clearBatch() {
        batchFraction = 0
        entries.removeAll()
        finishedBytes = 0
        finishedCompleted = 0
        unknownFailed.removeAll()
        doneCount = 0
        failed.removeAll()
    }
    public func reset() { generation = UUID(); cancelling.removeAll(); errors.removeAll(); clearBatch(); finished.removeAll(); lastEmission = nil; lastSnapshot = nil; onChange?() }
    public func snapshot(now: Date = .now) -> Snapshot {
        let active = entries.values.filter { $0.state == .sending || $0.state == .waiting }
        let state: State = active.isEmpty
            ? (!failed.isEmpty ? .failed : doneCount > 0 ? .done : .cancelled)
            : (active.allSatisfy { $0.state == .waiting } ? .waiting : .sending)
        let batch = entries.values.filter { $0.state != .cancelled }
        let known = unknownFailed.isEmpty && batch.allSatisfy { $0.bytes > 0 && ($0.state == .done || $0.fraction != nil) }
        let bytes = batch.reduce(finishedBytes) { $0 + Double($1.bytes) }
        var fraction: Double?
        if known, bytes > 0 {
            let completed = batch.reduce(finishedCompleted) {
                $0 + Double($1.bytes) * ($1.state == .done ? 1 : ($1.fraction ?? 0))
            }
            batchFraction = max(batchFraction, completed / bytes)
            fraction = batchFraction
        }
        return Snapshot(count: active.count,
                        fraction: active.isEmpty ? nil : fraction,
                        state: state,
                        eligible: active.contains { $0.bytes >= 5_000_000 || now.timeIntervalSince($0.started) >= 3 })
    }
    public func emission(now: Date = .now) -> Snapshot? {
        guard lastEmission.map({ now.timeIntervalSince($0) >= 1 }) ?? true else { return nil }
        let value = snapshot(now: now)
        guard value != lastSnapshot || lastEmission.map({ now.timeIntervalSince($0) >= 10 }) ?? true else { return nil }
        lastEmission = now
        lastSnapshot = value
        return value
    }
}
