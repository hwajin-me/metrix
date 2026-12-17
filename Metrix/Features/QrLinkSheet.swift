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
        NavigationStack {
            Form {
                content
            }
            .formStyle(.grouped)
            .safeAreaInset(edge: .bottom) {
                if failure == nil && !isScanning && step == nil {
                    startActions.padding().frame(maxWidth: .infinity).background(.bar)
                }
            }
            .navigationTitle(side == .signingIn ? "Sign In with QR Code" : "Link a Device")

            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isDone ? "Done" : "Cancel", role: .close) { dismiss() }
                }
            }
        }
        .sheetFrame(width: 420, height: 520)
        .onDisappear { task?.cancel() }
    }

    private var isDone: Bool { if case .done = step { true } else { false } }

    @ViewBuilder
    private var content: some View {
        if let failure {
            ContentUnavailableView(
                "That Did Not Work", systemImage: "exclamationmark.triangle", description: Text(failure))
            Button("Start Again", action: restart).buttonStyle(.borderedProminent)
        } else if isScanning {
            Text("Point the camera at the QR code on your other device.")
            QrScanner(onCode: scanned).frame(minHeight: 260)
        } else if let step {
            progress(step)
        } else {
            start
        }
    }

    @ViewBuilder
    private var start: some View {
        Image(systemName: "qrcode").font(.system(size: 64)).foregroundStyle(.tint).accessibilityHidden(true)
        if side == .signingIn {
            Text(
                "Use a device where you are signed in already. In Metrix, open Settings, then Sessions, then Link a Device."
            )
            TextField("Homeserver", text: $homeserver)
                .autocorrectionDisabled()
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                #endif

        } else {
            Text("Link only your own device. It will be able to read your messages and act as you.")
        }
    }

    private var startActions: some View {
        VStack(spacing: 12) {
            Button {
                isScanning = true
            } label: {
                Text("Scan a Code").frame(maxWidth: .infinity)
            }.buttonStyle(.glassProminent)
            Button("Show a Code") {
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
            .buttonStyle(.glass)
            .disabled(side == .signingIn && homeserver.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @ViewBuilder
    private func progress(_ step: QrLinkStep) -> some View {
        switch step {
        case .starting:
            ProgressView("Connecting…")
        case .showCode(let data):
            Text("Scan this with your other device.")
            QrCodeImage(data: data).frame(maxWidth: 300)
        case .enterDigits(let send):
            Text("Enter the two digits your other device shows.")
            TextField("00", text: $digits)
                .font(.largeTitle.monospacedDigit())
                .multilineTextAlignment(.center)
                #if os(iOS)
                    .keyboardType(.numberPad)
                #endif
            Button("Continue") {
                guard let code = number else { return }
                sentDigits = true
                Task {
                    do { try await send(code) } catch { fail(error) }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(number == nil || sentDigits)
        case .showDigits(let code):
            Text("Enter these digits on your other device.")
            Text(code).font(.system(size: 64, weight: .semibold, design: .rounded).monospacedDigit())
        case .waitingForApproval(let code):
            ProgressView()
            Text("Allow this sign-in on your other device. Its page should show this code:")
            Text(code).font(.title.monospaced()).textSelection(.enabled)
        case .openPage(let url):
            Text("Allow the new device on your server's page.")
            Text(url.host() ?? "").foregroundStyle(.secondary)
            Button("Open Page") { openURL(url) }.buttonStyle(.borderedProminent)
        case .finishing:
            ProgressView("Passing on your encryption keys…")
        case .done:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 64)).foregroundStyle(.green)
                .accessibilityHidden(true)
            Text(side == .signingIn ? "You are signed in." : "Your new device is signed in and verified.")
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

    var body: some View {
        HStack(spacing: 16) {
            Button("Sign In with QR Code", systemImage: "qrcode") { choice = .qr }
            Button("Create an Account", systemImage: "person.badge.plus") { choice = .create }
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
