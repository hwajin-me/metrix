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

/// A notice floating over the conversation list while this session is not
/// verified, or while another device asks to verify it.
///
/// A request from another device always appears. The reminder can be put off
/// until the next launch, or for good, which Encryption settings undo.
struct SessionVerificationBanner: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.matrixService) private var matrixService
    @Binding var verificationItem: VerificationItem?
    /// For as long as the app runs, also when the row scrolls out of a list.
    private var isDismissed: Bool {
        get { BannerDismissal.shared.isDismissed }
        nonmutating set { BannerDismissal.shared.isDismissed = newValue }
    }
    @AppStorage(EncryptionWarnings.storageKey) private var hidesWarnings = false
    @AppStorage(VerificationReminder.storageKey) private var hidesReminder = false
    @Environment(\.hasSpaceRail) private var hasSpaceRail
    @State private var bannerWidth: CGFloat = 0
    @State private var isStarting = false
    @State private var failure: String?

    private func verify(incoming: Bool) {
        guard !isStarting else { return }
        isStarting = true
        Task {
            defer { isStarting = false }
            do {
                guard let model = try await matrixService.makeSessionVerificationViewModel(acceptingIncomingRequest: incoming) else {
                    failure = String(localized: "Verification is unavailable. Check your connection and try again.")
                    return
                }
                if incoming { matrixService.pendingVerificationRequest = nil }
                verificationItem = VerificationItem(viewModel: model)
            } catch {
                failure = error.readableDescription
            }
        }
    }

    /// Width threshold below which the banner switches to compact layout.
    private static let compactThreshold: CGFloat = 140

    /// Whether the banner should display in compact mode.
    private var isCompact: Bool {
        #if os(iOS)
        return false
        #else
        let effectiveWidth = hasSpaceRail ? bannerWidth : bannerWidth - SpaceRail.width
        return bannerWidth > 0 && effectiveWidth < Self.compactThreshold
        #endif
    }

    /// Whether the banner should be visible.
    private var isVisible: Bool {
        if matrixService.pendingVerificationRequest != nil {
            return true
        }
        return matrixService.hasCheckedVerificationState
            && !matrixService.isSessionVerified
            && !isDismissed
            && !hidesWarnings
            && !hidesReminder
    }

    var body: some View {
        if isVisible {
            let request = matrixService.pendingVerificationRequest
            Group {
                if isCompact {
                    compactContent(request)
                } else {
                    regularContent(request)
                }
            }
            .disabled(isStarting)
            .alert("Unable to Start Verification",
                   isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(failure ?? "") }
            .floatingNotice()
            #if os(macOS)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newValue in
                bannerWidth = newValue
            }
            #endif
            .transition(.move(edge: PlatformActions.noticeEdge).combined(with: .opacity))
        }
    }

    // MARK: - Content

    private func regularContent(_ request: IncomingVerificationRequest?) -> some View {
        VStack(alignment: .leading, spacing: UIArea.banners.gap(10)) {
            HStack(alignment: .top, spacing: UIArea.banners.gap(10)) {
                symbol(request)
                VStack(alignment: .leading, spacing: 1) {
                    Text(request == nil ? "Session Not Verified" : "Verification Request")
                        .font(.callout.weight(.semibold))
                    Text(request.map { "From device \($0.deviceId)" } ?? "Verify to read encrypted messages here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                if request == nil { dismissMenu }
            }
            let buttons = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: UIArea.banners.gap(8))) : AnyLayout(HStackLayout(spacing: UIArea.banners.gap(8)))
            buttons { actions(request) }
                .controlSize(PlatformActions.noticeControlSize)
        }
    }

    /// In a sidebar too narrow for text: the symbol over its buttons.
    private func compactContent(_ request: IncomingVerificationRequest?) -> some View {
        VStack(spacing: UIArea.banners.gap(8)) {
            symbol(request)
                .help(request == nil ? "Session Not Verified" : "Verification Request")
            actions(request)
                .controlSize(.small)
            if request == nil { dismissMenu }
        }
    }

    private func symbol(_ request: IncomingVerificationRequest?) -> some View {
        Image(systemName: request == nil ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
            .font(.title2)
            .foregroundStyle(request == nil ? Color.orange : Color.accentColor)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func actions(_ request: IncomingVerificationRequest?) -> some View {
        if request != nil {
            Button(role: .cancel) {
                Task { await matrixService.declinePendingVerificationRequest() }
            } label: {
                Text("Decline").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
        }
        Button { verify(incoming: request != nil) } label: {
            Text(request == nil ? "Verify" : "Accept").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
    }

    private var dismissMenu: some View {
        Menu {
            Button("Not Now", systemImage: "clock") { withAnimation { isDismissed = true } }
            Button("Don\u{2019}t Show Again", systemImage: "bell.slash") { withAnimation { hidesReminder = true } }
        } label: {
            Image(systemName: "xmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: PlatformActions.noticeHitSize, height: PlatformActions.noticeHitSize)
                .contentShape(.rect)
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("Dismiss verification reminder")
        .help("Dismiss")
        // Level with the title, whatever room the click has around it.
        .padding(.top, (20 - PlatformActions.noticeHitSize) / 2)
        .padding(.trailing, (14 - PlatformActions.noticeHitSize) / 2)
    }
}

// MARK: - Previews

#Preview("Incoming Request") {
    @Previewable @State var verificationItem: VerificationItem?
    let service = PreviewMatrixService()
    service.isSessionVerified = false
    service.pendingVerificationRequest = IncomingVerificationRequest(
        deviceId: "ABCDEF1234",
        senderId: "@alice:matrix.org",
        flowId: "preview-flow"
    )
    return VStack {
        Spacer()
        SessionVerificationBanner(verificationItem: $verificationItem)
    }
    .environment(\.matrixService, service)
    .frame(width: 280, height: 200)
}

#Preview("Incoming Request (Compact)") {
    @Previewable @State var verificationItem: VerificationItem?
    let service = PreviewMatrixService()
    service.isSessionVerified = false
    service.pendingVerificationRequest = IncomingVerificationRequest(
        deviceId: "ABCDEF1234",
        senderId: "@alice:matrix.org",
        flowId: "preview-flow"
    )
    return VStack {
        Spacer()
        SessionVerificationBanner(verificationItem: $verificationItem)
    }
    .environment(\.matrixService, service)
    .frame(width: 116, height: 200)
}

#Preview("Unverified") {
    @Previewable @State var verificationItem: VerificationItem?
    let service = PreviewMatrixService()
    service.isSessionVerified = false
    return VStack {
        Spacer()
        SessionVerificationBanner(verificationItem: $verificationItem)
    }
    .environment(\.matrixService, service)
    .frame(width: 280, height: 200)
}

#Preview("Unverified (Compact)") {
    @Previewable @State var verificationItem: VerificationItem?
    let service = PreviewMatrixService()
    service.isSessionVerified = false
    return VStack {
        Spacer()
        SessionVerificationBanner(verificationItem: $verificationItem)
    }
    .environment(\.matrixService, service)
    .frame(width: 116, height: 200)
}

#Preview("Verified") {
    @Previewable @State var verificationItem: VerificationItem?
    SessionVerificationBanner(verificationItem: $verificationItem)
        .environment(\.matrixService, PreviewMatrixService())
        .frame(width: 280, height: 200)
}

@Observable
final class BannerDismissal {
    static let shared = BannerDismissal()
    var isDismissed = false
}
