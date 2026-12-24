// SettingsDevicesTab.swift
//
// The person's devices, and everything that passes between them: iCloud,
// devices nearby, approving new ones and, on iPhone and iPad, fetching in
// the background.

import RelayInterface
import RelayKit
import SwiftUI

struct SettingsDevicesTab: View {
    var body: some View {
        Form {
            SyncStatusSection()
            MyDevicesSection()
            NearbyDevicesSection()
            SettingsSyncSection()
            CloudActivitySection()
            DeviceApprovalSection()
            #if os(iOS)
            BackgroundFetchSection()
            #else
            MacBackgroundSection()
            #endif
        }
        .formStyle(.grouped)
    }
}

/// Every device signed in to the account, and which of them are connected
/// nearby right now.
struct MyDevicesSection: View {
    @Environment(\.matrixService) private var matrixService
    @State private var viewModel = SessionsSettingsViewModel()
    private var nearby = NearbyDevices.shared
    @State private var editing: DeviceInfo?
    @State private var owner = ""
    @State private var labels = [String: DeviceLabel]()

    private func refreshLabels() {
        let current = matrixService.userId() ?? ""
        if current != owner {
            editing = nil
            viewModel.devices = []
            owner = current
        }
        labels = DeviceLabel.load(owner)
    }

    var body: some View {
        Section {
            if viewModel.isLoading && viewModel.devices.isEmpty {
                HStack {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Spacer()
                }
            } else if viewModel.devices.isEmpty {
                Text("No devices could be listed.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(viewModel.devices) { device in
                    #if os(iOS)
                    NavigationLink {
                        editor(for: device)
                    } label: {
                        row(device)
                    }
                    #else
                    Button { editing = device } label: {
                        row(device).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    #endif
                }
            }
        } header: {
            // The header is always there: the list loads from it.
            Text("My Devices")
                .task(id: "\(matrixService.userId() ?? "")/\(matrixService.syncState == .running)") {
                    refreshLabels()
                    await viewModel.load(service: matrixService)
                }
        } footer: {
            Text("Select a device to name it or change its type. To verify or sign out, use Sessions.")
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            let next = DeviceLabel.load(owner)
            if labels != next { labels = next }
        }
        #if os(macOS)
        .sheet(item: $editing) { device in
            NavigationStack { editor(for: device) }
                .frame(minWidth: 420, minHeight: 320)
        }
        #endif
    }

    private func editor(for device: DeviceInfo) -> some View {
        DeviceLabelEditor(device: device, owner: owner, saved: labels[device.id]) {
            refreshLabels()
            await viewModel.load(service: matrixService)
        }
    }

    private func row(_ device: DeviceInfo) -> some View {
        let isNearby = nearby.peers.contains { $0.matrixDeviceId == device.id }
        let saved = labels[device.id]
        let kind = DeviceLabel.kind(for: device, saved: saved)
        return HStack(spacing: UIArea.pages.gap(12)) {
            Image(systemName: kind.symbol)
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: UIArea.pages.size(28))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(DeviceLabel.title(device, saved: saved))
                    .lineLimit(1)
                Text(kind.rawValue + " · " + detail(device))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if device.isCurrentDevice {
                Text("This Device")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            } else if isNearby {
                Label("Nearby", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
            }
            #if os(macOS)
            Image(systemName: "pencil").foregroundStyle(.secondary)
            #endif
        }
        .accessibilityElement(children: .combine)
    }

    private func detail(_ device: DeviceInfo) -> String {
        let id = device.id
        guard let seen = device.lastSeenTimestamp else { return id }
        let when = seen.formatted(.relative(presentation: .named))
        return String(localized: "\(id) · seen \(when)")
    }

    static func symbol(for name: String?) -> String { DeviceLabel.Kind.inferred(name).symbol }
}

struct DeviceLabel: Codable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case automatic = "Automatic", phone = "iPhone", tablet = "iPad", mac = "Mac", android = "Android"
        case ios = "iOS", web = "Web", pc = "PC", bridge = "Bridge", unknown = "Unknown"
        var symbol: String {
            switch self {
            case .phone: "iphone"
            case .ios: "ipad.and.iphone"
            case .tablet: "ipad"
            case .mac: "laptopcomputer"
            case .android: "candybarphone"
            case .web: "globe"
            case .pc: "desktopcomputer"
            case .bridge: "network"
            case .automatic: "gearshape"
            case .unknown: "questionmark.square.dashed"
            }
        }
        static func inferred(_ name: String?) -> Self {
            let value = (name ?? "").lowercased()
            if value.contains("bridge") || value.contains("puppet") { return .bridge }
            if value.contains("iphone") { return .phone }
            if value.contains("ipad") { return .tablet }
            if value.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains("ios") { return .ios }
            if value.contains("mac") { return .mac }
            if value.contains("android") { return .android }
            if value.contains("windows") || value.contains("linux") { return .pc }
            if ["web", "firefox", "chrome", "safari"].contains(where: value.contains) { return .web }
            return .unknown
        }
    }
    var name: String
    var kind: Kind
    static func key(_ owner: String) -> String { "deviceLabels.v1." + owner }
    static func load(_ owner: String) -> [String: Self] {
        guard !owner.isEmpty, let data = UserDefaults.standard.data(forKey: key(owner)) else { return [:] }
        return (try? JSONDecoder().decode([String: Self].self, from: data)) ?? [:]
    }
    /// Share only a generic device family automatically. Never publish a
    /// computer's host name, address, or an account token.
    static func registerFamily(owner: String, id: String) {
        guard !id.isEmpty, !owner.isEmpty else { return }
        var labels = load(owner)
        guard labels[id] == nil else { return }
        labels[id] = Self(name: "", kind: currentFamily)
        if let data = try? JSONEncoder().encode(labels) {
            UserDefaults.standard.set(data, forKey: key(owner))
        }
    }
    static var currentFamily: Kind {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? .tablet : .phone
        #else
        .mac
        #endif
    }
    static func title(_ device: DeviceInfo, saved: Self?) -> String {
        for value in [device.displayName, saved?.name] {
            if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value != device.id { return value }
        }
        return String(localized: "Unnamed device")
    }
    static func kind(for device: DeviceInfo, saved: Self?) -> Kind {
        if let kind = saved?.kind, kind != .automatic { return kind }
        if device.isCurrentDevice { return currentFamily }
        return .inferred(device.displayName == device.id ? nil : device.displayName)
    }
}

