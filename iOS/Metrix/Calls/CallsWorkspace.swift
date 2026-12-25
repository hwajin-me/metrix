import CryptoKit
import RelayInterface
import SwiftUI

struct CallRecent: Identifiable, Codable {
    let id: UUID
    let roomID: String?
    let title: String
    let date: Date
    let incoming: Bool
    let connected: Bool
}

/// History for calls handled by Metrix. Scope it to the signed-in account.
@Observable @MainActor
final class CallRecents {
    static let shared = CallRecents()
    private var records: [String: [CallRecent]] = [:]
    @ObservationIgnored private var cachedReads: [String: [CallRecent]] = [:]

    func latest(account: String) -> [CallRecent] {
        if let loaded = records[account] ?? cachedReads[account] { return loaded }
        let data = UserDefaults.standard.data(forKey: key(account))
        let loaded = data.flatMap { try? JSONDecoder().decode([CallRecent].self, from: $0) } ?? []
        cachedReads[account] = loaded
        return loaded
    }

    func save(_ call: CallRecent, account: String) {
        let previous = latest(account: account).filter { $0.id != call.id }
        let updated = [call] + previous.prefix(99)
        records[account] = updated
        if let data = try? JSONEncoder().encode(updated) {
            UserDefaults.standard.set(data, forKey: key(account))
        }
    }

    func remove(account: String) {
        cachedReads.removeValue(forKey: account)
        records.removeValue(forKey: account)
        UserDefaults.standard.removeObject(forKey: key(account))
    }

    private func key(_ account: String) -> String {
        let digest = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return "calls.recents." + digest
    }
}

struct CallsWorkspace: View {
    let openConversation: (String) -> Void
    let newChat: () -> Void
    @Environment(\.matrixService) private var service
    @Environment(\.callManager) private var callManager
    @Environment(\.errorReporter) private var errors
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page = Page.recent
    @State private var search = ""
    @State private var dialContacts: [DialContact] = []
    @State private var number = ""
    @State private var inviteCode = ""
    @State private var enrolling = false
    @State private var showDialError = false

    private enum Page: CaseIterable, Hashable {
        case chats, recent, contacts, dial

        var title: LocalizedStringKey {
            switch self {
            case .chats: "New Chat"
            case .recent: "Recent"
            case .contacts: "Contacts"
            case .dial: "Dial"
            }
        }

