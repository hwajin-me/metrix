import RelayInterface
import RelayKit
import SwiftUI

/// The General page: whether the server and the bridges behind the
/// conversations work.
struct SettingsGeneralTab: View {
    @Environment(\.matrixService) private var matrixService
    private let model = ServerStatusModel.shared

    var body: some View {
        Form {
            ServerStatusSection(model: model)
            BridgeStatusSection(model: model)
        }
        .formStyle(.grouped)
        .task(id: matrixService.userId()) { await model.refresh(matrixService, ifOlderThan: 60) }
        #if os(iOS)
        .refreshable { await model.refresh(matrixService) }
        #endif
    }
}

@MainActor @Observable
final class ServerStatusModel {
    private(set) var status: ServerStatus?
    private(set) var bridges: [BridgeInfo] = []
    private(set) var problem: String?
    private(set) var isChecking = false
    private(set) var isFindingBridges = false
    /// The bridges whose bot was asked, and what came of it.
    private(set) var asked: [String: Answer] = [:]

    enum Answer: Equatable { case waiting, answered(String), silent, failed(String) }

    static let shared = ServerStatusModel()
    /// Whose answers these are.
    @ObservationIgnored private var account: String?
    @ObservationIgnored private var generation = UUID()

    func refresh(_ service: any MatrixServiceProtocol, ifOlderThan age: TimeInterval = 0) async {
        let user = service.userId()
        if account != user {
            generation = UUID()
            isChecking = false
            isFindingBridges = false
            account = user
            (status, bridges, problem, asked) = (nil, [], nil, [:])
        }
        guard !isChecking, !isFindingBridges else { return }
        if age > 0, let status, Date.now.timeIntervalSince(status.checkedAt) < age { return }
        guard let service = service as? MatrixService else {
            // The demo has no server to ask.
            status = ServerStatus(latency: .milliseconds(42), newestVersion: "v1.15", software: "Demo", session: .valid)
            bridges = ServerStatusModel.sample
            return
        }
        let run = generation
        isChecking = true
        problem = nil
        do {
            let response = try await service.serverStatus()
            guard generation == run else { return }
            status = response
        } catch {
            guard generation == run else { return }
            status = nil
            problem = error.localizedDescription
        }
        isChecking = false
        guard !Task.isCancelled, service.userId() == user else { status = nil; return }
        guard status?.session == .valid else { bridges = []; return }
        isFindingBridges = true
        let found = await service.bridges()
        guard generation == run else { return }
        isFindingBridges = false
        // The page was closed meanwhile, or the account changed: not all of it.
        guard !Task.isCancelled, service.userId() == account else { status = nil; return }
        bridges = found
        asked = [:]
    }

    /// Sends the bot a command and waits for its answer: the one sure sign
    /// that a bridge runs.
    func ask(_ bridge: BridgeInfo, _ command: String, service: any MatrixServiceProtocol) async {
        guard let roomID = bridge.botRoomID, let owner = service.userId(), owner == account,
              bridges.contains(bridge), asked[bridge.id] != .waiting else { return }
        let run = generation
        guard let service = service as? MatrixService else { asked[bridge.id] = .answered("Connected"); return }
        asked[bridge.id] = .waiting
        let before = service.rooms.first { $0.id == roomID }?.lastMessageTimestamp ?? .distantPast
        guard service.rooms.contains(where: { $0.id == roomID && $0.directUserId == bridge.botID && $0.membership == .joined }) else {
            asked[bridge.id] = .failed(String(localized: "Check the bot conversation again."))
            return
        }
        let result = await service.sendTextNow(roomId: roomID, text: command, expectedOwner: owner)
        guard generation == run, service.userId() == owner else { return }
        switch result {
        case .failed(let why): asked[bridge.id] = .failed(why); return
        case .queued: asked[bridge.id] = .failed(String(localized: "Waiting for a connection")); return
        case .sent: break
        }
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(500))
            guard generation == run, service.userId() == owner, !Task.isCancelled else { return }
            if let room = service.rooms.first(where: { $0.id == roomID }), room.lastSenderId == bridge.botID,
               let date = room.lastMessageTimestamp, date > before {
                asked[bridge.id] = .answered(room.lastMessage.map { String($0.characters.prefix(200)) } ?? "")
                return
            }
        }
        asked[bridge.id] = .silent
    }

    private static let sample = [
        BridgeInfo(id: "whatsapp", name: "WhatsApp", botID: "@whatsappbot:example.org", botExists: true, conversations: 12,
                   lastReceived: .now.addingTimeInterval(-180), botRoomID: "demo", botMessage: nil, botMessageAt: nil),
        BridgeInfo(id: "telegram", name: "Telegram", botID: "@telegrambot:example.org", botExists: true, conversations: 5,
                   lastReceived: .now.addingTimeInterval(-90_000 * 4)),
    ]
}

