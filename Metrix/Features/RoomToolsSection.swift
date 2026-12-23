// RoomToolsSection.swift
//
// The end of the room inspector's Security tab: turning on encryption, people
// asking to join, banned people, and reporting the room.

import RelayInterface
import RelayKit
import SwiftUI

/// A form that ends with them. It holds the whole form, since a form gives what
/// is put on a part of it to each of that part's rows.
struct RoomToolsForm<Content: View>: View {
    let roomId: String
    let isEncrypted: Bool
    @ViewBuilder let content: Content

    @Environment(\.matrixService) private var matrixService
    @AppStorage(EncryptionWarnings.storageKey) private var hidesEncryptionWarnings = false
    @State private var permissions = RoomToolPermissions()
    @State private var requests: [JoinRequest] = []
    @State private var banRequest: JoinRequest?
    @State private var banned: [ToolPerson] = []
    @State private var confirmsEncryption = false
    @State private var isReporting = false
    @State private var reportReason = ""
    @State private var isWorking = false
    @State private var turnedOnEncryption = false
    @State private var notice: String?
    @State private var upgrade: RoomUpgradeOffer?
    @State private var confirmsUpgrade = false

    private var service: MatrixService? { matrixService as? MatrixService }

    var body: some View {
        Form {
            content
            if permissions.canEnableEncryption, !hidesEncryptionWarnings, !isEncrypted,
                !turnedOnEncryption
            {
                box("Turn On Encryption", systemImage: "lock") {
                    Button("Encrypt This Room…") { confirmsEncryption = true }
                }
            }
            if permissions.canAnswerRequests, !requests.isEmpty {
                box("Requests to Join", systemImage: "person.badge.clock") {
                    ForEach(requests) { request in
                        PersonRow(person: request.person) {
                            Button("Accept") { perform { try await request.accept() } }
                            Menu("More", systemImage: "ellipsis.circle") {
                                Button("Decline", role: .destructive) { perform { try await request.decline() } }
                                if permissions.canBan {
                                    Button("Decline and Ban", role: .destructive) {
                                        banRequest = request
                                    }
                                }
                            }
                            .labelStyle(.iconOnly)
                            .fixedSize()
                        }
                    }
                }
            }
            if permissions.canBan, !banned.isEmpty {
                box("Banned", systemImage: "xmark.shield") {
                    ForEach(banned) { person in
                        PersonRow(person: person) {
                            Button("Unban") {
                                perform {
                                    try await matrixService.unbanMember(roomId: roomId, userId: person.id)
                                    banned.removeAll { $0.id == person.id }
                                }
                            }
                        }
                    }
                }
            }
            if let upgrade {
                box("Room Version", systemImage: "arrow.up.circle") {
                    Text("This room is version \(upgrade.current). Your server suggests \(upgrade.target).")
                        .font(.callout)
                    Button("Upgrade Room…") { confirmsUpgrade = true }
                        .confirmationDialog(
                            "Upgrade this room?", isPresented: $confirmsUpgrade, titleVisibility: .visible
                        ) {
                            Button("Upgrade and Invite Everyone", role: .destructive) {
                                upgradeRoom(to: upgrade, inviting: true)
                            }
                            Button("Upgrade Only", role: .destructive) {
                                upgradeRoom(to: upgrade, inviting: false)
                            }
                        } message: {
                            Text(
                                "A new room takes this one's place. Nobody can write here afterwards, and everyone has to join the new room. This cannot be undone."
                            )
                        }
                }
            }
            box("Report", systemImage: "exclamationmark.bubble") {
                Button("Report Room…", role: .destructive) { isReporting = true }
            }
        }
        .formStyle(.grouped)
        .disabled(isWorking)
        .task(id: roomId) { await load() }
        .confirmationDialog(
            "Encrypt this room?", isPresented: $confirmsEncryption, titleVisibility: .visible
        ) {
            Button("Turn On Encryption") {
                perform {
                    guard let service else { throw RoomToolError.unavailable }
                    try await service.enableRoomEncryption(roomId: roomId)
                    turnedOnEncryption = true
                }
            }
        } message: {
            Text(
                "This cannot be undone. Bots and bridges may stop working, and new members cannot read earlier messages."
            )
        }
        .confirmationDialog("Decline and ban this person?",
            isPresented: Binding(get: { banRequest != nil }, set: { if !$0 { banRequest = nil } }),
            titleVisibility: .visible, presenting: banRequest
        ) { request in
            Button("Decline and Ban", role: .destructive) {
                perform {
                    try await request.declineAndBan()
                    await loadBanned()
                }
            }
        } message: { request in
            Text("\(request.person.name) (\(request.person.id)) will not be able to join this room until unbanned.")
        }
        .alert("Report Room", isPresented: $isReporting) {
            TextField("Reason", text: $reportReason)
            Button("Report", role: .destructive) {
                let reason = reportReason
                reportReason = ""
                perform {
                    try await matrixService.reportRoom(roomId: roomId, reason: reason)
                    notice = "The room was reported to your homeserver's administrators."
                }
            }
            Button("Cancel", role: .cancel) { reportReason = "" }
        } message: {
            Text("Your homeserver's administrators will see this room and the reason you give.")
        }
        .alert("Room", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK") { notice = nil }
        } message: {
            Text(notice ?? "")
        }
    }

    private func box(
        _ title: LocalizedStringKey, systemImage: String, @ViewBuilder content: () -> some View
    ) -> some View {
        Section {
            Group(content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
        } header: {
            Label(title, systemImage: systemImage)
                .foregroundStyle(.secondary)
        }
    }

    private func load() async {
        guard let service, let allowed = try? await service.roomToolPermissions(roomId: roomId) else {
            return
        }
        permissions = allowed
        if allowed.canBan { await loadBanned() }
        upgrade = try? await service.roomUpgradeOffer(roomId: roomId)
        // Last: it goes on until the view is gone.
        if allowed.canAnswerRequests, let updates = try? await service.joinRequests(roomId: roomId) {
            for await update in updates { requests = update }
        }
    }

    private func upgradeRoom(to offer: RoomUpgradeOffer, inviting: Bool) {
        perform {
            guard let service else { throw RoomToolError.unavailable }
            let result = try await service.upgradeRoom(
                roomId: roomId, to: offer.target, invitingMembers: inviting)
            upgrade = nil
            notice =
                result.notInvited.isEmpty
                ? "The room was upgraded. The conversation goes on in the new one."
                : "The room was upgraded, but these people could not be invited: \(result.notInvited.joined(separator: ", "))"
        }
    }

    private func loadBanned() async {
        if let people = try? await service?.bannedMembers(roomId: roomId) { banned = people }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        isWorking = true
        Task {
            defer { isWorking = false }
            do { try await action() } catch { notice = error.readableDescription }
        }
    }
}

private struct PersonRow<Actions: View>: View {
    let person: ToolPerson
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: UIArea.info.gap(8)) {
            AvatarView(name: person.name, mxcURL: person.avatarURL, size: UIArea.info.size(28))
            VStack(alignment: .leading, spacing: 1) {
                Text(person.name).lineLimit(1)
                // The name is the person's own choice; the ID is not.
                Text(person.id).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(
                    .middle)
                if let reason = person.reason, !reason.isEmpty {
                    Text(reason).font(.caption).lineLimit(3)
                }
            }
            Spacer(minLength: 4)
            actions
        }
    }
}
