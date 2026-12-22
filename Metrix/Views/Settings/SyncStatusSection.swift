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

    @State private var refreshingAccount: String?
    @State private var refreshTask: Task<Void, Never>?
    @MainActor private static var refreshInFlight: [String: UUID] = [:]
    @MainActor private static var lastRefresh: [String: Date] = [:]
    private var refreshing: Bool { refreshingAccount != nil && refreshingAccount == matrixService.userId() }

    var body: some View {
        Section {
            LabeledContent("Connection") {
                // The color on the symbol: colored text would be hard to read.
                Label {
                    Text(connection.title)
                } icon: {
                    Image(systemName: connection.symbol).foregroundStyle(connection.tint)
                }
            }
            LabeledContent("Last Synced") {
                if let date = (matrixService as? MatrixService)?.lastSyncedAt {
                    Text(date, style: .relative) + Text(" ago")
                } else {
                    Text("Not yet")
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
            Button(refreshing ? "Syncing…" : "Sync Now") {
                guard let account = matrixService.userId(), Self.refreshInFlight[account] == nil,
                      Date.now.timeIntervalSince(Self.lastRefresh[account] ?? .distantPast) >= 5 else { return }
                let token = UUID()
                Self.refreshInFlight[account] = token
                Self.lastRefresh[account] = .now
                refreshingAccount = account
                refreshTask = Task { @MainActor in
                    let work = Task { await matrixService.refreshNow() }
                    let timeout = Task { @MainActor in
                        do { try await Task.sleep(for: .seconds(30)) } catch { return }
                        work.cancel()
                        if Self.refreshInFlight[account] == token {
                            Self.refreshInFlight[account] = nil
                            if refreshingAccount == account { refreshingAccount = nil }
                        }
                    }
                    await withTaskCancellationHandler {
                        await work.value
                    } onCancel: {
                        work.cancel()
                        timeout.cancel()
                        Task { @MainActor in
                            if Self.refreshInFlight[account] == token {
                                Self.refreshInFlight[account] = nil
                                if refreshingAccount == account { refreshingAccount = nil }
                            }
                        }
                    }
                    timeout.cancel()
                    if Self.refreshInFlight[account] == token {
                        Self.refreshInFlight[account] = nil
                        if refreshingAccount == account { refreshingAccount = nil }
                    }
                }
            }
            .disabled(refreshing)
            .onDisappear { refreshTask?.cancel() }
            .onChange(of: matrixService.userId()) { _, _ in refreshTask?.cancel() }
            if let server = matrixService.homeserverAddress() {
                LabeledContent("Server", value: server)
            }
            // Live from the room list: the fetcher counts only as it goes.
            LabeledContent("Rooms", value: matrixService.rooms.lazy.filter { $0.membership == .joined && !$0.isSpace }.count,
                           format: .number)
            LabeledContent("Spaces", value: matrixService.spaces.count, format: .number)
            if let fetcher {
                HistoryRows(fetcher: fetcher)
            }
        } header: {
            Text("Sync")
        } footer: {
            Text("Rooms' earlier messages are fetched in the background, newest activity first, so they open at once and search reaches further back. Up to \(HistoryFetcher.deepest.formatted()) messages are fetched per room.")
        }
    }

    private var fetcher: HistoryFetcher? { (matrixService as? MatrixService)?.historyFetcher }

    private var connection: (title: LocalizedStringKey, symbol: String, tint: Color) {
        switch matrixService.syncState {
        case .running: ("Live", "checkmark.circle.fill", .green)
        case .syncing, .idle: ("Connecting", "arrow.triangle.2.circlepath", .orange)
        case .offline: ("Offline", "wifi.slash", .secondary)
        case .error: ("Server Unreachable", "exclamationmark.triangle.fill", .red)
        }
    }
}

private struct HistoryRows: View {
    @Bindable var fetcher: HistoryFetcher

    var body: some View {
        let progress = fetcher.progress
        LabeledContent("History Fetched") {
            Text("\(progress.roomsComplete) of \(progress.rooms)")
                .monospacedDigit()
        }
        .accessibilityHidden(true)
        ProgressView(value: Double(progress.roomsComplete), total: Double(max(progress.rooms, 1)))
            .accessibilityLabel("History fetched")
            .accessibilityValue("\(progress.roomsComplete) of \(progress.rooms) rooms")
        LabeledContent("Rooms Remaining", value: progress.roomsRemaining, format: .number)
        // Asked of the server this session; a room that reached its start
        // may have had fewer.
        LabeledContent("Requested This Session", value: progress.eventsFetched, format: .number)
        LabeledContent("Now") {
            if let current = progress.current {
                Text(current).lineLimit(1)
            } else if progress.roomsRemaining == 0, progress.rooms > 0 {
                Text("Up to date")
            } else {
                Text(fetcher.isRunning ? "Fetching" : "Waiting")
            }
        }
        if let lastPass = progress.lastPass {
            LabeledContent("Last Pass") { Text(lastPass, style: .relative) }
        }
        Toggle("Fetch Faster While Open", isOn: $fetcher.fetchesFaster)
        Button("Fetch Now", systemImage: "arrow.down.circle") { fetcher.fetchNow() }
    }
}
