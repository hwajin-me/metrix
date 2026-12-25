import SwiftUI
import RelayInterface
import RelayKit
#if os(iOS)
import SafariServices
#endif

struct ChatTypography: View {
    @AppStorage("chat.tracking") var tracking = 0.0
    @AppStorage("chat.leading") var leading = 0.0
    var body: some View {
        Section("Message Spacing") {
            Text("Here’s a preview.\n메시지 간격을 조절해 보세요.")
                .tracking(tracking).lineSpacing(leading)
                .padding(12).background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
            LabeledContent("Letter Spacing", value: "\(tracking.formatted()) pt")
            Slider(value: $tracking, in: -0.5...3, step: 0.25).accessibilityLabel("Letter Spacing")
            LabeledContent("Extra Line Height", value: "\(leading.formatted()) pt")
            Slider(value: $leading, in: 0...14, step: 1).accessibilityLabel("Extra Line Height")
            Button("Use System Spacing") { tracking = 0; leading = 0 }
        }
        .onChange(of: tracking) { NotificationCenter.default.post(name: MessageTextScale.didChangeNotification, object: nil) }
        .onChange(of: leading) { NotificationCenter.default.post(name: MessageTextScale.didChangeNotification, object: nil) }
    }

    static func styled(_ input: NSAttributedString, tracking: Double, leading: Double) -> NSAttributedString {
        guard tracking != 0 || leading != 0 else { return input }
        let copy = NSMutableAttributedString(attributedString: input)
        let all = NSRange(location: 0, length: input.length)
        if tracking != 0 { copy.addAttribute(.kern, value: tracking, range: all) }
        if leading != 0 {
            input.enumerateAttribute(.paragraphStyle, in: all) { value, range, _ in
                let style = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                style.lineSpacing += leading
                copy.addAttribute(.paragraphStyle, value: style, range: range)
            }
        }
        return copy
    }
}

struct SpaceLinkRule: Codable, Identifiable, Equatable {
    var id = UUID()
    let space: String
    let domain: String
    let preferApp: Bool
    static func key(_ owner: String) -> String { "bridge.links." + owner }
    static func load(_ owner: String) -> [Self] {
        guard let data = UserDefaults.standard.data(forKey: key(owner)) else { return [] }
        return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }
    static func normalize(_ input: String) -> String? {
        let host = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard host.count <= 253, host.contains("."), host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
            (1...63).contains($0.count) && $0.first != "-" && $0.last != "-" &&
            $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }) else { return nil }
        return host
    }
    static func match(_ url: URL, spaces: Set<String>, rules: [Self]) -> Self? {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.port == nil,
              let host = url.host()?.lowercased() else { return nil }
        let matches = rules.filter { spaces.contains($0.space) && (host == $0.domain || host.hasSuffix("." + $0.domain)) }
        guard let best = matches.max(by: { $0.domain.count < $1.domain.count }),
              !matches.contains(where: { $0.domain == best.domain && $0.preferApp != best.preferApp }) else { return nil }
        return best
    }
    func open(_ url: URL) {
        #if os(iOS)
        if preferApp {
            UIApplication.shared.open(url, options: [.universalLinksOnly: true]) { success in
                if !success { Self.browse(url) }
            }
        } else { Self.browse(url) }
        #else
        let config = NSWorkspace.OpenConfiguration()
        config.requiresUniversalLinks = preferApp
        let fallback = { @MainActor in
            if let example = URL(string: "https://example.org"), let browser = NSWorkspace.shared.urlForApplication(toOpen: example) {
                NSWorkspace.shared.open([url], withApplicationAt: browser, configuration: .init())
            } else { NSWorkspace.shared.open(url) }
        }
        if preferApp {
            NSWorkspace.shared.open(url, configuration: config) { application, error in
                if application == nil || error != nil { Task { @MainActor in fallback() } }
            }
        } else { fallback() }
        #endif
    }
    #if os(iOS)
    private static func browse(_ url: URL) {
        guard let presenter = UIApplication.shared.topViewController else { UIApplication.shared.open(url); return }
        presenter.present(SFSafariViewController(url: url), animated: true)
    }
    #endif
}

