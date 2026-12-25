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
    @State private var nearbyExpanded = false

    private enum Page: Hashable {
        case chats, recent, contacts, dial
    }

    private enum RecentFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case missed = "Missed"
        var id: Self { self }
    }

    private struct KeypadKey: Identifiable {
        let digit: String
        let letters: String
        var id: String { digit }
    }

    private static let keypadKeys: [KeypadKey] = [
        .init(digit: "1", letters: ""),
        .init(digit: "2", letters: "ABC"),
        .init(digit: "3", letters: "DEF"),
        .init(digit: "4", letters: "GHI"),
        .init(digit: "5", letters: "JKL"),
        .init(digit: "6", letters: "MNO"),
        .init(digit: "7", letters: "PQRS"),
        .init(digit: "8", letters: "TUV"),
        .init(digit: "9", letters: "WXYZ"),
        .init(digit: "*", letters: ""),
        .init(digit: "0", letters: "+"),
        .init(digit: "#", letters: ""),
    ]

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
            Tab("Messages", systemImage: "bubble.left.and.bubble.right", value: Page.chats) {
                Color.clear
            }
            Tab("Recent", systemImage: "clock.arrow.circlepath", value: Page.recent) {
                NavigationStack {
                    recents
                        .navigationTitle("Calls")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            recentsFilterToolbar
                            callsToolbar
                        }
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
        .onChange(of: callManager.internalRTC.isBusy, initial: true) { _, busy in
            if busy { nearbyExpanded = true }
        }
        .alert("Phone Call Could Not Be Opened", isPresented: $showDialError) {
            Button("OK", role: .cancel) {}
        }
    }

    @ToolbarContentBuilder
    private var recentsFilterToolbar: some ToolbarContent {
        let account = service.userId()
        let hasRecents = account.map { !CallRecents.shared.latest(account: $0).isEmpty } ?? false
        if hasRecents {
            ToolbarItem(placement: .principal) {
                Picker("Filter", selection: $recentFilter) {
                    ForEach(RecentFilter.allCases) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 180)
            }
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

    private func formattedRecentDate(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDateInYesterday(date) {
            return String(localized: "Yesterday")
        }
        if let weekAgo = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: .now)),
           date >= weekAgo {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(date: .numeric, time: .omitted)
    }

    private var recents: some View {
        let account = service.userId()
        let recent = account.map { CallRecents.shared.latest(account: $0) } ?? []
        let shown = recentFilter == .missed ? recent.filter { $0.incoming && !$0.connected } : recent
        return List {
            if callManager.internalRTC.isBusy {
                Button {
                    select(.dial)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "waveform")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Color.green, in: Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Nearby Call in Progress")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(callManager.internalRTC.status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            }
            if recent.isEmpty {
                ContentUnavailableView("No Recent Metrix Calls", systemImage: "clock.arrow.circlepath")
                    .listRowSeparator(.hidden)
            } else if shown.isEmpty {
                ContentUnavailableView("No Missed Calls", systemImage: "phone.down")
                    .listRowSeparator(.hidden)
            } else {
                ForEach(shown) { entry in
                    recentRow(entry, account: account)
                }
            }
        }
        .listStyle(.plain)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: recentFilter)
    }

    @ViewBuilder
    private func recentRow(_ entry: CallRecent, account: String?) -> some View {
        let room = entry.roomID.flatMap { id in service.rooms.first(where: { $0.id == id && !$0.isInvited }) }
        let isMissed = entry.incoming && !entry.connected
        let subtitle: String = {
            if isMissed { return String(localized: "Missed") }
            if entry.roomID == nil { return String(localized: "Nearby Voice") }
            return String(localized: "Metrix Audio")
        }()
        let directionSymbol = entry.incoming ? "phone.arrow.down.left.fill" : "phone.arrow.up.right.fill"
        HStack(spacing: 12) {
            Button {
                if let room {
                    call(room)
                } else if entry.roomID == nil {
                    select(.dial)
                }
            } label: {
                HStack(spacing: 12) {
                    if let room {
                        ContactAvatarView(room: room, size: 40)
                    } else {
                        Image(systemName: entry.roomID == nil ? "waveform" : "phone.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(isMissed ? Color.red : Color.accentColor)
                            .frame(width: 40, height: 40)
                            .background((isMissed ? Color.red : Color.accentColor).opacity(0.14), in: Circle())
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.title)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(isMissed ? Color.red : Color.primary)
                            .lineLimit(1)
                        HStack(spacing: 5) {
                            Image(systemName: directionSymbol)
                                .font(.caption2)
                                .foregroundStyle(isMissed ? Color.red.opacity(0.85) : Color.secondary)
                                .accessibilityHidden(true)
                            Text(subtitle)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(formattedRecentDate(entry.date))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(room != nil && callManager.isBusy)

            if let room {
                Button("Message", systemImage: "bubble.left") { openConversation(room.id) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
            } else if entry.roomID == nil {
                Button("New Nearby Call", systemImage: "waveform") { select(.dial) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
            }
        }
        .padding(.vertical, 3)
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

    private var canDialNumber: Bool {
        (3...15).contains(number.filter(\.isNumber).count) && !callManager.isBusy
    }

    private var dial: some View {
        ScrollView {
            VStack(spacing: 24) {
                dialPad
                nearbySection
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: 380)
            .frame(maxWidth: .infinity)
        }
    }

    private var dialPad: some View {
        let keySize: CGFloat = 76
        let gridSpacing: CGFloat = 18
        let columns = Array(repeating: GridItem(.fixed(keySize), spacing: gridSpacing), count: 3)
        return VStack(spacing: 22) {
            Text(number.isEmpty ? " " : number)
                .font(.system(size: 36, weight: .regular).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.45)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 48)
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: number)
                .accessibilityIdentifier("calls.dial.number")
                .contextMenu {
                    if !number.isEmpty {
                        Button("Copy", systemImage: "doc.on.doc") {
                            PlatformActions.copy(number)
                        }
                    }
                    Button("Paste", systemImage: "doc.on.clipboard") {
                        if let raw = UIPasteboard.general.string, let cleaned = normalizedNumber(raw) {
                            number = cleaned
                        }
                    }
                    if !number.isEmpty {
                        Button("Clear", systemImage: "xmark.circle", role: .destructive) {
                            number = ""
                        }
                    }
                }

            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(Self.keypadKeys) { key in
                    Button {
                        appendDigit(key.digit)
                    } label: {
                        VStack(spacing: -2) {
                            Text(key.digit)
                                .font(.system(size: 32, weight: .regular))
                                .monospacedDigit()
                            if !key.letters.isEmpty {
                                Text(key.letters)
                                    .font(.system(size: 10, weight: .semibold))
                                    .tracking(1.6)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: keySize, height: keySize)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel(key.digit)
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.45)
                            .onEnded { _ in
                                if key.digit == "0" && number.isEmpty {
                                    appendDigit("+")
                                }
                            }
                    )
                }

                // Bottom row: empty leading spacer, circular green Call, Backspace.
                Color.clear
                    .frame(width: keySize, height: keySize)
                    .accessibilityHidden(true)

                Button {
                    dialPhone(number)
                } label: {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: keySize, height: keySize)
                        .background(
                            canDialNumber ? Color.green : Color.green.opacity(0.35),
                            in: Circle()
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Call in Phone")
                .disabled(!canDialNumber)

                Group {
                    if !number.isEmpty {
                        Button {
                            if !number.isEmpty { number.removeLast() }
                        } label: {
                            Image(systemName: "delete.left.fill")
                                .font(.system(size: 22))
                                .foregroundStyle(.secondary)
                                .frame(width: keySize, height: keySize)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete Digit")
                        .simultaneousGesture(
                            LongPressGesture(minimumDuration: 0.45)
                                .onEnded { _ in number = "" }
                        )
                    } else {
                        Color.clear
                            .frame(width: keySize, height: keySize)
                            .accessibilityHidden(true)
                    }
                }
            }
            .sensoryFeedback(.impact(weight: .light), trigger: number)
        }
        .padding(.top, 8)
    }

    private var nearbySection: some View {
        DisclosureGroup(isExpanded: $nearbyExpanded) {
            nearby
                .padding(.top, 10)
        } label: {
            Label("Nearby Voice", systemImage: "waveform")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: Radius.extraLarge, style: .continuous))
    }

    private func appendDigit(_ digit: String) {
        if digit == "+" {
            guard number.isEmpty else { return }
            number = "+"
            return
        }
        if digit == "*" || digit == "#" {
            if number.count < 20 { number += digit }
            return
        }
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
