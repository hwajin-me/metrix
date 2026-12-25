// Copyright 2026 Denis Florent Media Group SRL
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import RelayInterface
import RelayKit
import SwiftUI

/// The connection to the server, and how much of the rooms' history this
/// device has: what is fetched, and what is left. Fetching can be hurried
/// while the app is open.
struct SyncStatusSection: View {
    @Environment(\.matrixService) private var matrixService

    @Environment(\.errorReporter) private var errorReporter
    private var syncNow = SyncNow.shared

    /// Signed in, with a session the server still takes.
    private var isSignedIn: Bool {
        if case .loggedIn = matrixService.authState { return !errorReporter.needsSignIn }
        return false
    }

    var body: some View {
        Section {
            LabeledContent("Connection") {
                // A plain row, not a Label: in a form that one stretches the
                // row. The color is on the symbol: colored text is hard to read.
                HStack(spacing: UIArea.pages.gap(6)) {
                    Image(systemName: connection.symbol).foregroundStyle(connection.tint)
                    Text(connection.title)
                }
                .accessibilityElement(children: .combine)
            }
            LabeledContent("Last Synced") {
                if let date = (matrixService as? MatrixService)?.lastSyncedAt {
                    Text("\(date, style: .relative) ago")
                } else {
                    Text("Not yet")
                }
            }
            if matrixService.isSyncStopOverdue {
                Text("The last connection has not ended, so no new one can start. If this stays, quit Metrix and open it again.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let last = (matrixService as? MatrixService)?.syncDiagnostics, let reason = last.reason {
                LabeledContent("Last Reconnect", value: Self.text(of: reason))
                LabeledContent("Tries", value: last.tries, format: .number)
                if let date = last.recoveredAt, let seconds = last.recoverySeconds {
                    LabeledContent("Reconnected") {
                        Text("\(date, format: .dateTime.hour().minute().second()), after \(Duration.seconds(seconds), format: .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))")
                    }
                }
            }
            if let note = ScheduledMessages.shared.problem {
                Text(note).font(.caption).foregroundStyle(.secondary)
                if ScheduledMessages.shared.canDismissProblem {
                    Button("Dismiss Scheduled Messages Notice") {
                        ScheduledMessages.shared.dismissProblem()
                    }
                }
            }
            if isSignedIn {
                syncRow
            } else {
                // Nothing can be synced or fetched before that.
                SignInAgainButton()
            }
            if let server = matrixService.homeserverAddress() {
                LabeledContent("Server", value: server)
            }
            // Live from the room list: the fetcher counts only as it goes.
            LabeledContent("Rooms", value: matrixService.rooms.lazy.filter { $0.membership == .joined && !$0.isSpace }.count,
                           format: .number)
            LabeledContent("Spaces", value: matrixService.spaces.count, format: .number)
            if let fetcher, let service = matrixService as? MatrixService {
                HistoryRows(fetcher: fetcher, service: service, isSignedIn: isSignedIn)
            }
        } header: {
            Text("Sync")
                .onChange(of: matrixService.userId(), initial: true) { _, user in syncNow.show(for: user) }
        } footer: {
            Text("After sign-in, Metrix automatically loads accessible history, member lists, space hierarchies and original files. Downloads can use cellular data and storage. Stop pauses the fetch until you resume.")
        }
    }

    private static func text(of reason: SyncDiagnostics.Reason) -> String {
        switch reason {
        case .networkLost: String(localized: "Network lost")
        case .networkChanged: String(localized: "Network changed")
        case .wake: String(localized: "Woke from sleep")
        case .connectionLost: String(localized: "Connection to the server lost")
        case .startFailed: String(localized: "Server not reached at start")
        }
    }

    private var syncRow: some View {
        VStack(alignment: .leading, spacing: UIArea.pages.gap(4)) {
            Button {
                syncNow.start(matrixService) { [errorReporter] in errorReporter.needsSignIn }
            } label: {
                ActionRow(title: syncNow.isRunning ? "Syncing\u{2026}" : "Sync Now",
                          symbol: "arrow.triangle.2.circlepath", isRunning: syncNow.isRunning)
            }
            .disabled(syncNow.isRunning)
            .accessibilityIdentifier("sync.now")
            switch syncNow.phase {
            case .idle: EmptyView()
            case .running(let step): StatusLine(text: step)
            case .done(let date):
                if matrixService.syncState == .running && matrixService.isNetworkConnected {
                    StatusLine(text: String(localized: "Synced at \(date.formatted(date: .omitted, time: .shortened))"),
                               symbol: "checkmark.circle.fill", tint: .green)
                }
            case .failed(let reason): StatusLine(text: reason, symbol: "exclamationmark.triangle.fill", tint: .orange)
            }
        }
        .task(id: matrixService.userId()) { syncNow.show(for: matrixService.userId()) }
    }

    private var fetcher: HistoryFetcher? { (matrixService as? MatrixService)?.historyFetcher }

    private var connection: (title: LocalizedStringKey, symbol: String, tint: Color) {
        if errorReporter.needsSignIn { return ("Session Expired", "person.crop.circle.badge.exclamationmark", .orange) }
        if !isSignedIn { return ("Signed Out", "person.crop.circle.badge.exclamationmark", .orange) }
        if !matrixService.isNetworkConnected { return ("Network Offline", "wifi.slash", .secondary) }
        if matrixService.isSyncStopOverdue { return ("Quit and Reopen Metrix", "exclamationmark.triangle.fill", .orange) }
        if matrixService.isReconnecting { return ("Reconnecting…", "arrow.triangle.2.circlepath", .orange) }
        if matrixService.syncState == .offline && matrixService.isSyncFailing {
            return ("Messages Not Updating", "exclamationmark.triangle.fill", .orange)
        }
        return switch matrixService.syncState {
        case .running: ("Live", "checkmark.circle.fill", .green)
        case .syncing, .idle: ("Connecting", "arrow.triangle.2.circlepath", .orange)
        case .offline: ("Server Unreachable", "server.rack", .orange)
        case .error: ("Sync Stopped", "exclamationmark.triangle.fill", .red)
        }
    }
}

/// A button's title with its symbol, and a spinner while it works.
private struct ActionRow: View {
    let title: LocalizedStringKey
    let symbol: String
    let isRunning: Bool

