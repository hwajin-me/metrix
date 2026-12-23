// QrLinkSheet.swift
//
// Both ends of signing in with a QR code: on the welcome page for the new
// device, and in the Sessions settings for the one that is signed in

import RelayInterface
import RelayKit
import SwiftUI

struct QrLinkSheet: View {
    enum Side {
        case signingIn
        case signedIn
    }

    let side: Side

    @Environment(\.matrixService) private var matrixService
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var step: QrLinkStep?
    @State private var isScanning = false
    @State private var homeserver = "matrix.org"
    @State private var digits = ""
    @State private var sentDigits = false
    @State private var failure: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        SheetStack(
            title: side == .signingIn ? "Sign In with QR Code" : "Link a Device",
            action: mainAction,
            secondaryAction: otherAction,
            cancelTitle: isDone ? nil : "Cancel"
        ) {
            ScrollView {
                VStack(spacing: UIArea.pages.gap(20)) { content }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(UIArea.pages.gap(24))
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .sheetFrame(width: 420, height: 520)
        .onDisappear { task?.cancel() }
    }

    private var isDone: Bool { if case .done = step { true } else { false } }

    private var hasServer: Bool {
        side == .signedIn || !homeserver.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The way on from what shows.
    private var mainAction: SheetAction? {
        if failure != nil { return SheetAction(title: "Start Again", perform: restart) }
        if isScanning { return nil }
        return switch step {
        case nil: SheetAction(title: "Scan a Code", role: nil) { isScanning = true }
        case .enterDigits(let send):
            SheetAction(title: "Continue", isDisabled: number == nil, isBusy: sentDigits) {
                guard let code = number else { return }
                sentDigits = true
                Task {
                    do { try await send(code) } catch { fail(error) }
                }
            }
        case .openPage(let url): SheetAction(title: "Open Page", role: nil) { openURL(url) }
        case .done: SheetAction(title: "Done") { dismiss() }
        default: nil
        }
    }

    private var otherAction: SheetAction? {
        guard failure == nil, !isScanning, step == nil else { return nil }
        return SheetAction(title: "Show a Code", role: nil, isDisabled: !hasServer) {
            run { service, onStep in
                if side == .signingIn {
                    try await service.signInShowingQrCode(
                        homeserver: homeserver.trimmingCharacters(in: .whitespacesAndNewlines), onStep: onStep
                    )
                } else {
                    try await service.linkDeviceShowingQrCode(onStep: onStep)
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let failure {
            SheetStep(
                symbol: "exclamationmark.triangle.fill", tint: .orange, title: "That Did Not Work", detail: "\(failure)"
            )
        } else if isScanning {
            Text("Point the camera at the QR code on your other device.")
            QrScanner(onCode: scanned)
                .frame(minHeight: 260)
                .clipShape(.rect(cornerRadius: Radius.large, style: .continuous))
            Button("Back to QR Options") { isScanning = false }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
        } else if let step {
            progress(step)
        } else {
            start
        }
    }

    @ViewBuilder
    private var start: some View {
        if side == .signingIn {
            SheetStep(
                symbol: "qrcode",
                title: "Use a Device You Trust",
                detail: "On a device where you are signed in already, open Settings in Metrix, then Sessions, then Link a Device."
            )
            TextField("Homeserver", text: $homeserver)
                .multilineTextAlignment(.leading)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
                .sheetField()
        } else {
            SheetStep(
                symbol: "qrcode",
                title: "Link Only Your Own Device",
                detail: "It will be able to read your messages and act as you."
            )
        }
    }

    @ViewBuilder
    private func progress(_ step: QrLinkStep) -> some View {
        switch step {
        case .starting:
            SheetStep(title: "Connecting…")
        case .showCode(let data):
            Text("Scan this with your other device.")
            QrCodeImage(data: data).frame(maxWidth: 300)
        case .enterDigits:
            Text("Enter the two digits your other device shows.")
            TextField("00", text: $digits)
                .font(.largeTitle.monospacedDigit())
                .multilineTextAlignment(.center)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
                .padding(.vertical, UIArea.pages.gap(8))
                .sheetField()
                .frame(maxWidth: 160)
        case .showDigits(let code):
            Text("Enter these digits on your other device.")
            Text(code).font(.system(size: UIArea.pages.size(64), weight: .semibold, design: .rounded).monospacedDigit())
        case .waitingForApproval(let code):
            SheetStep(
                title: "Waiting for Approval",
                detail: "Allow this sign-in on your other device. Its page should show this code:"
            )
            Text(code).font(.title.monospaced()).textSelection(.enabled)
        case .openPage(let url):
            SheetStep(
                symbol: "safari",
                title: "Allow the New Device",
                detail: "Finish on your server\u{2019}s page at \(url.host() ?? "")."
            )
        case .finishing:
            SheetStep(title: "Passing On Your Encryption Keys…")
        case .done:
            SheetStep(
                symbol: "checkmark.circle.fill",
                tint: .green,
                title: side == .signingIn ? "You Are Signed In" : "Your New Device Is Signed In and Verified"
            )
        }
    }

    private var number: UInt8? {
        digits.wholeMatch(of: /[0-9]{2}/) == nil ? nil : UInt8(digits)
    }

    private func scanned(_ code: Data) {
        isScanning = false
        run { service, onStep in
            if side == .signingIn {
                try await service.signInScanning(qrCode: code, onStep: onStep)
            } else {
                try await service.linkDevice(qrCode: code, onStep: onStep)
            }
        }
    }

    private func run(
        _ action: @escaping (MatrixService, @escaping @MainActor (QrLinkStep) -> Void) async throws -> Void
    ) {
        step = .starting
        task = Task {
            do {
                guard let service = matrixService as? MatrixService else { throw RoomToolError.unavailable }
                try await action(service) { if !Task.isCancelled { step = $0 } }
            } catch {
                if !Task.isCancelled { fail(error) }
            }
        }
    }

    private func fail(_ error: Error) {
        failure = error.readableDescription
    }

    private func restart() {
        task?.cancel()
        task = nil
        failure = nil
        step = nil
        digits = ""
        sentDigits = false
    }
}

/// On the welcome page: the two other ways in.
struct MoreWaysInButtons: View {
    private enum Choice: String, Identifiable {
        case qr, create
        var id: String { rawValue }
    }

    @State private var choice: Choice?
    @Environment(AppActions.self) private var appActions: AppActions?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: UIArea.pages.gap(20)) { buttons }
            VStack(spacing: UIArea.pages.gap(14)) { buttons }
        }
        .font(.callout)
        .buttonStyle(.borderless)
        .sheet(item: $choice) { choice in
            switch choice {
            case .qr: QrLinkSheet(side: .signingIn)
            case .create: RegistrationSheet()
            }
        }
    }

    @ViewBuilder
    private var buttons: some View {
        Button("Try the Demo") { appActions?.startDemo() }
            .help("Look around the app with sample conversations, without an account")
            .accessibilityIdentifier("demo.enter")
        Button("Use a QR Code") { choice = .qr }
            .help("Sign in by scanning a code with a device you are signed in on")
        Button("Create an Account") { choice = .create }
    }
}

/// In the Sessions settings.
struct LinkDeviceSection: View {
    @Environment(\.matrixService) private var matrixService
    @State private var isOffered = false
    @State private var isShowing = false

    var body: some View {
        Section {
            Button("Link a Device…", systemImage: "qrcode") { isShowing = true }
                .disabled(!isOffered)
                .sheet(isPresented: $isShowing) { QrLinkSheet(side: .signedIn) }
                .task { isOffered = await (matrixService as? MatrixService)?.canLinkDevices() ?? false }
        } footer: {
            Text(
                isOffered
                    ? "Sign in on another device with a QR code. It is verified right away."
                    : "Your server does not offer signing in with a QR code.")
        }
    }
}