private struct DeviceLabelEditor: View {
    let device: DeviceInfo
    let owner: String
    let saved: DeviceLabel?
    let reload: () async -> Void
    @Environment(\.matrixService) private var service
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var kind = DeviceLabel.Kind.automatic
    @State private var saving = false
    @State private var failed = false

    var body: some View {
        Form {
            Section {
                TextField("Device name", text: $name)
                Picker("Device type", selection: $kind) {
                    ForEach(DeviceLabel.Kind.allCases, id: \.self) { type in
                        Label(type.rawValue, systemImage: type.symbol).tag(type)
                    }
                }
                LabeledContent("Device ID", value: device.id).textSelection(.enabled)
                if failed { Text("Could not save this device. Check your connection and try again.").foregroundStyle(.red) }
            } footer: {
                Text("The name is shared with your Matrix server. Names and types also sync with iCloud when Sync Settings is on.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Edit Device")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving).accessibilityIdentifier("device.cancel") }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { Task { await save() } }
                    .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || owner != service.userId())
            }
        }
        #if os(iOS)
        .navigationBarBackButtonHidden(true)
        #endif
        .interactiveDismissDisabled(saving)
        .onAppear {
            name = device.displayName.flatMap { $0 == device.id ? nil : $0 } ?? saved?.name ?? ""
            kind = saved?.kind ?? .automatic
        }
    }

    private func save() async {
        guard !saving, !owner.isEmpty, owner == service.userId() else { return }
        saving = true
        defer { saving = false }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if clean != device.displayName { try await service.renameDevice(id: device.id, name: clean) }
            guard owner == service.userId() else { failed = true; return }
            var labels = DeviceLabel.load(owner)
            labels[device.id] = DeviceLabel(name: clean, kind: kind)
            UserDefaults.standard.set(try JSONEncoder().encode(labels), forKey: DeviceLabel.key(owner))
            await reload()
            dismiss()
        } catch { failed = true }
    }
}
