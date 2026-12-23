// AccountToolsSections.swift
//
// Turning off recovery, resetting the account's identity, and the people the
// account ignores.

import RelayInterface
import RelayKit
import SwiftUI

/// The end of the Encryption settings.
struct EncryptionResetSection: View {
    let recoveryEnabled: Bool
    let onChange: () async -> Void
    @State private var isShowing = false

    var body: some View {
        Section {
            Button("Reset Encryption…", role: .destructive) { isShowing = true }
                .sheet(isPresented: $isShowing) {
                    EncryptionResetSheet(recoveryEnabled: recoveryEnabled, onChange: onChange)
                }
        } header: {
            Text("Reset")
            Text("For when every verified device and the recovery key are lost.")
        }
    }
}

private struct EncryptionResetSheet: View {
    let recoveryEnabled: Bool
    let onChange: () async -> Void

    @Environment(\.matrixService) private var matrixService
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsDisable = false
    @State private var confirmsReset = false
    @State private var asksPassword = false
    @State private var password = ""
    /// The reset under way, from asking the server to its confirmation.
    @State private var pending: IdentityReset?
    @State private var task: Task<Void, Never>?
    @State private var awaitsWebPage = false
    @State private var notice: String?

    var body: some View {
        SheetStack(title: "Reset Encryption", cancelTitle: task == nil ? "Done" : "Cancel") {
            Form {
                if recoveryEnabled {
                    Section {
                        Button("Turn Off Recovery and Key Backup…", role: .destructive) { confirmsDisable = true }
                    } footer: {
                        Text("Deletes the backup of your message keys from the server.")
                    }
                }
                Section {
                    Button("Reset Identity…", role: .destructive) { confirmsReset = true }
                } footer: {
                    Text("Gives your account a new cryptographic identity.")
                }
                if awaitsWebPage {
                    Section {
                        LabeledContent("Waiting for you to approve on the web page…") {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                if let notice {
                    Section { Text(notice) }
                }
            }
            .formStyle(.grouped)
            .disabled(task != nil)
            .confirmationDialog("Turn off recovery?", isPresented: $confirmsDisable, titleVisibility: .visible) {
                Button("Turn Off and Delete Backup", role: .destructive) {
                    perform {
                        try await service().disableRecovery()
                        await onChange()
                        notice = "Recovery is off and the backup was deleted."
                    }
                }
            } message: {
                Text("The backup of your message keys is deleted from the server, and your recovery key stops working. If you lose your devices, your encrypted history is lost with them.")
            }
        }
        .confirmationDialog("Reset your identity?", isPresented: $confirmsReset, titleVisibility: .visible) {
            Button("Reset Identity", role: .destructive, action: beginReset)
        } message: {
            Text("Everyone you have verified will have to verify you again, your other devices become unverified, and message history that only the server backup holds is lost. Set up recovery again afterwards.")
        }
        .alert("Confirm with Your Password", isPresented: $asksPassword) {
            SecureField("Password", text: $password)
            Button("Reset Identity", role: .destructive) {
                let typed = password
                password = ""
                guard let reset = pending else { return }
                perform { try await confirm(reset, password: typed) }
            }
            Button("Cancel", role: .cancel) {
                password = ""
                abandon()
            }
        }
        .sheetFrame(width: 440, height: 380)
        // Closing the sheet ends whatever was not confirmed.
        .onDisappear(perform: abandon)
    }

    private func service() throws -> MatrixService {
        guard let service = matrixService as? MatrixService else { throw RoomToolError.unavailable }
        return service
    }

    private func beginReset() {
        perform {
            guard let reset = try await service().beginIdentityReset() else {
                await finishReset()
                return
            }
            // Closed while the server answered: nothing may open or go on.
            guard !Task.isCancelled else {
                await reset.cancel()
                return
            }
            pending = reset
            switch reset.confirmation {
            case .password:
                asksPassword = true
            case .web(let url):
                awaitsWebPage = true
                openURL(url)
                // Returns once the page has been approved.
                try await confirm(reset, password: nil)
            }
        }
    }

    private func confirm(_ reset: IdentityReset, password: String?) async throws {
        do {
            try await reset.confirm(password: password)
        } catch {
            // When cancelled, abandon() has already seen to it.
            if !Task.isCancelled {
                pending = nil
                await reset.cancel()
            }
            throw error
        }
        // Done on the server even if the sheet has closed meanwhile.
        if !Task.isCancelled { pending = nil }
        await finishReset()
    }

    private func abandon() {
        task?.cancel()
        task = nil
        awaitsWebPage = false
        let reset = pending
        pending = nil
        if let reset { Task { await reset.cancel() } }
    }

    private func finishReset() async {
        await onChange()
        guard !Task.isCancelled else { return }
        notice = "Your identity was reset. Set up recovery to keep your message keys safe."
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        notice = nil
        task = Task {
            do { try await action() } catch { if !Task.isCancelled { notice = error.readableDescription } }
            if !Task.isCancelled {
                task = nil
                awaitsWebPage = false
            }
        }
    }
}

/// The people the account ignores, with a way back. In the Behavior settings.
struct IgnoredUsersSection: View {
    @State private var isShowing = false

    var body: some View {
        Section {
            Button("Ignored People…") { isShowing = true }
                .sheet(isPresented: $isShowing) { IgnoredUsersSheet() }
        }
    }
}

private struct IgnoredUsersSheet: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.dismiss) private var dismiss
    @State private var users: [String]?
    @State private var failure: String?

    var body: some View {
        SheetStack(title: "Ignored People", cancelTitle: "Done") {
            List {
                if let failure {
                    Text(failure).foregroundStyle(.red)
                }
                ForEach(users ?? [], id: \.self) { user in
                    HStack {
                        AvatarView(name: user, mxcURL: nil, size: UIArea.pages.size(28), colorID: user)
                        Text(user).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Stop Ignoring") {
                            Task {
                                do {
                                    try await matrixService.unignoreUser(userId: user)
                                    users?.removeAll { $0 == user }
                                } catch {
                                    failure = error.readableDescription
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                    }
                }
            }
            .listStyle(.inset)
            .overlay {
                if users?.isEmpty == true {
                    ContentUnavailableView(
                        "Nobody Ignored",
                        systemImage: "person.slash",
                        description: Text("People you ignore are listed here.")
                    )
                } else if users == nil, failure == nil {
                    ProgressView()
                }
            }
        }
        .sheetFrame(width: 440, height: 380)
        .task {
            do {
                guard let service = matrixService as? MatrixService else { throw RoomToolError.unavailable }
                users = try await service.ignoredUserIds()
            } catch {
                failure = error.readableDescription
            }
        }
    }
}