private struct StatusValue: View {
    let title: String
    let symbol: String
    let tint: Color

    var body: some View {
        // The color is on the symbol: colored text is hard to read.
        HStack(spacing: UIArea.pages.gap(6)) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(title)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ServerStatusSection: View {
    let model: ServerStatusModel
    @Environment(\.matrixService) private var matrixService

    var body: some View {
        Section {
            LabeledContent("Status") {
                if model.isChecking, model.status == nil {
                    ProgressView().controlSize(.small)
                } else if model.status != nil {
                    StatusValue(title: String(localized: "Online"), symbol: "checkmark.circle.fill", tint: .green)
                } else {
                    StatusValue(title: String(localized: "Not Reachable"), symbol: "exclamationmark.triangle.fill", tint: .orange)
                }
            }
            if let server = matrixService.homeserverAddress() { LabeledContent("Server", value: server) }
            if let status = model.status {
                LabeledContent("Response Time", value: status.latency.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow)))
                LabeledContent("Session") {
                    switch status.session {
                    case .valid: StatusValue(title: String(localized: "Signed In"), symbol: "checkmark.circle.fill", tint: .green)
                    case .expired: StatusValue(title: String(localized: "Expired"), symbol: "person.crop.circle.badge.exclamationmark", tint: .orange)
                    case .signedOut: Text("Signed Out")
                    case .unknown: Text("Unknown")
                    }
                }
                if status.session == .expired { SignInAgainButton() }
                if let software = status.software, !software.isEmpty { LabeledContent("Software", value: software) }
                if let version = status.newestVersion { LabeledContent("Matrix Version", value: version) }
            }
            if let problem = model.problem { Text(problem).font(.caption).foregroundStyle(.secondary) }
            Button(model.isChecking ? "Checking\u{2026}" : "Check Now", systemImage: "arrow.clockwise") {
                Task { await model.refresh(matrixService) }
            }
            .disabled(model.isChecking || model.isFindingBridges)
            .accessibilityIdentifier("server.check")
        } header: {
            Text("Matrix Server")
        } footer: {
            if let date = model.status?.checkedAt { Text("Checked at \(date.formatted(date: .omitted, time: .standard)).") }
        }
    }
}

struct BridgeStatusSection: View {
    let model: ServerStatusModel
    @Environment(\.matrixService) private var matrixService

    var body: some View {
        if model.isFindingBridges || !model.bridges.isEmpty || model.status?.session == .valid {
            Section {
                if model.isFindingBridges, model.bridges.isEmpty {
                    HStack { Text("Looking for bridges\u{2026}").foregroundStyle(.secondary); Spacer(); ProgressView().controlSize(.small) }
                } else if model.bridges.isEmpty {
                    Text("No bridges found on the server or in your conversations.").foregroundStyle(.secondary)
                }
                ForEach(model.bridges) { BridgeRow(bridge: $0, model: model) }
            } header: {
                Text("Bridges")
            } footer: {
                Text("Message alerts apply to confirmed Matrix rooms without a custom level. New rooms found on this device follow the same rule. Push Rules can further limit delivery.")
                Text("Active means a message arrived in the last day. Asking a bot sends a command in your chat. A reply confirms only that the bot responded.")
            }
        }
    }
}

