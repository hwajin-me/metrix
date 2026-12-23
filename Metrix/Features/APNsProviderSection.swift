import RelayKit
import SwiftUI
import UniformTypeIdentifiers

/// This is the gateway destination, not proof of the final signing entitlement.
/// The release export checks the signed IPA before distribution.
nonisolated enum APNsDestination: String {
    case development, production

    static let configured = (Bundle.main.object(forInfoDictionaryKey: "MetrixAPNSEnvironment") as? String)
        .flatMap(Self.init(rawValue:))
    var gateway: String { self == .development ? "sandbox" : "production" }
    var appID: String { self == .development ? "us.myong.metrix.ios.dev" : "us.myong.metrix.ios" }

    static var editorDefault: Self {
        #if os(iOS)
        configured ?? .development
        #else
        .production
        #endif
    }

    static func matches(_ app: String, environment: String) -> Bool {
        switch app {
        case development.appID: environment == development.gateway
        case production.appID: environment == production.gateway
        default: !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

struct APNsProviderSection: View {
    let service: MatrixService
    let owner: String
    @State private var admin = false
    @State private var opened = false

    var body: some View {
        Section {
            if admin, let server = service.homeserverAddress() {
                Button("Apple Push Credentials & Health", systemImage: "checkmark.shield") { opened = true }
                    .accessibilityIdentifier("push.provider")
                    .sheet(isPresented: $opened) {
                        APNsEditor(service: service, owner: owner, server: server).id(owner)
                    }
            }
        }
        .task(id: owner) {
            admin = false
            let supported = await service.hasAdminExtensions()
            if !Task.isCancelled, owner == service.userId() { admin = supported }
        }
    }
}

private struct APNsEditor: View {
    let service: MatrixService
    let owner: String
    let server: String
    @Environment(\.dismiss) private var dismiss
    @State private var environment = APNsDestination.editorDefault.gateway
    @State private var topic = ""
    @State private var app = APNsDestination.editorDefault.appID
    @State private var team = ""
    @State private var key = ""
    @State private var password = ""
    @State private var file: URL?
    @State private var picking = false
    @State private var confirm = false
    @State private var health: APNsHealth?
    @State private var busy = false
    @State private var status = ""
    @State private var failure = ""

    private var kind: String { file?.pathExtension.lowercased() ?? "" }
    private var host: String { URL(string: server)?.host ?? "" }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Homeserver", value: host)
                    if let health {
                        LabeledContent("Gateway", value: health.state)
                        ForEach(health.providers, id: \.environment) { p in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(p.environment) · .\(p.kind) · \(p.topic)").font(.headline)
                                Text(p.http2 ? "TLS and HTTP/2 connected (HTTP \(p.status ?? 0))" : "Apple connection unavailable")
                                Text(p.confirmed ? "Apple accepted a notification since activation." : "No Apple acceptance recorded since activation.")
                            }
                        }
                    }
                    Button("Check Apple Connection") { Task { await check() } }
                } footer: {
                    Text("Checks the Apple endpoint without sending a notification. HTTP 405 is expected for this check.")
                }
                Section("Provider") {
                    Picker("Environment", selection: $environment) {
                        Text("Sandbox").tag("sandbox")
                        Text("Production").tag("production")
                    }.onChange(of: environment) { _, value in
                        app = value == "sandbox" ? APNsDestination.development.appID : APNsDestination.production.appID
                        file = nil
                        password = ""
                    }
                    TextField("Matrix app ID", text: $app)
                    if !APNsDestination.matches(app, environment: environment) {
                        Text("Choose a Matrix app ID for the selected Apple environment.").foregroundStyle(.red)
                    }
                    TextField("APNs topic (iOS bundle ID)", text: $topic)
                    Button(file == nil ? "Choose .p8 or .p12…" : "Replace .\(kind) file…") { picking = true }
                    if kind == "p8" {
                        TextField("Apple team ID", text: $team)
                        TextField("Key ID", text: $key)
                    } else if kind == "p12" {
                        SecureField("Certificate password", text: $password)
                    }
                }
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                Section {
                    if busy { ProgressView() }
                    if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
                    if !status.isEmpty { Text(status) }
                    Button("Upload and Activate") { confirm = true }
                        .disabled(file == nil || topic.isEmpty || !APNsDestination.matches(app, environment: environment) || (kind == "p8" && (team.count != 10 || key.count != 10)))
                } footer: {
                    Text("Replaces this environment’s provider for all mapped apps. Use a .p8 signing key or a .p12 containing the certificate and private key. Maximum 64 KiB.")
                }
            }
            .disabled(busy)
            .formStyle(.grouped)
            .navigationTitle("Apple Push")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() }.disabled(busy) } }
            .confirmationDialog("Activate \(environment) credentials on \(host)?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Upload and Activate", role: .destructive) { Task { await upload() } }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
                guard case .success(let url) = result else { return }
                file = nil
                password = ""
                status = ""
                guard ["p8", "p12"].contains(url.pathExtension.lowercased()) else {
                    failure = "Select a .p8 or .p12 file."
                    return
                }
                failure = ""
                file = url
            }
        }
        .interactiveDismissDisabled(busy)
        #if os(macOS)
        .frame(minWidth: 510, minHeight: 590)
        #endif
        .onAppear {
            if topic.isEmpty { topic = Bundle.main.bundleIdentifier ?? "" }
        }
    }

    private func check() async {
        busy = true
        failure = ""
        defer { busy = false }
        do { health = try await service.checkAPNs(owner: owner) }
        catch { health = nil; failure = "Could not check the gateway." }
    }

    private func upload() async {
        guard let url = file, !busy else { return }
        busy = true
        status = ""
        failure = ""
        let granted = url.startAccessingSecurityScopedResource()
        defer {
            if granted { url.stopAccessingSecurityScopedResource() }
            password = ""
            busy = false
        }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: 65537), !data.isEmpty, data.count <= 65536 else {
                failure = "Choose a nonempty file up to 64 KiB."
                return
            }
            try await service.installAPNs(owner: owner, server: server, environment: environment, kind: kind,
                                          topic: topic, app: app, team: team, key: key, password: password, file: data)
            file = nil
            health = nil
            status = "Activated. Check the Apple connection to verify connectivity."
        } catch {
            failure = "Upload failed. Check the credentials, topic, password and server permissions."
        }
    }
}
