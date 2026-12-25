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

nonisolated struct PeerContactLinks: Codable {
    var phone = ""
    var imessage = ""
    var kakao = ""
    var linkedIn = ""
    enum Field: String, CaseIterable, Identifiable {
        case profile = "Profile", phone = "Phone", imessage = "iMessage", kakao = "KakaoTalk", linkedIn = "LinkedIn"
        var id: String { rawValue }
    }

    // Explicit destinations only. The same field can have one room in each space.
    private var destinations: [String: [String: String]]?
    private var spaceID: String?
    private var roomID: String?

    init() {}

    func rooms(for field: Field) -> [String: String] {
        if field == .profile, let spaceID, let roomID, destinations == nil {
            return [spaceID: roomID]
        }
        return destinations?[field.rawValue] ?? [:]
    }

    mutating func setRoom(_ room: String?, space: String, field: Field) {
        var all = destinations ?? [Field.profile.rawValue: rooms(for: .profile)]
        all[field.rawValue, default: [:]][space] = room
        destinations = all
        spaceID = nil
        roomID = nil
    }

    func hasValue(_ field: Field) -> Bool {
        switch field {
        case .profile: true
        case .phone: !dialNumber.isEmpty
        case .imessage: !imessage.isEmpty
        case .kakao: !kakao.isEmpty
        case .linkedIn: !linkedIn.isEmpty
        }
    }

    var dialNumber: String {
        let digits = phone.filter { $0.isNumber || $0 == "+" }
        guard digits.contains(where: { $0.isNumber }), !digits.dropFirst().contains("+"),
              phone.allSatisfy({ $0.isNumber || "+- ()".contains($0) }) else { return "" }
        return digits
    }

    private func validLink(_ text: String, domains: [String]) -> Bool {
        if text.isEmpty { return true }
        guard let url = URL(string: text), url.scheme?.lowercased() == "https",
              let host = url.host()?.lowercased(), url.user == nil, url.password == nil else { return false }
        return domains.contains(host)
    }

    var isEmpty: Bool {
        [phone, imessage, kakao, linkedIn].allSatisfy(\.isEmpty) && rooms(for: .profile).isEmpty
    }

    var isValid: Bool {
        (phone.isEmpty || !dialNumber.isEmpty)
            && imessage.allSatisfy { $0.isLetter || $0.isNumber || "+-_.@".contains($0) }
            && validLink(kakao, domains: ["open.kakao.com", "pf.kakao.com", "talk.kakao.com"])
            && validLink(linkedIn, domains: ["linkedin.com", "www.linkedin.com", "kr.linkedin.com", "jp.linkedin.com"])
    }
}

/// A slide-in panel that displays a user's profile within the Members tab.
///
/// Shows the user's avatar, display name, Matrix ID, role badge, a "Message" button
/// for opening a DM, info section, and moderation actions (mute, kick, ban, ignore).
struct MemberDetailPanel: View {
    let profile: UserProfile
    let roomId: String

    /// Whether the current user has permission to change roles.
    var canEditRoles = false

    /// Whether the current user has permission to kick members.
    var canKick = false

    /// Whether the current user has permission to ban members.
    var canBan = false

    /// Called when the user selects a new power level for this member.
    var onRoleChange: ((Int64) async throws -> Void)?

    /// Called when the user taps the "Message" button to open a DM.
    var onMessageTap: (() -> Void)?

    /// Called when the user taps the back button to return to the member list.
    var onBack: () -> Void

    /// Called after a kick or ban succeeds, so the parent can refresh.
    var onModerationAction: (() -> Void)?

    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    @State private var isIgnored = false
    @State private var isPerformingAction = false
    @State private var confirmationAction: ModerationAction?
    @State private var showRoleChangeDialog = false
    @State private var isLoadingAvatar = false
    @State private var contactLinks = PeerContactLinks()
    @Environment(AppActions.self) private var appActions
    @State private var draftLinks = PeerContactLinks()
    @State private var selectedField = PeerContactLinks.Field.profile
    @State private var editingKey = ""
    @State private var editingContacts = false
    @Environment(\.openURL) private var openURL

