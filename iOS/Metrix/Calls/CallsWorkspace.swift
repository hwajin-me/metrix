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

    func remove(id: UUID, account: String) {
        let updated = latest(account: account).filter { $0.id != id }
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
    let returnToChatList: () -> Void
    @Environment(\.matrixService) private var service
    @Environment(\.callManager) private var callManager
    @Environment(\.errorReporter) private var errors
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page = Page.recent
    @State private var recentFilter = RecentFilter.all
    @State private var search = ""
    @State private var dialContacts: [DialContact] = []
    @State private var number = ""
    @State private var inviteCode = ""
    @State private var enrolling = false
    @State private var showDialError = false

    private enum Page: Hashable {
        case chats, recent, contacts, dial
    }

    private enum RecentFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case missed = "Missed"
        var id: Self { self }
    }

    private var tabSelection: Binding<Page> {
        Binding(
            get: { page },
            set: { target in
                if target == .chats {
                    returnToChatList()
                } else {
                    page = target
                }
            }
        )
    }

    var body: some View {
        TabView(selection: tabSelection) {
            Tab("New Chat", systemImage: "bubble.left", value: Page.chats) {
                NavigationStack {
                    ContentUnavailableView {
                        Label("Messages", systemImage: "bubble.left.and.bubble.right")
                    } actions: {
                        Button("Return to Messages", action: returnToChatList)
                    }
                    .navigationTitle("Calls")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { callsToolbar }
                    .onAppear { returnToChatList() }
                }
            }
            Tab("Recent", systemImage: "clock.arrow.circlepath", value: Page.recent) {
                NavigationStack {
                    recents
                        .navigationTitle("Calls")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { callsToolbar }
                }
            }
            Tab("Contacts", systemImage: "person.crop.rectangle", value: Page.contacts) {
                NavigationStack {
                    contacts
                        .navigationTitle("Calls")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { callsToolbar }
                }
            }
            Tab("Dial", systemImage: "circle.grid.3x3", value: Page.dial) {
                NavigationStack {
                    dial
                        .navigationTitle("Calls")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { callsToolbar }
                }
            }
        }
        .callPresentation(callManager)
        .alert("Phone Call Could Not Be Opened", isPresented: $showDialError) {
            Button("OK", role: .cancel) {}
        }
    }

    @ToolbarContentBuilder
    private var callsToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button("Messages", systemImage: "bubble.left.and.bubble.right", action: returnToChatList)
                .accessibilityIdentifier("calls.close")
        }
    }

    private func select(_ target: Page) {
        if target == .chats {
            returnToChatList()
        } else {
            page = target
        }
    }

    private var recents: some View {
        let account = service.userId()
        let recent = account.map { CallRecents.shared.latest(account: $0) } ?? []
        let shown = recentFilter == .missed ? recent.filter { $0.incoming && !$0.connected } : recent
        return List {
            if callManager.internalRTC.isBusy {
                Section {
                    Button("Nearby Call in Progress", systemImage: "waveform") { select(.dial) }
                }
            }
            if !recent.isEmpty {
                Section {
                    Picker("Filter", selection: $recentFilter) {
                        ForEach(RecentFilter.allCases) { filter in
                            Text(filter.rawValue).tag(filter)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                }
            }
            if recent.isEmpty {
                ContentUnavailableView("No Recent Metrix Calls", systemImage: "clock.arrow.circlepath")
            } else if shown.isEmpty {
                ContentUnavailableView("No Missed Calls", systemImage: "phone.down")
            } else {
                Section {
                    ForEach(shown) { entry in
                        recentRow(entry, account: account)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: recentFilter)
    }

    @ViewBuilder
    private func recentRow(_ entry: CallRecent, account: String?) -> some View {
        let room = entry.roomID.flatMap { id in service.rooms.first(where: { $0.id == id && !$0.isInvited }) }
        HStack(spacing: UIArea.calls.gap(12)) {
            Image(systemName: entry.incoming ? "arrow.down.left" : "arrow.up.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(entry.connected ? Color.accentColor : Color.orange)
                .frame(width: 32, height: 32)
                .background(
                    (entry.connected ? Color.accentColor : Color.orange).opacity(0.14),
                    in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
                )
                .accessibilityLabel(entry.incoming ? "Incoming" : "Outgoing")
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(!entry.connected && entry.incoming ? Color.orange : Color.primary)
                HStack(spacing: 5) {
                    Text(entry.connected ? (entry.incoming ? "Incoming" : "Outgoing") : "Not Connected")
                    Text("·")
                    Text(entry.date, format: .dateTime.month().day().hour().minute())
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let room {
                Button("Message", systemImage: "bubble.left") { openConversation(room.id) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                Button("Call Again", systemImage: "phone.arrow.up.right") { call(room) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .disabled(callManager.isBusy)
            } else if entry.roomID == nil {
                Button("New Nearby Call", systemImage: "waveform") { select(.dial) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if let account {
                Button("Delete", systemImage: "trash", role: .destructive) {
                    CallRecents.shared.remove(id: entry.id, account: account)
                }
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if let room {
                Button("Call", systemImage: "phone") { call(room) }
                    .tint(.green)
                    .disabled(callManager.isBusy)
                Button("Message", systemImage: "bubble.left") { openConversation(room.id) }
                    .tint(.accentColor)
            }
        }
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
        let filtered = people.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
        return List {
            if people.isEmpty {
                ContentUnavailableView("No Linked Contacts", systemImage: "person.crop.rectangle",
                                       description: Text("Enable Contacts and Phone Numbers in Metrix Settings."))
            } else if filtered.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                ForEach(filtered) { person in
                    contactRow(person)
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $search, prompt: "Find a Contact")
        .task(id: enabled ? directory.revision : nil) {
            dialContacts = enabled ? directory.people().compactMap { person in
                let numbers = Set(directory.phoneNumbers(for: person.id).compactMap(normalizedNumber)).sorted()
                return numbers.isEmpty ? nil : DialContact(id: person.id, name: person.name, numbers: numbers)
            } : []
        }
    }

    private func contactRow(_ person: DialContact) -> some View {
        HStack(spacing: UIArea.calls.gap(12)) {
            AvatarView(name: person.name, mxcURL: nil, size: UIArea.list.size(34))
            VStack(alignment: .leading, spacing: 2) {
                Text(person.name).font(.body.weight(.medium))
                Text(person.numbers.count == 1 ? person.numbers[0] : "\(person.numbers.count) numbers")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Menu("Choose Number", systemImage: "phone") {
                ForEach(person.numbers, id: \.self) { phone in
                    Menu(phone) {
                        Button("Open in Dial", systemImage: "circle.grid.3x3") {
                            number = phone
                            select(.dial)
                        }
                        Button("Call in Phone", systemImage: "phone.arrow.up.right") {
                            dialPhone(phone)
                        }
                        .disabled(callManager.isBusy)
                    }
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
        }
    }

    private var dial: some View {
        ScrollView {
            VStack(spacing: UIArea.calls.gap(16)) {
                dialPad
                nearby
                    .padding(UIArea.calls.gap(16))
                    .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: Radius.extraLarge, style: .continuous))
            }
            .padding(UIArea.calls.gap(16))
        }
    }

    private var dialPad: some View {
        VStack(alignment: .leading, spacing: UIArea.calls.gap(14)) {
            Text("Phone Dial").font(.headline)
            HStack {
                Text(number.isEmpty ? "Enter a number" : number)
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(number.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: number)
                    .accessibilityIdentifier("calls.dial.number")
                Spacer()
            }
            .frame(minHeight: 36)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: UIArea.calls.gap(10)), count: 3),
                      spacing: UIArea.calls.gap(10)) {
                ForEach(["1", "2", "3", "4", "5", "6", "7", "8", "9", "+", "0"], id: \.self) { digit in
                    Button {
                        appendDigit(digit)
                    } label: {
                        Text(digit)
                            .font(.title3.weight(.medium).monospacedDigit())
                            .frame(maxWidth: .infinity, minHeight: 50)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.roundedRectangle(radius: Radius.large))
                    .accessibilityLabel(digit)
                }
                Button {
                    if !number.isEmpty { number.removeLast() }
                } label: {
                    Image(systemName: "delete.left")
                        .font(.title3)
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.roundedRectangle(radius: Radius.large))
                .accessibilityLabel("Delete Digit")
                .disabled(number.isEmpty)
            }
            .sensoryFeedback(.impact(weight: .light), trigger: number)
            Button("Call in Phone", systemImage: "phone.arrow.up.right") {
                dialPhone(number)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .frame(maxWidth: .infinity)
            .disabled(!(3...15).contains(number.filter(\.isNumber).count) || callManager.isBusy)
        }
        .padding(UIArea.calls.gap(16))
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: Radius.extraLarge, style: .continuous))
    }

    private func appendDigit(_ digit: String) {
        if digit == "+" && !number.isEmpty { return }
        if number.filter(\.isNumber).count < 15 { number += digit }
    }

    private func dialPhone(_ value: String) {
        guard let url = URL(string: "tel:" + value) else { return }
        openURL(url) { if !$0 { showDialError = true } }
    }

    private var nearby: some View {
        let rtc = callManager.internalRTC
        return VStack(alignment: .leading, spacing: UIArea.calls.gap(10)) {
            Label("Nearby Voice", systemImage: "waveform").font(.headline)
            if rtc.isBusy {
                Text(rtc.status).font(.subheadline).foregroundStyle(.secondary)
                if !rtc.code.isEmpty {
                    Text(rtc.code).monospaced().textSelection(.enabled).privacySensitive()
                    ShareLink(item: rtc.code) { Label("Share Pairing Code", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.glass)
                }
                if rtc.awaitingAnswer {
                    Button("Answer", systemImage: "phone.fill") { CallCenter.shared.answerNearby() }
                        .buttonStyle(.glassProminent)
                }
                if rtc.connected {
                    Button(rtc.muted ? "Unmute" : "Mute", systemImage: rtc.muted ? "mic.slash" : "mic") {
                        rtc.setMuted(!rtc.muted)
                    }
                    .buttonStyle(.glass)
                }
                Button("End Nearby Call", systemImage: "phone.down.fill", role: .destructive) { rtc.stop() }
                    .buttonStyle(.glass)
            } else {
                Text("Call another Metrix device on the same local network using a one-time code.")
                    .font(.caption).foregroundStyle(.secondary)
                if rtc.status != "Ready" { Text(rtc.status).font(.caption).foregroundStyle(.secondary) }
                Button("Create Pairing Code", systemImage: "waveform") { beginNearby(nil) }
                    .buttonStyle(.glass)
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
                .buttonStyle(.glassProminent)
                .disabled(inviteCode.isEmpty || callManager.isBusy || enrolling)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: rtc.isBusy)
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
