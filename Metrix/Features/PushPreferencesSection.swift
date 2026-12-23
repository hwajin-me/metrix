import RelayInterface
import RelayKit
import SwiftUI
import UniformTypeIdentifiers

struct PushPreferencesSection: View {
    @Environment(\.matrixService) private var matrix
    @State private var showing = false

    var body: some View {
        if let service = matrix as? MatrixService, let owner = service.userId() {
            APNsProviderSection(service: service, owner: owner)
            Section {
                Button { showing = true } label: {
                    Label("Push Rules & Blocked Senders", systemImage: "bell.badge")
                }
                .accessibilityIdentifier("push.rules")
                .sheet(isPresented: $showing) {
                    PushEditor(service: service, owner: owner).id(owner)
                }
            } footer: {
                Text("Choose push sounds, badges and artwork by bridge, space, room or device.")
            }
        }
    }
}

private struct PushEditor: View {
    let service: MatrixService
    let owner: String
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: PushSnapshot?
    @State private var saved: PushPreferences?
    @State private var deviceNames: [String: String]?
    @State private var deviceListFailed = false
    @State private var busy = false
    @State private var error: String?
    @State private var sender = ""
    @State private var room = ""
    @State private var discard = false
    @State private var uploading = false

    private var dirty: Bool { snapshot?.policy != saved }

