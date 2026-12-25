// SyncNow.swift
//
// The sync a person asks for in the settings: what it is doing, and how it
// ended, kept here so leaving the page does not lose it.

import RelayInterface
import RelayKit
import SwiftUI

@MainActor
@Observable
final class SyncNow {
    static let shared = SyncNow()

    enum Phase: Equatable {
        case idle
        /// Under way, with what it is doing.
        case running(String)
        case done(Date)
        case failed(String)
    }

    private(set) var phase = Phase.idle
    var isRunning: Bool { if case .running = phase { true } else { false } }

    /// How long the server is given to answer.
    private let limit: Duration
    @ObservationIgnored private var account: String?
    @ObservationIgnored private var work: Task<Void, Never>?

    init(limit: Duration = .seconds(30)) { self.limit = limit }

    /// Starts a sync, unless one is under way.
    func start(_ service: any MatrixServiceProtocol, needsSignIn: @escaping @MainActor () -> Bool) {
        guard !isRunning, let user = service.userId() else { return }
        account = user
        guard service.isNetworkConnected, !needsSignIn(), service.reconnectAllowedAt == nil else {
            phase = .failed(Self.reason(service, needsSignIn: needsSignIn()))
            return
        }
        phase = .running(String(localized: "Connecting to the server\u{2026}"))
        work = Task {
            _ = await sync(service, account: user, needsSignIn: needsSignIn)
        }
    }

    /// Another account's result is not this one's.
    func show(for user: String?) {
        guard account != user else { return }
        work?.cancel()
        work = nil
        account = nil
        phase = .idle
    }

    /// - Returns: Whether refresh was accepted and sync is running.
    private func sync(
        _ service: any MatrixServiceProtocol, account user: String, needsSignIn: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + limit
        var accepted: Bool?
        let refresh = Task { accepted = await service.requestRefresh() }
        // A running event loop alone cannot confirm that this request succeeded.
        while !Task.isCancelled, account == user, !needsSignIn(), ContinuousClock.now < deadline {
            if accepted == false { break }
            if service.syncState == .running {
                if accepted == true { break }
                phase = .running(String(localized: "Updating conversations\u{2026}"))
            }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { break }
        }
        refresh.cancel()
        guard !Task.isCancelled, account == user else { return false }
        let succeeded = accepted == true && service.isNetworkConnected && service.syncState == .running
            && !needsSignIn() && service.userId() == user && ContinuousClock.now < deadline
        if succeeded, let matrix = service as? MatrixService {
            phase = .running("Checking history, members and files…")
            #if os(iOS)
            let complete = await BackgroundFetch.shared.syncAllAvailable(matrix)
            #else
            let complete = await matrix.syncAllAvailable()
            #endif
            guard !Task.isCancelled, account == user, service.userId() == user else { return false }
            phase = complete ? .done(.now) : .failed(matrix.fetchAllSummary ?? "Full fetch is still pending.")
            return complete
        }
        phase = succeeded ? .done(.now) : .failed(Self.reason(service, needsSignIn: needsSignIn()))
        return succeeded
    }

    private static func reason(_ service: any MatrixServiceProtocol, needsSignIn: Bool) -> String {
        if needsSignIn { return String(localized: "Your session has expired. Sign in again to sync.") }
        if !service.isNetworkConnected { return String(localized: "This device is offline.") }
        if let until = service.reconnectAllowedAt {
            return String(localized: "The server asked Metrix to wait. Retry after \(until.formatted(date: .omitted, time: .standard)).")
        }
        if case .error = service.syncState { return String(localized: "Sync stopped. Select Sync Now to retry.") }
        if service.syncState == .offline { return String(localized: "Connection lost. Metrix will retry automatically.") }
        return String(localized: "Could not confirm the refresh. Try Sync Now again.")
    }
}
