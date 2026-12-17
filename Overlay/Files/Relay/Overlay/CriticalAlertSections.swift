// CriticalAlertSections.swift (this fork's overlay)
//
// Turns critical alerts on for a room, in its Notifications tab, and lists
// what is on in the Notifications settings
// (Overlay/Patches/0015-critical-alerts.patch).

import RelayInterface
import RelayKit
import SwiftUI

private extension CriticalAlerts.Permission {
    var explanation: String? {
        switch self {
        case .allowed: nil
        case .refused: "Critical alerts are turned off for Plic in the system's notification settings."
        case .notInBuild: "This build of Plic does not have Apple's permission for critical alerts."
        }
    }
}

struct CriticalAlertRoomSection: View {
    let roomId: String

    @State private var isOn = false
    @State private var problem: String?
    @State private var isAsking = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Critical Alerts", isOn: Binding(get: { isOn }, set: { set($0) }))
                    .disabled(isAsking)
                Text("Messages that notify you here sound even in silent mode and any Focus.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        } label: {
            Label("Critical Alerts", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal)
        .task(id: roomId) {
            isOn = CriticalAlerts.rooms.contains(roomId)
            problem = isOn ? await CriticalAlerts.permission().explanation : nil
        }
    }

    private func set(_ value: Bool) {
        guard value else {
            CriticalAlerts.set(roomId, false)
            isOn = false
            problem = nil
            return
        }
        isAsking = true
        Task {
            defer { isAsking = false }
            let permission = await CriticalAlerts.askPermission()
            problem = permission.explanation
            guard permission == .allowed else { return }
            CriticalAlerts.set(roomId, true)
            isOn = true
        }
    }
}

struct CriticalAlertSettingsSection: View {
    @Environment(\.matrixService) private var matrixService
    @State private var rooms = CriticalAlerts.rooms.sorted()
    @State private var problem: String?

    var body: some View {
        Section {
            if rooms.isEmpty {
                Text("No conversation uses critical alerts.").foregroundStyle(.secondary)
            }
            ForEach(rooms, id: \.self) { roomId in
                HStack {
                    Text(matrixService.rooms.first { $0.id == roomId }?.name ?? roomId).lineLimit(1)
                    Spacer()
                    Button("Turn Off") {
                        CriticalAlerts.set(roomId, false)
                        rooms.removeAll { $0 == roomId }
                    }
                }
            }
            if let problem { Text(problem).foregroundStyle(.red) }
        } header: {
            Text("Critical Alerts")
        } footer: {
            Text("They sound even in silent mode and any Focus. Turn them on in a conversation's details, under Notifications.")
        }
        .task {
            rooms = CriticalAlerts.rooms.sorted()
            problem = rooms.isEmpty ? nil : await CriticalAlerts.permission().explanation
        }
    }
}
