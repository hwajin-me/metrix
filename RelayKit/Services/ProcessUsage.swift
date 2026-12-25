import Darwin
import Foundation
import MetricKit

/// What this process uses at the moment it is asked.
public nonisolated struct ProcessUsage: Equatable, Sendable {
    /// As the system counts it against the app's limit, in bytes.
    public let memory: Int64
    /// Processor time since the app was started.
    public let processor: Duration

    public static func now() -> ProcessUsage? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        var times = rusage()
        guard result == KERN_SUCCESS, getrusage(RUSAGE_SELF, &times) == 0 else { return nil }
        func duration(_ time: timeval) -> Duration { .seconds(time.tv_sec) + .microseconds(Int(time.tv_usec)) }
        return ProcessUsage(memory: Int64(info.phys_footprint), processor: duration(times.ru_utime) + duration(times.ru_stime))
    }
}

/// How many crashes and hangs the system's last report told of. Only these
/// numbers are kept, on this device; the report is not, and nothing is sent.
public nonisolated struct SystemReport: Codable, Equatable, Sendable {
    static let key = "diagnostics.lastSystemReport"

    public let crashes: Int
    public let hangs: Int
    public let until: Date

    public static func last(in defaults: UserDefaults = .standard) -> SystemReport? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    func keep(in defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    /// Call once, at launch. The system delivers about once a day.
    public static func watch() { MXMetricManager.shared.add(Receiver.shared) }

    private final class Receiver: NSObject, MXMetricManagerSubscriber, Sendable {
        static let shared = Receiver()

        func didReceive(_ payloads: [MXDiagnosticPayload]) {
            guard let last = payloads.max(by: { $0.timeStampEnd < $1.timeStampEnd }) else { return }
            SystemReport(crashes: last.crashDiagnostics?.count ?? 0, hangs: last.hangDiagnostics?.count ?? 0,
                         until: last.timeStampEnd).keep()
        }
    }
}