private struct BridgeRow: View {
    let bridge: BridgeInfo
    let model: ServerStatusModel
    @Environment(\.matrixService) private var matrixService
    private let defaults = BridgeNotificationDefaults.shared
    @State private var demoLevel = BridgeNotificationDefaults.Level.inherit

    private var level: Binding<BridgeNotificationDefaults.Level> {
        guard let service = matrixService as? MatrixService else { return $demoLevel }
        return Binding(
            get: { defaults.level(bridge, owner: service.userId()) },
            set: { defaults.set($0, bridge: bridge, service: service) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: UIArea.pages.gap(4)) {
            HStack {
                Text(bridge.name).fontWeight(.medium)
                Spacer()
                state
                if bridge.botRoomID != nil {
                    Menu("Ask the Bot", systemImage: "ellipsis.circle") {
                        Section("Ask the Bot") {
                            // Which one a bridge knows depends on its age.
                            ForEach(["ping", "list-logins", "help"], id: \.self) { command in
                                Button { Task { await model.ask(bridge, command, service: matrixService) } } label: {
                                    Text(verbatim: "\u{201C}\(command)\u{201D}")
                                }
                            }
                        }
                    }
                    .labelStyle(.iconOnly).menuIndicator(.hidden).fixedSize()
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44)
                    #endif
                    .disabled(model.asked[bridge.id] == .waiting)
                }
            }
            Group {
                if bridge.conversations == 0 { Text("Available on this server") }
                else { Text("\(bridge.conversations) conversations") }
                if let date = bridge.lastReceived { Text("Last received \(date.formatted(.relative(presentation: .named)))") }
                if let bot = bridge.botID { Text(bot).lineLimit(1).truncationMode(.middle) }
                switch model.asked[bridge.id] {
                case .waiting: Text("Waiting for the bot\u{2026}")
                case .answered(let text): Text("Bot: \(text)").lineLimit(4)
                case .silent: Text("The bot did not answer within 20 seconds.")
                case .failed(let why): Text("Not sent: \(why)")
                case nil:
                    if let text = bridge.botMessage, let date = bridge.botMessageAt {
                        Text("Bot, \(date.formatted(.relative(presentation: .named))): \(text)").lineLimit(3)
                    }
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            if bridge.botID != nil {
                Picker("Message alerts", selection: level) {
                    ForEach(BridgeNotificationDefaults.Level.allCases, id: \.self) { level in
                        Text(level.label).tag(level)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityLabel("Default notifications for \(bridge.name)")
                .accessibilityIdentifier("bridge.notifications." + bridge.id)
                if matrixService is MatrixService, defaults.busy.contains(bridge.id) {
                    ProgressView("Updating conversations…").controlSize(.small)
                } else if let service = matrixService as? MatrixService, defaults.failed.contains(bridge.id) {
                    Button("Some updates failed. Retry") {
                        defaults.refresh(service: service, owner: service.userId(), online: service.syncState == .running)
                    }
                }
            } else {
                Text("No bridge bot confirmed. Check again after new messages arrive.").font(.caption)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var state: some View {
        let answer = model.asked[bridge.id]
        if answer == .waiting {
            ProgressView().controlSize(.small)
        } else if case .answered = answer {
            StatusValue(title: String(localized: "Bot Replied"), symbol: "checkmark.circle.fill", tint: .green)
        } else if case .failed = answer {
            StatusValue(title: String(localized: "Check Failed"), symbol: "exclamationmark.triangle.fill", tint: .orange)
        } else if answer == .silent {
            StatusValue(title: String(localized: "No Answer"), symbol: "exclamationmark.triangle.fill", tint: .orange)
        } else if bridge.botExists == false {
            StatusValue(title: String(localized: "Bot Missing"), symbol: "exclamationmark.triangle.fill", tint: .orange)
        } else if let date = bridge.lastReceived, date.timeIntervalSinceNow > -86_400 {
            StatusValue(title: String(localized: "Active"), symbol: "checkmark.circle.fill", tint: .green)
        } else {
            StatusValue(title: String(localized: "Quiet"), symbol: "moon.zzz.fill", tint: .secondary)
        }
    }
}