    var body: some View {
        NavigationStack {
            Form {
                if let error {
                    Section {
                        Text(error).foregroundStyle(.red)
                        Button("Reload Saved Settings") {
                            if dirty { discard = true } else { Task { await request(save: false) } }
                        }
                    }
                }
                if let value = snapshot {
                    if !value.active { Text("The push gateway is inactive on this server.").foregroundStyle(.secondary) }
                    if let binding = Binding($snapshot) {
                        rules(value, binding.policy)
                    }
                } else if busy { ProgressView() }
            }
            .formStyle(.grouped)
            .disabled(busy || uploading)
            .navigationTitle("Push Rules")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(busy || uploading)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await request(save: true) } }.disabled(busy || uploading || !dirty)
                }
            }
            .confirmationDialog("Discard edits and reload?", isPresented: $discard) {
                Button("Discard Edits", role: .destructive) { Task { await request(save: false) } }
            }
        }
        .interactiveDismissDisabled(dirty || uploading || busy)
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 550)
        #endif
        .task { await request(save: false) }
        .task(id: owner) {
            deviceNames = nil
            deviceListFailed = false
            await loadDevices()
        }
    }

    private func loadDevices() async {
        guard service.userId() == owner else { return }
        do {
            let sessions = try await service.getDevices()
            guard !Task.isCancelled, service.userId() == owner else { return }
            var names: [String: String] = [:]
            for session in sessions {
                let name = session.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                names[session.id] = name.isEmpty || name == session.id ? session.id : "\(name) · \(session.id)"
            }
            deviceNames = names
            deviceListFailed = false
        } catch {
            guard !Task.isCancelled, service.userId() == owner else { return }
            deviceListFailed = true
        }
    }

    @ViewBuilder private func rules(_ value: PushSnapshot, _ p: Binding<PushPreferences>) -> some View {
        Section {
            DisclosureGroup("All Devices") { controls(p.defaults) }
            rule("This Device", value.device, p.devices)
            let sessions = deviceNames ?? [:]
            let ids = Set(sessions.keys).union(value.policy.devices.keys).subtracting([value.device])
            ForEach(ids.sorted(), id: \.self) { id in
                if let name = sessions[id] {
                    rule(name, id, p.devices)
                } else if deviceNames != nil {
                    DisclosureGroup {
                        Text("This device is no longer listed in Matrix. Its rule remains until you reset it.")
                        Button("Reset Rule", role: .destructive) { p.wrappedValue.devices[id] = nil }
                    } label: { Text(id) }
                } else {
                    rule(id, id, p.devices)
                }
            }
            if deviceListFailed {
                Button("Retry Loading Matrix Devices") { Task { await loadDevices() } }
            } else if deviceNames == nil {
                ProgressView("Loading Matrix devices…")
            }
        } header: { Text("Account") } footer: {
            Text("These are Matrix sessions. A session can receive Apple alerts only after it registers for push. Restrictions combine and a block always wins.")
        }
        Section {
            Toggle("Pause Notifications", isOn: Binding(get: { p.wrappedValue.quiet != nil },
                set: {
                    p.wrappedValue.quiet = $0
                        ? [PushPreferences.utcMinute(ofLocal: 22 * 60), PushPreferences.utcMinute(ofLocal: 7 * 60)] : nil
                }))
            if value.policy.quiet?.count == 2 {
                time("From", 0, p)
                time("Until", 1, p)
            }
        } header: { Text("Quiet Hours") } footer: {
            Text("Shown in this device\u{2019}s time zone. Check the times again after daylight saving time or your time zone changes.")
        }
        Section("Blocked Senders") {
            HStack {
                TextField("@user:server", text: $sender)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                Button("Block") { p.wrappedValue.blocked.append(sender); sender = "" }
                    .disabled(!sender.hasPrefix("@") || !sender.contains(":") || value.policy.blocked.contains(sender))
            }
            ForEach(value.policy.blocked, id: \.self) { id in
                HStack {
                    Text(id)
                    Spacer()
                    Button("Unblock") { p.wrappedValue.blocked.removeAll { $0 == id } }
                }
            }
        }
        Section {
            let ids = Set(value.bridgeIds).union(value.policy.bridges.keys).sorted()
            if ids.isEmpty { Text("No bridges registered.").foregroundStyle(.secondary) }
            ForEach(ids, id: \.self) { id in rule(id, id, p.bridges) }
        } header: { Text("Bridges") } footer: {
            Text("Applies to messages sent by a bridge bot or its exclusive Matrix accounts.")
        }
        Section {
            let spaces = service.spaces
            let ids = Set(spaces.map(\.id)).union(value.policy.spaces.keys).sorted()
            if ids.isEmpty { Text("No spaces joined.").foregroundStyle(.secondary) }
            ForEach(ids, id: \.self) { id in
                let space = spaces.first { $0.id == id }
                rule(space?.name ?? id, id, p.spaces, picture: space?.avatarURL)
            }
        } header: { Text("Spaces") } footer: {
            Text("Applies to direct children of spaces you have joined.")
        }
        Section("Rooms") {
            Picker("Add Room", selection: $room) {
                Text("Choose…").tag("")
                ForEach(service.rooms.filter { !$0.isSpace && $0.membership == .joined }, id: \.id) { r in
                    Text(r.name).tag(r.id)
                }
            }.onChange(of: room) { _, id in
                guard !id.isEmpty else { return }
                if p.wrappedValue.rooms[id] == nil { p.wrappedValue.rooms[id] = PushAppearance() }
                room = ""
            }
            ForEach(value.policy.rooms.keys.sorted(), id: \.self) { id in
                let r = service.rooms.first { $0.id == id }
                rule(r?.name ?? id, id, p.rooms, picture: r?.avatarURL)
            }
        }
    }

    private func time(_ title: LocalizedStringKey, _ index: Int, _ p: Binding<PushPreferences>) -> some View {
        let minutes = Binding<Date>(get: {
            // On today's date, for today's distance from UTC.
            let day = (Date.now.timeIntervalSince1970 / 86_400).rounded(.down) * 86_400
            return Date(timeIntervalSince1970: day + Double(p.wrappedValue.quiet?[index] ?? 0) * 60)
        }, set: { date in
            let n = Int(date.timeIntervalSince1970 / 60)
            p.wrappedValue.quiet?[index] = ((n % 1440) + 1440) % 1440
        })
        return DatePicker(title, selection: minutes, displayedComponents: .hourAndMinute)
    }

    private func rule(_ name: String, _ id: String, _ entries: Binding<[String: PushAppearance]>, picture: String? = nil) -> some View {
        let choice = Binding(get: { entries.wrappedValue[id] ?? PushAppearance() }, set: { entries.wrappedValue[id] = $0 })
        return DisclosureGroup {
            controls(choice)
            if let picture, !choice.wrappedValue.hideIcon {
                Button("Use Current Avatar") { choice.wrappedValue.icon = picture }
            }
            if entries.wrappedValue[id] != nil {
                Button("Reset Rule", role: .destructive) { entries.wrappedValue[id] = nil }
            }
        } label: {
            HStack {
                Text(name)
                if entries.wrappedValue[id] != nil {
                    Image(systemName: choice.wrappedValue.mute ? "bell.slash" : "slider.horizontal.3")
                }
            }
        }
    }

    @ViewBuilder private func controls(_ o: Binding<PushAppearance>) -> some View {
        Picker("Delivery", selection: Binding(
            get: { o.wrappedValue.mute ? 2 : (o.wrappedValue.background == true ? 1 : 0) },
            set: { mode in
                o.wrappedValue.mute = mode == 2
                o.wrappedValue.background = mode == 1 ? true : nil
            }
        )) {
            Text("Show Notification").tag(0)
            if snapshot?.deliveryReady != nil { Text("Background Refresh Only").tag(1) }
            Text("Block Push").tag(2)
        }
        if o.wrappedValue.background == true {
            Text("No banner or sound. iOS may delay background refresh. Separate badge updates can still arrive.").font(.footnote)
            Toggle("Hide Badge Updates", isOn: o.hideBadge)
        } else if !o.wrappedValue.mute {
        Toggle("Show Without Sound", isOn: o.silent)
        Toggle("Hide Badge Updates", isOn: o.hideBadge)
        Toggle("Group by Room", isOn: o.group)
        Toggle("Generic Alerts Only", isOn: o.hidePreview)
        if !o.wrappedValue.hidePreview {
            Toggle("Hide Icon", isOn: o.hideIcon)
            Toggle("Hide Image", isOn: o.hideImage)
            if !o.wrappedValue.hideIcon { artwork("Icon", o.icon) }
            if !o.wrappedValue.hideImage { artwork("Image", o.image) }
        }
        }
    }

    private func artwork(_ title: LocalizedStringKey, _ value: Binding<String>) -> some View {
        PushArtwork(title: title, value: value, busy: $uploading, service: service, owner: owner)
    }

    private func request(save: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await service.pushPreferences(owner: owner, saving: save ? snapshot : nil)
            guard !Task.isCancelled, service.userId() == owner else { return }
            #if os(iOS)
            PushRegistration.shared.receive(result, owner: owner)
            #endif
            snapshot = result
            saved = result.policy
            error = nil
            if save { dismiss() }
        } catch {
            self.error = save ? "Could not save. Check the sender IDs, quiet hours and whether another device changed these settings." :
                "Push rules are unavailable. This feature requires a compatible homeserver."
        }
    }
}