    private var contactKey: String {
        "profile.contacts.\(matrixService.userId() ?? "anonymous").\(profile.userId)"
    }

    private var isSelf: Bool {
        profile.userId == matrixService.userId()
    }

    private var name: String {
        profile.displayName ?? MatrixName.short(profile.userId)
    }

    var body: some View {
        Form {
            Section {
                headerSection
                    .frame(maxWidth: .infinity)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            if isSelf, !(matrixService is DemoMatrixService) {
                Section { OwnStatusButton() }
            }
            #if os(macOS)
                Section { pinActions }
            #endif
            infoSection
            if !isSelf {
                if !(matrixService is DemoMatrixService) {
                    MemberTrustSection(userId: profile.userId, name: name).id(profile.userId)
                }
                if matrixService.userId() != nil, !contactLinks.isEmpty { contactSection }
                AlertChoiceSection(target: .person(profile.userId))
                FocusListShortcut(target: .person(profile.userId))
                actionsSection
            }
        }
        .formStyle(.grouped)
        #if os(macOS)
            .safeAreaInset(edge: .top) { backHeader }
        #elseif os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .listSectionSpacing(.compact)
            .contentMargins(.top, 0, for: .scrollContent)
        #endif
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(isPerformingAction || isLoadingAvatar)
        .task(id: contactKey) {
            editingContacts = false
            contactLinks = (try? JSONDecoder().decode(PeerContactLinks.self,
                from: UserDefaults.standard.data(forKey: contactKey) ?? Data())) ?? PeerContactLinks()
            // Another person: not the one before's answer meanwhile.
            isIgnored = false
            let ignored = (try? await matrixService.isUserIgnored(userId: profile.userId)) ?? false
            guard !Task.isCancelled else { return }
            isIgnored = ignored
        }
        .confirmationDialog(
            confirmationAction?.title ?? "",
            isPresented: Binding(
                get: { confirmationAction != nil },
                set: { if !$0 { confirmationAction = nil } }
            ),
            presenting: confirmationAction
        ) { action in
            Button(action.confirmLabel, role: .destructive) {
                performAction(action)
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action.message(for: name))
        }
        .sheet(isPresented: $editingContacts) {
            SheetStack(
                title: "Contact Details",
                action: SheetAction(
                    title: "Save",
                    isDisabled: !draftLinks.isValid || editingKey != contactKey
                ) {
                    guard editingKey == contactKey, matrixService.userId() != nil else { return }
                    for field in PeerContactLinks.Field.allCases where !draftLinks.hasValue(field) {
                        for space in draftLinks.rooms(for: field).keys {
                            draftLinks.setRoom(nil, space: space, field: field)
                        }
                    }
                    if let data = try? JSONEncoder().encode(draftLinks) {
                        contactLinks = draftLinks
                        UserDefaults.standard.set(data, forKey: contactKey)
                    }
                    editingContacts = false
                }
            ) {
                Form {
                    Section("Messages") {
                        TextField("Phone number", text: $draftLinks.phone)
                        TextField("iMessage number or email", text: $draftLinks.imessage)
                        TextField("KakaoTalk Open Chat URL", text: $draftLinks.kakao)
                        TextField("LinkedIn profile URL", text: $draftLinks.linkedIn)
                        if !draftLinks.isValid {
                            Text("Check the phone number, address, and HTTPS links for KakaoTalk or LinkedIn.")
                                .font(.caption).foregroundStyle(.red)
                        }
                    }
                    conversationEditor
                    Text("Saved on this device for this Matrix account and profile.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .formStyle(.grouped)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #endif
            }
            .sheetFrame(width: 480, height: 520)
            .presentationDetents([.medium, .large])
        }
        .confirmationDialog(
            "Change Role",
            isPresented: $showRoleChangeDialog
        ) {
            // Marked like the members list's own: an administrator cannot be demoted by you again.
            Button("Administrator (100)", role: .destructive) { changeRole(to: 100) }
            Button("Moderator (50)") { changeRole(to: 50) }
            Button("Member (0)") { changeRole(to: 0) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Change role for \(name). Making someone an administrator cannot be undone: they get the same power as you.")
        }
    }

    // MARK: - Back Header

    private var backHeader: some View {
        HStack {
            Button(action: onBack) {
                Label("Members", systemImage: "chevron.left")
            }
            .buttonStyle(.borderless)
            Spacer()
        }
        .padding(.horizontal, UIArea.info.gap(16))
        .padding(.vertical, UIArea.info.gap(8))
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(spacing: UIArea.info.gap(12)) {
            Button {
                Task { await openAvatarViewer() }
            } label: {
                AvatarView(name: name, mxcURL: profile.avatarURL, size: UIArea.info.size(68), colorID: profile.userId)
            }
            .buttonStyle(.plain)
            // Not `disabled`, which would dim the initials.
            .allowsHitTesting(profile.avatarURL != nil)
            .accessibilityHidden(profile.avatarURL == nil)
            .help(profile.avatarURL == nil ? "" : "View Picture")
            .accessibilityLabel("View Picture")

            VStack(spacing: UIArea.info.gap(4)) {
                Text(name)
                    .font(.title2)
                    .bold()
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                roleLabel
            }

            if !isSelf {
                HStack(spacing: UIArea.info.gap(8)) {
                    if let onMessageTap {
                        InspectorAction(title: "Message", symbol: "bubble.left.fill", action: onMessageTap)
                    }
                    if !phoneDigits.isEmpty, let url = URL(string: "tel:\(phoneDigits)") {
                        InspectorAction(title: "Call", symbol: "phone.fill") { openURL(url) }
                    }
                    InspectorAction(title: "Contact", symbol: "person.text.rectangle", action: editContacts)
                }
            }
        }
        .padding(.vertical, UIArea.info.gap(8))
    }

    /// What the person may do here; a button for those who can change it.
    @ViewBuilder
    private var roleLabel: some View {
        let badge = MemberRoleBadge(role: profile.role ?? .user, isCreator: profile.isCreator)
        if canEditRoles, !isSelf, !profile.isCreator {
            Button { showRoleChangeDialog = true } label: {
                HStack(spacing: UIArea.info.gap(4)) {
                    badge
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Change Role")
            .accessibilityLabel("Change Role")
        } else if profile.role != nil {
            badge
        }
    }

    private var phoneDigits: String { contactLinks.dialNumber }

    private var conversationEditor: some View {
        Section("Linked conversations") {
            Picker("Contact field", selection: $selectedField) {
                ForEach(PeerContactLinks.Field.allCases) { field in
                    Text(field.rawValue).tag(field)
                }
            }
            if draftLinks.hasValue(selectedField) {
                ForEach(matrixService.spaces.filter { !$0.isInvited }) { space in
                    roomPicker(space, field: selectedField)
                }
                if matrixService.spaces.isEmpty { Text("No spaces available.") }
            } else {
                Text("Enter the contact detail above to link conversations. Clearing it removes its links when saved.")
            }
        }
    }

    private func roomPicker(_ space: RoomSummary, field: PeerContactLinks.Field) -> some View {
        let rooms = matrixService.rooms.filter {
            !$0.isInvited && !$0.isSpace && $0.parentSpaceIds.contains(space.id)
        }
        let selected = draftLinks.rooms(for: field)[space.id]
        return Picker(space.name, selection: Binding<String?>(
            get: { draftLinks.rooms(for: field)[space.id] },
            set: { draftLinks.setRoom($0, space: space.id, field: field) }
        )) {
            Text("None").tag(String?.none)
            if let selected, !rooms.contains(where: { $0.id == selected }) {
                Text("Unavailable").tag(Optional(selected))
            }
            ForEach(rooms) { room in Text(room.name).tag(Optional(room.id)) }
        }
    }

    private func editContacts() {
        guard matrixService.userId() != nil else { return }
        editingKey = contactKey
        selectedField = .profile
        draftLinks = contactLinks
        editingContacts = true
    }

    // MARK: - Info

    private var contactSection: some View {
        Section {
            if !phoneDigits.isEmpty {
                contactAction("Call", icon: "phone", value: "tel:\(phoneDigits)")
                contactAction("SMS", icon: "message", value: "sms:\(phoneDigits)")
            }
            if !contactLinks.imessage.isEmpty {
                contactAction("iMessage", icon: "message.fill", value: "sms:\(contactLinks.imessage)")
            }
            if !contactLinks.kakao.isEmpty { contactAction("KakaoTalk", icon: "bubble.left.and.bubble.right", value: contactLinks.kakao) }
            if !contactLinks.linkedIn.isEmpty { contactAction("LinkedIn", icon: "person.crop.rectangle", value: contactLinks.linkedIn) }
            ForEach(PeerContactLinks.Field.allCases) { field in
                if contactLinks.hasValue(field) {
                    ForEach(contactLinks.rooms(for: field).keys.sorted(), id: \.self) { spaceID in
                        if let roomID = contactLinks.rooms(for: field)[spaceID],
                           let space = matrixService.spaces.first(where: { $0.id == spaceID && !$0.isInvited }),
                           let room = matrixService.rooms.first(where: {
                               $0.id == roomID && !$0.isInvited && !$0.isSpace && $0.parentSpaceIds.contains(spaceID)
                           }) {
                            Button("\(field.rawValue) · \(space.name) · \(room.name)", systemImage: "bubble.left.and.bubble.right") {
                                appActions.profileDestination = .init(space: spaceID, room: roomID)
                            }
                        }
                    }
                }
            }
            Button("Edit Contact Links\u{2026}", systemImage: "pencil", action: editContacts)
        } header: {
            Text("Contact")
        } footer: {
            Text("Choose a contact action to open the matching app. Messages are never sent automatically.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func contactAction(_ title: String, icon: String, value: String) -> some View {
        Button(title, systemImage: icon) {
            guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
            openURL(url)
        }
    }

    @ViewBuilder
    private var pinActions: some View {
        if !isSelf, let owner = matrixService.userId() {
            PersonPinButton(owner: owner, person: .init(id: profile.userId, name: name))
            if let room = matrixService.rooms.first(where: { $0.id == roomId }),
               room.isOneToOne, room.directUserId == profile.userId {
                ConversationPinButton(room: room)
            }
        }
    }

    private var infoSection: some View {
        Section {
            InspectorInfoRow(label: "Matrix ID", value: profile.userId, isCopyable: true)

            if let powerLevel = profile.powerLevel {
                InspectorInfoRow(
                    label: "Power Level",
                    value: profile.isCreator ? "∞" : "\(powerLevel)"
                )
            }
            #if os(iOS)
                pinActions
            #endif
        } header: {
            Text("About")
        }
    }

    // MARK: - Actions

    @ViewBuilder
    private var actionsSection: some View {
        Section("Actions") {
            ModerationButton(
                label: isIgnored ? "Unignore User" : "Ignore User",
                icon: isIgnored ? "eye" : "eye.slash", color: .secondary
            ) { confirmationAction = isIgnored ? .unignore : .ignore }
        }
        if canKick || canBan {
            Section {
                if canKick {
                    Button("Kick from Room", systemImage: "door.left.hand.open", role: .destructive) {
                        confirmationAction = .kick
                    }
                }
                if canBan {
                    Button("Ban from Room", systemImage: "xmark.shield", role: .destructive) {
                        confirmationAction = .ban
                    }
                }
            }
        }
    }

    // MARK: - Avatar Viewer

    private func openAvatarViewer() async {
        guard let mxcURL = profile.avatarURL, !isLoadingAvatar else { return }
        isLoadingAvatar = true
        defer { isLoadingAvatar = false }

        guard
            let data = await matrixService.mediaContent(
                mxcURL: mxcURL, mediaSourceJSON: nil
            )
        else { return }
        await MediaViewer.showImage(data, title: profile.displayName ?? profile.userId)
    }

    // MARK: - Action Handling

    private func changeRole(to powerLevel: Int64) {
        isPerformingAction = true
        Task {
            defer { isPerformingAction = false }
            do {
                try await onRoleChange?(powerLevel)
            } catch {
                errorReporter.report(.roleChangeFailed(error.readableDescription))
            }
        }
    }

    private func performAction(_ action: ModerationAction) {
        isPerformingAction = true
        Task {
            defer { isPerformingAction = false }
            do {
                switch action {
                case .kick:
                    try await matrixService.kickMember(
                        roomId: roomId, userId: profile.userId, reason: nil
                    )
                    onModerationAction?()
                case .ban:
                    try await matrixService.banMember(
                        roomId: roomId, userId: profile.userId, reason: nil
                    )
                    onModerationAction?()
                case .ignore:
                    try await matrixService.ignoreUser(userId: profile.userId)
                    isIgnored = true
                case .unignore:
                    try await matrixService.unignoreUser(userId: profile.userId)
                    isIgnored = false
                }
            } catch {
                // Errors are silently handled; a future enhancement could surface these.
            }
        }
    }
}

// MARK: - Moderation Action

private enum ModerationAction: Identifiable {
    case kick, ban, ignore, unignore

    var id: String {
        switch self {
        case .kick: "kick"
        case .ban: "ban"
        case .ignore: "ignore"
        case .unignore: "unignore"
        }
    }

    var title: String {
        switch self {
        case .kick: "Kick User"
        case .ban: "Ban User"
        case .ignore: "Ignore User"
        case .unignore: "Unignore User"
        }
    }

    var confirmLabel: String {
        switch self {
        case .kick: "Kick"
        case .ban: "Ban"
        case .ignore: "Ignore"
        case .unignore: "Unignore"
        }
    }

    func message(for name: String) -> String {
        switch self {
        case .kick:
            "Remove \(name) from this room. They can rejoin if invited."
        case .ban:
            "Ban \(name) from this room. They will not be able to rejoin until unbanned."
        case .ignore:
            "Ignore \(name). Their messages will be hidden across all rooms."
        case .unignore:
            "Stop ignoring \(name). Their messages will be visible again."
        }
    }
}

// MARK: - Moderation Button

private struct ModerationButton: View {
    let label: String
    let icon: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: UIArea.info.gap(8)) {
                Image(systemName: icon)
                    .foregroundStyle(color)
                    .frame(width: UIArea.info.size(20))
                Text(label)

                Spacer()
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

#Preview("Administrator") {
    MemberDetailPanel(
        profile: UserProfile(
            userId: "@alice:matrix.org",
            displayName: "Alice Smith",
            role: .administrator,
            powerLevel: 100
        ),
        roomId: "!design:matrix.org",
        canEditRoles: true,
        onRoleChange: { _ in },
        onMessageTap: { print("Message tapped") },
        onBack: { print("Back tapped") }
    )
    .environment(\.matrixService, PreviewMatrixService())
    .frame(width: 260, height: 600)
}

#Preview("Creator") {
    MemberDetailPanel(
        profile: UserProfile(
            userId: "@bob:matrix.org",
            displayName: "Bob Chen",
            role: .administrator,
            powerLevel: 100,
            isCreator: true
        ),
        roomId: "!design:matrix.org",
        canEditRoles: true,
        onRoleChange: { _ in },
        onMessageTap: { print("Message tapped") },
        onBack: { print("Back tapped") }
    )
    .environment(\.matrixService, PreviewMatrixService())
    .frame(width: 260, height: 600)
}