    var body: some View {
        HStack(spacing: UIArea.pages.gap(10)) {
            Image(systemName: symbol).frame(width: UIArea.pages.size(22))
            Text(title)
            Spacer(minLength: 0)
            if isRunning { ProgressView().controlSize(.small) }
        }
        .contentShape(.rect)
    }
}

/// What a sync or a fetch is doing, or how it ended.
private struct StatusLine: View {
    let text: String
    var symbol: String?
    var tint = Color.secondary

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: UIArea.pages.gap(4)) {
            if let symbol { Image(systemName: symbol).foregroundStyle(tint) }
            Text(text).foregroundStyle(.secondary).monospacedDigit()
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }
}

private struct HistoryRows: View {
    @Bindable var fetcher: HistoryFetcher
    let service: MatrixService
    let isSignedIn: Bool
    #if os(iOS)
    private var background: BackgroundFetch { .shared }
    #endif

    var body: some View {
        let progress = fetcher.progress
        LabeledContent("History Verified") {
            if progress.rooms > 0 || progress.isComplete {
                Text("\(progress.roomsComplete) of \(progress.rooms)").monospacedDigit()
            } else {
                Text("Not yet")
            }
        }
        if progress.rooms > 0 {
            ProgressView(value: Double(progress.roomsComplete), total: Double(progress.rooms))
                .accessibilityLabel("History verified")
                .accessibilityValue("\(progress.roomsComplete) of \(progress.rooms) rooms and spaces")
        }
        LabeledContent("Rooms and Spaces Remaining", value: progress.roomsRemaining, format: .number)
        if progress.roomsDeferred > 0 {
            LabeledContent("Waiting for Retry", value: progress.roomsDeferred, format: .number)
        }
        // Asked of the server this session; a room that reached its start
        // may have had fewer.
        LabeledContent("Requested This Session", value: progress.eventsFetched, format: .number)
        LabeledContent("Now") {
            if !isSignedIn {
                Text("Signed Out")
            } else if fetcher.isPaused {
                Text("Paused")
            } else if let current = progress.current {
                Text(current).lineLimit(1)
            } else if progress.serverInventoryUnavailable {
                Text("Could not verify the server room list")
            } else if progress.isComplete {
                Text(fetcher.needsFullFetch ? "Message history verified" : "Full fetch complete")
            } else if fetcher.isRunning, progress.roomsRemaining == 0 {
                Text("Checking rooms and spaces…")
            } else {
                Text(fetcher.isRunning ? "Fetching" : "Waiting")
            }
        }
        if let lastPass = progress.lastPass {
            LabeledContent("Last Pass") { Text(lastPass, style: .relative) }
        }
        Toggle("Fetch Faster While Open", isOn: $fetcher.fetchesFaster)
        if let status = service.managedStatus {
            HStack {
                ProgressView().controlSize(.small)
                Text(status).font(.caption).monospacedDigit()
                Spacer()
                Button("Stop") { service.stopManagedFetch() }.buttonStyle(.borderless)
            }
        } else {
            if let summary = service.fetchAllSummary { StatusLine(text: summary) }
            fetchRow
        }
    }

    #if os(iOS)
    /// Goes on after the person leaves the app, as a Live Activity.
    private var fetchRow: some View {
        VStack(alignment: .leading, spacing: UIArea.pages.gap(6)) {
            HStack {
                Button { background.startContinuedFetch() } label: {
                    ActionRow(title: background.isContinuing ? "Fetching\u{2026}" : (service.canResumeHistory ? "Resume Fetch All" : "Fetch All"),
                              symbol: "arrow.down.circle", isRunning: background.isContinuing)
                }
                .disabled(!isSignedIn || background.isContinuing)
                .accessibilityIdentifier("fetch.now")
                if background.isContinuing {
                    Button("Stop") { background.stopContinuedFetch() }.font(.callout)
                }
            }
            // Each button in the row takes its own taps.
            .buttonStyle(.borderless)
            if background.isContinuing {
                if let fraction = background.fraction { ProgressView(value: fraction) }
                StatusLine(text: background.progressText)
            } else if isSignedIn, let problem = background.problem {
                StatusLine(text: problem, symbol: "exclamationmark.triangle.fill", tint: .orange)
            }
            if !isSignedIn { StatusLine(text: String(localized: "Sign in again to fetch messages.")) }
        }
    }
    #else
    private var fetchRow: some View {
        VStack(alignment: .leading, spacing: UIArea.pages.gap(4)) {
            Button { service.startManagedFetch() } label: {
                ActionRow(title: service.canResumeHistory ? "Resume Fetch All" : "Fetch All", symbol: "arrow.down.circle", isRunning: false)
            }
            .disabled(!isSignedIn)
            .accessibilityIdentifier("fetch.now")
            if !isSignedIn { StatusLine(text: String(localized: "Sign in again to fetch messages.")) }
        }
    }
    #endif
}
