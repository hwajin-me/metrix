import RelayInterface
import RelayKit
import SwiftUI

struct PushServerSection: View {
    #if os(iOS)
    @Environment(\.matrixService) private var service
    @AppStorage(PushServer.enabledKey) private var enabled = true
    @AppStorage(PushServer.storageKey) private var chosen = ""
    @State private var text = ""
    @State private var isInvalid = false
    private let push = PushRegistration.shared

    var body: some View {
        Section {
            Toggle("Push Notifications", isOn: $enabled)
                .accessibilityIdentifier("push.enabled")
            LabeledContent("Registration") { status }
            if let destination = APNsDestination.configured {
                LabeledContent("APNs environment") {
                    Text(destination == .production ? "Production" : "Sandbox")
                }
            }
            if enabled {
                LabeledContent("Matrix connection") {
                    if !service.isNetworkConnected { Text("Offline") }
                    else if service.syncState == .running { Text("Syncing") }
                    else { Text("Sync paused") }
                }
            }
            if enabled, push.state == .registered {
                LabeledContent("Gateway") {
                    if !chosen.isEmpty { Text("Custom") }
                    else if push.gatewayActive == false { Text("Inactive") }
                    else if push.gatewayActive == nil { Text("Status unavailable") }
                    else if push.confirmedAlert(for: service.userId()) { Text("Recent alert accepted by Apple") }
                    else { Text("Active · Delivery unconfirmed") }
                }
            }
            if enabled && push.registrationMissing {
                Button("Register This Device Again", action: push.retryRegistration)
            } else if enabled && (push.tokenFailed || push.state == .retrying || push.state == .waiting || push.state == .unsupported) {
                Button("Retry Registration", action: push.retryRegistration)
            } else if !enabled && push.state == .retrying {
                Button("Retry Removal", action: push.retryRegistration)
            }
            if enabled {
                LabeledContent(chosen.isEmpty ? "Homeserver" : "Custom Gateway") {
                    Text(PushServer.gateway(chosen: chosen, homeserver: service.homeserverAddress())
                        .flatMap { URL(string: $0)?.host } ?? "Unavailable")
                        .textSelection(.enabled)
                }
                DisclosureGroup("Custom Push Gateway") {
                    TextField("push.example.org", text: $text)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: text) { isInvalid = false }
                        .onSubmit(save)
                    if isInvalid {
                        Text("Enter a host name or HTTPS Matrix push gateway URL.").foregroundStyle(.red)
                    }
                    Button("Use Custom Gateway", action: save)
                        .disabled(text.isEmpty || text == chosen)
                    Button("Use Homeserver") {
                        text = ""
                        chosen = ""
                        isInvalid = false
                    }
                    .disabled(chosen.isEmpty && text.isEmpty)
                }
            }
        } header: {
            Text("While Metrix Is Closed")
        } footer: {
            Text("Show Without Sound keeps the banner. Background Refresh Only asks iOS to sync without an alert and may be delayed. Use Block Push to stop message alerts.")
            Text("Standard alerts are on by default for all bridges. Metrix applies your preview settings on this device. The gateway receives your push token, room and event IDs, and unread count.")
        }
        .onAppear { text = chosen }
    }

    @ViewBuilder private var status: some View {
        if APNsDestination.configured == nil {
            Text("Missing APNs build configuration")
        } else if !enabled && push.state == .waiting && push.tokenFailed {
            Text("Removal unconfirmed. Waiting for Apple.")
        } else if push.tokenFailed {
            Text("Apple registration failed")
        } else if push.registrationMissing {
            Text("Not registered on server")
        } else {
            switch push.state {
            case .waiting: Text(enabled ? "Waiting for device token" : "Off")
            case .registering: Text("Registering…")
            case .registered: Text("Registered")
            case .removing: Text("Turning off…")
            case .disabled: Text("Off")
            case .invalid: Text("Check gateway address")
            case .unsupported: Text("Not available on this homeserver")
            case .retrying: Text("Could not update. Retrying…")
            }
        }
    }

    private func save() {
        guard let url = PushServer.normalized(text) else { isInvalid = true; return }
        chosen = url
        text = url
        isInvalid = false
    }
    #else
    var body: some View { EmptyView() }
    #endif
}
