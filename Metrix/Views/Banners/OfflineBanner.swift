// Copyright 2026 Link Dupont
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
import SwiftUI

/// A compact banner shown at the bottom of the sidebar when the device
/// is offline, matching the style of ``SessionVerificationBanner``.
///
/// Automatically appears when ``SyncState`` is offline or stopped and disappears
/// when connectivity is restored. Supports both regular and compact
/// sidebar widths.
struct OfflineBanner: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var retrying = false
    #if os(iOS)
    private enum ConnectionNotice {
        case hidden, reconnecting, failed
    }
    @State private var connectionNotice = ConnectionNotice.hidden
    #else
    @State private var sustainedFailure = false
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @State private var remaining = 0
    private var stopped: Bool {
        if case .error = matrixService.syncState { return true }
        return false
    }

    /// When the radio is off (`NWPathMonitor` reports no path) we say
    /// "Network Offline" and use the wifi-slash glyph. When the radio
    /// is up but the homeserver isn't responding we say "Server
    /// Offline" with a server-shaped glyph. Both share the same banner
    /// chrome and the same orange tint — only the copy/icon differs.
    private var isNetworkOffline: Bool {
        !matrixService.isNetworkConnected
    }

    /// A reconnect under way is not a server found down.
    private var isReconnecting: Bool {
        #if os(iOS)
        connectionNotice == .reconnecting
        #else
        !isNetworkOffline && matrixService.isReconnecting
        #endif
    }

    /// The last sync has not ended, and trying again cannot help. Without a
    /// network it ends by itself.
    private var isStuck: Bool { matrixService.isSyncStopOverdue && !isNetworkOffline }

    private var titleText: String {
        if isStuck { return String(localized: "The last connection has not ended. Quit Metrix and open it again.") }
        if isReconnecting { return "Reconnecting\u{2026}" }
        if isNetworkOffline { return "Network Offline" }
        if stopped { return String(localized: "Sync Stopped") }
        if remaining > 0 { return String(localized: "Retry in \(remaining)s") }
        return String(localized: "Messages Not Updating")
    }

    /// Status icon. For "Network Offline" we use the standard
    /// `wifi.slash` SF Symbol. For "Server Offline" SF Symbols doesn't
    /// ship a slashed-server glyph, so we pair `xserve` with a
    /// caution-triangle badge — same pattern as
    /// ``foo.badge.exclamationmark`` symbols Apple uses elsewhere.
    @ViewBuilder
    private func statusIcon(size: CGFloat) -> some View {
        if isReconnecting && !isStuck {
            ProgressView()
                .controlSize(.small)
                .frame(width: size, height: size)
        } else if isNetworkOffline {
            Image(systemName: "wifi.slash")
                .font(.system(size: size))
                .foregroundStyle(.secondary)
        } else {
            Image(systemName: "xserve")
                .font(.system(size: size))
                .foregroundStyle(.secondary)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: size * 0.55))
                        .foregroundStyle(.orange)
                        .offset(x: size * 0.22, y: size * 0.18)
                }
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        #if os(iOS)
        let checking = scenePhase == .active &&
            (matrixService.syncState != .running || matrixService.isReconnecting || isNetworkOffline)
        ZStack {
            if isStuck || (checking && connectionNotice != .hidden) { notice }
        }
        .task(id: checking) {
            connectionNotice = .hidden
            guard checking else { return }
            do {
                let clock = ContinuousClock()
                let started = clock.now
                try await clock.sleep(until: started + .seconds(10))
                try Task.checkCancellation()
                connectionNotice = .reconnecting
                try await clock.sleep(until: started + .seconds(30))
                try Task.checkCancellation()
                connectionNotice = .failed
            } catch {}
        }
        #else
        let offline = matrixService.syncState == .offline
        let checking = offline && !isNetworkOffline && scenePhase == .active
        ZStack {
            if stopped || isStuck || (offline && (isNetworkOffline || (checking && sustainedFailure))) {
                notice
            }
        }
        .task(id: checking) {
            sustainedFailure = false
            guard checking else { return }
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard !Task.isCancelled else { return }
            sustainedFailure = true
        }
        #endif
    }

    private var notice: some View {
        ViewThatFits(in: .horizontal) {
            if !dynamicTypeSize.isAccessibilitySize {
                regularContent
            }
            compactContent
        }
        .transaction { transaction in
            if reduceMotion { transaction.animation = nil }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 8)
        .task(id: matrixService.reconnectAllowedAt) {
            let until = matrixService.reconnectAllowedAt ?? .distantPast
            while !Task.isCancelled {
                remaining = max(0, Int(ceil(until.timeIntervalSinceNow)))
                if remaining == 0 { break }
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
    }

    @ViewBuilder
    private var retryButton: some View {
        if !isNetworkOffline && !isStuck && remaining == 0 {
            Button(retrying || isReconnecting ? "Retrying…" : "Retry", systemImage: "arrow.clockwise") {
                retrying = true
                let restart = stopped
                Task { @MainActor in
                    defer { retrying = false }
                    if restart {
                        _ = await matrixService.requestRefresh()
                    } else {
                        matrixService.startSyncIfNeeded()
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
            }
            .labelStyle(.titleOnly)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .disabled(retrying || isReconnecting)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("offline.retry")
        }
    }

    private var regularContent: some View {
        HStack(spacing: UIArea.banners.gap(10)) {
            statusIcon(size: UIArea.banners.size(14))
            Text(titleText)
                .font(.caption.weight(.semibold))
                .fixedSize(horizontal: true, vertical: true)
            retryButton
        }
    }

    private var compactContent: some View {
        VStack(spacing: UIArea.banners.gap(6)) {
            statusIcon(size: UIArea.banners.size(24))
            Text(titleText)
                .font(.callout.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            retryButton
        }
    }
}

// MARK: - Previews

#Preview("Network Offline") {
    VStack {
        Spacer()
        OfflineBanner()
    }
    .environment(\.matrixService, {
        let service = PreviewMatrixService()
        service.syncState = .offline
        service.isNetworkConnected = false
        return service
    }())
    .frame(width: 280, height: 200)
}

#Preview("Server Unreachable") {
    VStack {
        Spacer()
        OfflineBanner()
    }
    .environment(\.matrixService, {
        let service = PreviewMatrixService()
        service.syncState = .offline
        service.isNetworkConnected = true
        return service
    }())
    .frame(width: 280, height: 200)
}

#Preview("Last Connection Not Ended") {
    VStack {
        Spacer()
        OfflineBanner()
    }
    .environment(\.matrixService, {
        let service = PreviewMatrixService()
        service.syncState = .offline
        service.isSyncStopOverdue = true
        return service
    }())
    .frame(width: 280, height: 200)
}

#Preview("Network Offline (Compact)") {
    VStack {
        Spacer()
        OfflineBanner()
    }
    .environment(\.matrixService, {
        let service = PreviewMatrixService()
        service.syncState = .offline
        service.isNetworkConnected = false
        return service
    }())
    .frame(width: 116, height: 200)
}

#Preview("Online") {
    VStack {
        Spacer()
        OfflineBanner()
    }
    .environment(\.matrixService, PreviewMatrixService())
    .frame(width: 280, height: 200)
}
