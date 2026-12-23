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
                    row(device)
                }
            }
        } header: {
            // The header is always there: the list loads from it.
            Text("My Devices")
                .task(id: matrixService.syncState == .running) {
                    await viewModel.load(service: matrixService)
                }
        } footer: {
            Text("Every device signed in to your Matrix account. Nearby means it is connected to this one directly. To verify or sign out a device, use Sessions.")
        }
    }

    private func row(_ device: DeviceInfo) -> some View {
        let isNearby = nearby.peers.contains { $0.matrixDeviceId == device.id }
        return HStack(spacing: UIArea.pages.gap(12)) {
            Image(systemName: Self.symbol(for: device.displayName))
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: UIArea.pages.size(28))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.displayName ?? device.id)
                    .lineLimit(1)
                Text(detail(device))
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
        }
        .accessibilityElement(children: .combine)
    }

    private func detail(_ device: DeviceInfo) -> String {
        // The ID is the title already when the device has no name.
        let id = device.displayName == nil ? nil : device.id
        guard let seen = device.lastSeenTimestamp else { return id ?? "" }
        let when = seen.formatted(.relative(presentation: .named))
        guard let id else { return String(localized: "Seen \(when)") }
        return String(localized: "\(id) · seen \(when)")
    }

    /// A guess from the name the device gave itself.
    static func symbol(for name: String?) -> String {
        let name = (name ?? "").lowercased()
        if name.contains("iphone") { return "iphone" }
        if name.contains("ipad") { return "ipad" }
        if name.contains("mac") { return "laptopcomputer" }
        if name.contains("android") { return "candybarphone" }
        if name.contains("web") || name.contains("firefox") || name.contains("chrome") || name.contains("safari") { return "globe" }
        return "desktopcomputer"
    }
}