struct SpaceLinkSettings: View {
    @Environment(\.matrixService) private var service
    @State private var rules: [SpaceLinkRule] = []
    @State private var editing: UUID?
    @State private var space = ""
    @State private var domain = ""
    @State private var app = true
    @State private var owner = ""
    var body: some View {
        Form {
            Section {
                Picker("Space", selection: $space) {
                    Text("Choose a Space").tag("")
                    ForEach(service.spaces) { Text($0.name).tag($0.id) }
                }
                TextField("Domain, e.g. instagram.com", text: $domain)
                    .autocorrectionDisabled()
                Picker("Open with", selection: $app) {
                    Text("Associated App").tag(true)
                    Text("Browser").tag(false)
                }
                Button(editing == nil ? "Save Rule" : "Update Rule") {
                    guard let host = SpaceLinkRule.normalize(domain) else { return }
                    rules.removeAll { $0.id == editing || ($0.domain == host && $0.space == space) }
                    editing = nil
                    rules.append(SpaceLinkRule(space: space, domain: host, preferApp: app))
                    save()
                    domain = ""
                }.disabled(space.isEmpty || SpaceLinkRule.normalize(domain) == nil || owner != service.userId())
                if editing != nil { Button("Cancel Edit") { editing = nil; domain = ""; space = "" } }
            } footer: {
                Text("Applies to HTTPS links in messages, including subdomains. If the associated app is unavailable the browser opens. The most specific domain wins.")
            }
            Section("Saved Rules") {
                ForEach(rules) { rule in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(rule.domain).font(.headline)
                            Text(service.spaces.first { $0.id == rule.space }?.name ?? rule.space)
                            Text(rule.preferApp ? "Associated App" : "Browser").foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Edit", systemImage: "pencil") { editing = rule.id; domain = rule.domain; app = rule.preferApp; space = rule.space }
                        Button("Remove", systemImage: "trash", role: .destructive) { if editing == rule.id { editing = nil; domain = "" }; rules.removeAll { $0.id == rule.id }; save() }
                    }.buttonStyle(.borderless).labelStyle(.iconOnly)
                }
            }
        }
        .formStyle(.grouped).navigationTitle("Space Links")
        .task(id: service.userId()) {
            owner = service.userId() ?? ""; space = ""; domain = ""; editing = nil
            rules = owner.isEmpty ? [] : SpaceLinkRule.load(owner)
        }
    }
    private func save() {
        guard !owner.isEmpty, owner == service.userId() else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(rules), forKey: SpaceLinkRule.key(owner))
    }
}

struct RevisionControls: View {
    let account: String
    @AppStorage private var enabled: Bool
    @AppStorage private var days: Int
    @AppStorage private var saved: Bool
    @AppStorage private var failed: Bool
    @State private var confirm = false
    init(account: String) {
        self.account = account
        let key = MessageRevisions.key(account)
        _enabled = AppStorage(wrappedValue: false, key)
        _days = AppStorage(wrappedValue: 30, key + ".days")
        _saved = AppStorage(wrappedValue: false, key + ".saved")
        _failed = AppStorage(wrappedValue: false, key + ".failed")
    }
    var body: some View {
        Section {
            Toggle("Keep Edit and Deletion History", isOn: $enabled)
                .onChange(of: enabled) { _, on in
                    if on {
                        saved = true
                        UserDefaults.standard.set(days, forKey: MessageRevisions.key(account) + ".days")
                    }
                }
            if enabled || saved {
                Toggle("Keep Forever", isOn: Binding(get: { days == 0 }, set: { days = $0 ? 0 : 30 }))
                if days > 0 {
                    Stepper("Keep for \(days) days", value: $days, in: 1...3650)
                }
                Button("Erase Local History", role: .destructive) { confirm = true }
                    .confirmationDialog("Erase all saved versions for this account?", isPresented: $confirm) {
                        Button("Erase History", role: .destructive) {
                            Task {
                                do {
                                    try await MessageRevisions.shared.maintain(account: account, erase: true)
                                    saved = enabled
                                    failed = false
                                } catch { failed = true }
                            }
                        }
                    }
                if failed { Text("History could not be saved or updated. Check available storage.").foregroundStyle(.red) }
            }
        } header: { Text("Local Message History") } footer: {
            Text("Saves readable text from your messages and other people’s messages on this device, including encrypted conversations. Only versions received while recording are available. Turning this off stops new recording. Logging out erases it. Hold a message to view its history.")
        }
        .onChange(of: days) { _, _ in
            Task {
                do { try await MessageRevisions.shared.maintain(account: account) } catch { failed = true }
            }
        }
    }
}

struct RevisionSheet: View {
    let account: String
    let room: String
    let event: String
    @State private var rows: [MessageRevisions.Version]?
    @State private var failed = false
    var body: some View {
        SheetStack(title: "Message History") {
            if failed { Text("History could not be opened.") }
            else if let rows {
                if rows.isEmpty {
                    ContentUnavailableView("No Recorded Versions", systemImage: "clock")
                } else {
                    List(rows) { row in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(row.state == 2 ? "Deleted" : row.state == 1 ? "Edited" : "Original").font(.headline)
                            Text(row.date.formatted()).font(.caption).foregroundStyle(.secondary)
                            if row.state != 2 { Text(verbatim: row.body).textSelection(.enabled) }
                        }
                    }
                }
            } else { ProgressView() }
        }.sheetFrame(width: 480, height: 460)
        .task {
            do { rows = try await MessageRevisions.shared.load(account: account, room: room, event: event) }
            catch { failed = true }
        }
    }
}