        var icon: String {
            switch self {
            case .chats: "bubble.left"
            case .recent: "clock.arrow.circlepath"
            case .contacts: "person.crop.rectangle"
            case .dial: "circle.grid.3x3"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            switch page {
            case .chats: chats
            case .recent: recents
            case .contacts: contacts
            case .dial: dial
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { navigation }
        .alert("Phone Call Could Not Be Opened", isPresented: $showDialError) {
            Button("OK", role: .cancel) {}
        }
    }

    private var navigation: some View {
        GlassEffectContainer {
            HStack(spacing: 4) {
                ForEach(Page.allCases, id: \.self) { target in
                    Button {
                        select(target)
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: target.icon).font(.body.weight(.semibold))
                            Text(target.title).font(.caption2.weight(.medium))
                        }
                        .foregroundStyle(page == target ? Color.accentColor : Color.primary)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(page == target ? Color.accentColor.opacity(0.13) : Color.clear,
                                    in: .rect(cornerRadius: 17))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(page == target ? .isSelected : [])
                }
            }
            .padding(5)
            .glassEffect(.regular, in: .rect(cornerRadius: 23))
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 5)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func select(_ target: Page) {
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) { page = target }
    }

    private var chats: some View {
        List {
            Section {
                Button("Start a Conversation", systemImage: "square.and.pencil", action: newChat)
            }
            Section("Direct Conversations") {
                ForEach(directRooms) { room in
                    HStack {
                        Button { openConversation(room.id) } label: {
                            Label(room.name, systemImage: "bubble.left")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.borderless)
                        Button("Voice Call", systemImage: "phone") { call(room) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .disabled(callManager.isBusy)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private var directRooms: [RoomSummary] {
        service.rooms.filter { $0.isOneToOne && !$0.isInvited }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var recents: some View {
        let recent = service.userId().map { CallRecents.shared.latest(account: $0) } ?? []
        return List {
            if callManager.internalRTC.isBusy {
                Section {
                    Button("Nearby Call in Progress", systemImage: "waveform") { select(.dial) }
                }
            }
            if recent.isEmpty {
                ContentUnavailableView("No Recent Metrix Calls", systemImage: "clock.arrow.circlepath")
            }
            ForEach(recent) { entry in
                HStack(spacing: 12) {
                    Image(systemName: entry.incoming ? "arrow.down.left" : "arrow.up.right")
                        .foregroundStyle(entry.connected ? Color.secondary : Color.orange)
                        .frame(width: 24)
                        .accessibilityLabel(entry.incoming ? "Incoming" : "Outgoing")
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.title).font(.body.weight(.medium))
                        HStack(spacing: 5) {
                            Text(entry.connected ? (entry.incoming ? "Incoming" : "Outgoing") : "Not Connected")
                            Text(entry.date, format: .dateTime.month().day().hour().minute())
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if let roomID = entry.roomID, let room = service.rooms.first(where: { $0.id == roomID && !$0.isInvited }) {
                        Button("Message", systemImage: "bubble.left") { openConversation(room.id) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                        Button("Call Again", systemImage: "phone.arrow.up.right") { call(room) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .disabled(callManager.isBusy)
                    } else if entry.roomID == nil {
                        Button("New Nearby Call", systemImage: "waveform") { select(.dial) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private struct DialContact: Identifiable {
        let id: String
        let name: String
        let numbers: [String]
    }

    private var contacts: some View {
        let directory = ContactsDirectory.shared
        let enabled = directory.enabled && directory.isAuthorized && directory.linkFields.contains(.phoneNumbers)
        let people = enabled ? dialContacts : []
        return List {
            if people.isEmpty {
                ContentUnavailableView("No Linked Contacts", systemImage: "person.crop.rectangle",
                                       description: Text("Enable Contacts and Phone Numbers in Metrix Settings."))
            } else {
                TextField("Find a Contact", text: $search)
                ForEach(people.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { person in
                    HStack {
                        Label(person.name, systemImage: "person.crop.circle")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Menu("Choose Number", systemImage: "phone") {
                            ForEach(person.numbers, id: \.self) { phone in
                                Button(phone) {
                                    number = phone
                                    select(.dial)
                                }
                            }
                        }
                        .labelStyle(.iconOnly)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .task(id: enabled ? directory.revision : nil) {
            dialContacts = enabled ? directory.people().compactMap { person in
                let numbers = Set(directory.phoneNumbers(for: person.id).compactMap(normalizedNumber)).sorted()
                return numbers.isEmpty ? nil : DialContact(id: person.id, name: person.name, numbers: numbers)
            } : []
        }
    }

    private var dial: some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Phone Dial").font(.headline)
                    HStack {
                        Text(number.isEmpty ? "Enter a number" : number)
                            .font(.title2.monospacedDigit())
                            .foregroundStyle(number.isEmpty ? .secondary : .primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                            .accessibilityIdentifier("calls.dial.number")
                        Spacer()
                        Button("Delete Digit", systemImage: "delete.left") {
                            if !number.isEmpty { number.removeLast() }
                        }
                        .labelStyle(.iconOnly)
                        .disabled(number.isEmpty)
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                        ForEach(["1", "2", "3", "4", "5", "6", "7", "8", "9", "+", "0"], id: \.self) { digit in
                            Button {
                                if digit == "+" && !number.isEmpty { return }
                                if number.filter(\.isNumber).count < 15 { number += digit }
                            } label: {
                                Text(digit).font(.title3.monospacedDigit())
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(.fill.tertiary, in: .rect(cornerRadius: 11))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Button("Call in Phone", systemImage: "phone.arrow.up.right") {
                        guard let url = URL(string: "tel:" + number) else { return }
                        openURL(url) { if !$0 { showDialError = true } }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!(3...15).contains(number.filter(\.isNumber).count) || callManager.isBusy)
                }
                .padding(14)
                .background(.fill.quaternary, in: .rect(cornerRadius: 20))

                nearby
                    .padding(14)
                    .background(.fill.quaternary, in: .rect(cornerRadius: 20))
            }
            .padding(16)
        }
    }

    private var nearby: some View {
        let rtc = callManager.internalRTC
        return VStack(alignment: .leading, spacing: 10) {
            Label("Nearby Voice", systemImage: "waveform").font(.headline)
            if rtc.isBusy {
                Text(rtc.status).font(.subheadline).foregroundStyle(.secondary)
                if !rtc.code.isEmpty {
                    Text(rtc.code).monospaced().textSelection(.enabled).privacySensitive()
                    ShareLink(item: rtc.code) { Label("Share Pairing Code", systemImage: "square.and.arrow.up") }
                }
                if rtc.awaitingAnswer {
                    Button("Answer", systemImage: "phone.fill") { CallCenter.shared.answerNearby() }
                        .buttonStyle(.borderedProminent)
                }
                if rtc.connected {
                    Button(rtc.muted ? "Unmute" : "Mute", systemImage: rtc.muted ? "mic.slash" : "mic") {
                        rtc.setMuted(!rtc.muted)
                    }
                }
                Button("End Nearby Call", systemImage: "phone.down.fill", role: .destructive) { rtc.stop() }
            } else {
                Text("Call another Metrix device on the same local network using a one-time code.")
                    .font(.caption).foregroundStyle(.secondary)
                if rtc.status != "Ready" { Text(rtc.status).font(.caption).foregroundStyle(.secondary) }
                Button("Create Pairing Code", systemImage: "waveform") { beginNearby(nil) }
                    .disabled(callManager.isBusy || enrolling)
                SecureField("Enter Pairing Code", text: $inviteCode)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                Button("Join Nearby Call", systemImage: "phone") {
                    let code = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
                    inviteCode = ""
                    beginNearby(code)
                }
                .disabled(inviteCode.isEmpty || callManager.isBusy || enrolling)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func beginNearby(_ code: String?) {
        guard !callManager.isBusy, !enrolling else { return }
        enrolling = true
        Task {
            defer { enrolling = false }
            await callManager.internalRTC.begin(joining: code, manager: callManager)
        }
    }

    private func call(_ room: RoomSummary) {
        guard !callManager.isBusy else { return }
        Task {
            await callManager.join(roomId: room.id, video: false, rings: !room.hasRoomCall,
                                   matrixService: service, errorReporter: errors)
        }
    }

    private func normalizedNumber(_ input: String) -> String? {
        var link = PeerContactLinks()
        link.phone = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = link.dialNumber
        guard number.allSatisfy(\.isASCII), (3...15).contains(number.filter(\.isNumber).count) else { return nil }
        return number
    }
}
