// AccountSecuritySection.swift
//
// Password, status, deleting the account and the privacy policy, in the Account settings

import RelayInterface
import RelayKit
import SwiftUI

struct AccountSecuritySection: View {
    @Environment(\.matrixService) private var matrixService
    @State private var change = PasswordChange.unavailable
    @State private var sheet: Sheet?
    @State private var isAdmin = false
    @State private var canDelete = false

    private enum Sheet: String, Identifiable {
        case password, status, delete
        var id: String { rawValue }
    }

    var body: some View {
        Section {
            Button("Set Status…") { sheet = .status }
                .sheet(item: $sheet) { sheet in
                    switch sheet {
                    case .password: PasswordSheet()
                    case .status: StatusSheet()
                    case .delete: DeleteAccountSheet()
                    }
                }
                .task {
                    guard let service = matrixService as? MatrixService else { return }
                    change = await service.passwordChange()
                    isAdmin = await service.isServerAdmin()
                    canDelete = service.canDeleteAccountHere()
                }
            if change == .available {
                Button("Change Password…") { sheet = .password }
            }
        } footer: {
            if change == .onAccountPage {
                Text("Your password is changed on your server's account page.")
            }
        }
        if isAdmin { ServerAdminSection() }
        Section {
            if let policy = URL(string: OAuthClientIdentity.policyURI) {
                Link("Privacy Policy", destination: policy)
            }
            if let support = URL(string: "support/", relativeTo: URL(string: OAuthClientIdentity.clientURI)) {
                Link("Support", destination: support.absoluteURL)
            }
        }
        if canDelete {
            Section {
                Button("Delete Account…", role: .destructive) { sheet = .delete }
            } footer: {
                Text("Your server deactivates the account for good and erases what it can. This cannot be undone.")
            }
        }
    }
}

private struct DeleteAccountSheet: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    /// The deletion waits for the server's single sign-on page.
    @State private var pending: MatrixService.WebConfirmation?
    @State private var isConfirming = false
    @State private var isWorking = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Password", text: $password).textContentType(.password)
                        .disabled(pending != nil)
                } header: {
                    Text("Leave the password empty if you sign in with single sign-on.")
                        .textCase(nil)
                } footer: {
                    Text("Your account is deactivated on your server: nobody can sign in to it again, and the ID cannot be used again. The server erases your profile, and your messages for people who join later. Messages others already have stay with them. Metrix then removes everything of this account from this device.")
                }
                if let pending {
                    Section {
                        Link("Open the Confirmation Page", destination: pending.page)
                    } footer: {
                        Text("Your server asks you to confirm with single sign-on. Finish on the page that opened, then choose Delete again.")
                    }
                }
                if let failure { Section { Text(failure).foregroundStyle(.red) } }
            }
            .formStyle(.grouped)
            .disabled(isWorking)
            .navigationTitle("Delete Account")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Delete", role: .destructive) { isConfirming = true }
                        .disabled(isWorking)
                }
            }
            .confirmationDialog("Delete this account for good?", isPresented: $isConfirming, titleVisibility: .visible) {
                Button("Delete Account", role: .destructive) { delete() }
            } message: {
                Text("This cannot be undone.")
            }
        }
        .interactiveDismissDisabled(isWorking)
        .sheetFrame(width: 420, height: 340)
    }

    private func delete() {
        isWorking = true
        failure = nil
        Task {
            defer { isWorking = false }
            do {
                guard let service = matrixService as? MatrixService else { throw RoomToolError.unavailable }
                let wasPending = pending != nil
                pending = try await service.deleteAccount(password: password, confirmed: pending)
                if let pending {
                    if wasPending { failure = "The server has not seen your confirmation yet." }
                    PlatformActions.open(pending.page)
                    return
                }
                password = ""
                dismiss()
            } catch {
                // The next try starts over: this confirmation may be spent.
                pending = nil
                failure = error.readableDescription
            }
        }
    }
}

private struct PasswordSheet: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.dismiss) private var dismiss
    @State private var current = ""
    @State private var new = ""
    @State private var repeated = ""
    @State private var signsOutOthers = false
    @State private var isWorking = false
    @State private var isDone = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                if isDone {
                    Section { Label("Your password was changed.", systemImage: "checkmark.circle.fill") }
                } else {
                    Section {
                        SecureField("Current Password", text: $current).textContentType(.password)
                        SecureField("New Password", text: $new).textContentType(.newPassword)
                        SecureField("Repeat New Password", text: $repeated).textContentType(.newPassword)
                    } footer: {
                        if !repeated.isEmpty, new != repeated { Text("The new passwords are not the same.") }
                    }
                    Section {
                        Toggle("Sign Out My Other Devices", isOn: $signsOutOthers)
                    } footer: {
                        Text("Turn this on if someone else may know your password. Those devices lose their message keys, so make sure recovery is set up.")
                    }
                }
                if let failure { Section { Text(failure).foregroundStyle(.red) } }
            }
            .formStyle(.grouped)
            .disabled(isWorking)
            .navigationTitle("Change Password")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(isDone ? "Done" : "Cancel") { dismiss() } }
                if !isDone {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Change", action: save)
                            .disabled(current.isEmpty || new.isEmpty || new != repeated || isWorking)
                    }
                }
            }
        }
        .interactiveDismissDisabled(isWorking)
        .sheetFrame(width: 420, height: 400)
    }

    private func save() {
        isWorking = true
        failure = nil
        Task {
            defer { isWorking = false }
            do {
                guard let service = matrixService as? MatrixService else { throw RoomToolError.unavailable }
                try await service.changePassword(current: current, new: new, signOutOthers: signsOutOthers)
                (current, new, repeated) = ("", "", "")
                isDone = true
            } catch {
                failure = error.readableDescription
            }
        }
    }
}

private struct StatusSheet: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.dismiss) private var dismiss
    @State private var presence: Presence?
    @State private var isLoading = true
    @State private var isWorking = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                if isLoading {
                    ProgressView()
                } else if let shown = presence {
                    Section {
                        Picker("Status", selection: Binding(
                            get: { shown.state }, set: { presence?.state = $0 }
                        )) {
                            ForEach(Presence.State.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        TextField("What are you up to?", text: Binding(
                            get: { shown.message }, set: { presence?.message = $0 }
                        ))
                    } footer: {
                        Text("People you share a room with can see this. Your server may change it by itself when you use Metrix.")
                    }
                } else {
                    Text("Your server does not keep anyone's status.")
                }
                if let failure { Section { Text(failure).foregroundStyle(.red) } }
            }
            .formStyle(.grouped)
            .navigationTitle("Status")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(presence == nil || isWorking)
                }
            }
        }
        .sheetFrame(width: 400, height: 280)
        .task {
            if let service = matrixService as? MatrixService, let userId = service.userId() {
                presence = await service.presence(userId: userId)
            }
            isLoading = false
        }
    }

    private func save() {
        guard let presence, let service = matrixService as? MatrixService else { return }
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                try await service.setPresence(presence)
                dismiss()
            } catch {
                failure = error.readableDescription
            }
        }
    }
}

extension Presence.State {
    var label: String {
        switch self {
        case .online: "Online"
        case .away: "Away"
        case .offline: "Offline"
        }
    }

    var color: Color {
        switch self {
        case .online: .green
        case .away: .orange
        case .offline: .gray
        }
    }
}