private struct PushArtwork: View {
    let title: LocalizedStringKey
    @Binding var value: String
    @Binding var busy: Bool
    let service: MatrixService
    let owner: String
    @State private var picking = false
    @State private var failed = false

    var body: some View {
        HStack {
            if !value.isEmpty { AvatarView(name: "", mxcURL: value, size: 36) }
            Button(title) { picking = true }.buttonStyle(.bordered)
            if !value.isEmpty { Button("Clear") { value = "" }.buttonStyle(.borderless) }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.png, .jpeg]) { result in
            guard case .success(let url) = result else { return }
            busy = true
            Task {
                defer { busy = false }
                let granted = url.startAccessingSecurityScopedResource()
                defer { if granted { url.stopAccessingSecurityScopedResource() } }
                do {
                    let info = try url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
                    guard let n = info.fileSize, n > 0, n <= 2_097_152, let mime = info.contentType?.preferredMIMEType else {
                        throw CocoaError(.fileReadTooLarge)
                    }
                    value = try await service.uploadPushArtwork(Data(contentsOf: url), mimeType: mime, owner: owner)
                    failed = false
                } catch { failed = true }
            }
        }
        if failed { Text("Choose a PNG or JPEG up to 2 MB and try again.").foregroundStyle(.red) }
    }
}
