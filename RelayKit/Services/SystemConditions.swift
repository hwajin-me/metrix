import Foundation
import Observation
import RelayInterface

/// What the network and the device ask of the app, and what is left undone for
/// it. Messages, calls and notifications never wait for either, and what a
/// person opens is loaded all the same. See docs/contracts/SYNC-CONNECTION-001.md.
public nonisolated struct Conditions: Equatable, Sendable {
    /// Low Data Mode, on the network in use.
    public var isDataLow = false
    /// The system says serious or critical.
    public var isHot = false

    public init(isDataLow: Bool = false, isHot: Bool = false) {
        self.isDataLow = isDataLow
        self.isHot = isHot
    }

    /// History nobody asked for, which the SDK also indexes for the search,
    /// and files fetched as they come in.
    public var mayPrefetch: Bool { !isDataLow && !isHot }
    /// Pictures and link previews of a conversation, without a tap.
    public var mayDownloadMedia: Bool { !isDataLow }
    public var mayMakeThumbnails: Bool { !isHot }
    /// Sorting out the archive.
    public var mayTidy: Bool { !isHot }
    /// A tunnel up already stays.
    public var mayStartTunnel: Bool { !isDataLow }

    static func isHot(_ state: ProcessInfo.ThermalState) -> Bool { state == .serious || state == .critical }
}

@Observable
@MainActor
public final class SystemConditions {
    public static let shared = SystemConditions()
    /// Posted to the default center when ``now`` changes.
    public nonisolated static let didChange = Notification.Name("MetrixSystemConditionsDidChange")

    public private(set) var now = Conditions()
    @ObservationIgnored private var observer: (any NSObjectProtocol)?

    /// The center and the state are others in tests.
    init(center: NotificationCenter = .default,
         thermalState: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }) {
        now.isHot = Conditions.isHot(thermalState())
        observer = center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { () -> Void in self?.change { $0.isHot = Conditions.isHot(thermalState()) } }
        }
    }

    /// From ``NetworkMonitor``, which watches the network anyway. Without a
    /// network the last word stays: the next one brings its own.
    func network(isSatisfied: Bool, isConstrained: Bool) {
        if isSatisfied { change { $0.isDataLow = isConstrained } }
    }

    private func change(_ body: (inout Conditions) -> Void) {
        var next = now
        body(&next)
        guard next != now else { return }
        now = next
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}

extension SystemConditions {
    /// Loads a picture or video. One nobody `asked` for, with a tap, comes in
    /// Low Data Mode only from this device: what is there already stays to be
    /// seen, and nothing is downloaded.
    public func load<T>(asked: Bool = false, _ work: () async -> T) async -> T {
        await MediaTransfer.$localOnly.withValue(!asked && !now.mayDownloadMedia) { await work() }
    }
}
