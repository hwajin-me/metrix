import Contacts
import Foundation
import SwiftUI
import RelayInterface
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct ContactsSettingsSection: View {
    @Environment(\.matrixService) private var matrixService
    @Bindable var directory: ContactsDirectory

    init(directory: ContactsDirectory = .shared) { self.directory = directory }

    var body: some View {
        Section {
            Toggle("Use Apple Contacts", isOn: $directory.enabled)
                .onChange(of: directory.enabled) { _, enabled in
                    if enabled { Task { await directory.requestAccess() } }
                }
            if directory.enabled {
                if directory.authorizationStatus == .denied || directory.authorizationStatus == .restricted {
                    Text("Contacts access is unavailable. Allow access in system settings to show contact names.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Open System Settings", action: openSettings)
                }
                field("Phone numbers", explanation: "Match phone numbers in bridged conversations.", field: .phoneNumbers)
                field("Email addresses", explanation: "Match email addresses in conversation names.", field: .emailAddresses)
                field("Instant messages", explanation: "Match Matrix accounts in instant message fields.", field: .instantMessage)
                field("Social profiles", explanation: "Match social profiles with the Matrix service.", field: .socialProfiles)
                field("Web addresses", explanation: "Match matrix.to links and matrix: addresses.", field: .urls)
                field("Custom label", explanation: "Match a Matrix ID in any field with the label below.", field: .labelled)
                if directory.linkFields.contains(.labelled) {
                    ContactLabelField()
                }
                if let owner = matrixService.userId(), !matrixService.spaces.isEmpty {
                    DisclosureGroup("Matching by space") {
                        Text("Only fields enabled above and in every parent space can match. Manual links take priority.")
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(matrixService.spaces.filter { !$0.isInvited }) { space in
                            DisclosureGroup(space.name) {
                                spaceField("Phone numbers", .phoneNumbers, space.id, owner)
                                spaceField("Email addresses", .emailAddresses, space.id, owner)
                                spaceField("Matrix IDs", .matrixIDs, space.id, owner)
                            }
                        }
                    }
                }
                LabeledContent("Contacts loaded", value: directory.contactCount.formatted())
                if let error = directory.loadError {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Apple Contacts")
        } footer: {
            Text("Conversations with someone in your contacts show the contact\u{2019}s name and photo. Notifications can show linked names when previews allow names. Contacts stay on this device.")
        }
    }

    private func spaceField(_ title: LocalizedStringKey, _ field: ContactLinkFields,
                            _ space: String, _ owner: String) -> some View {
        Toggle(title, isOn: Binding(
            get: { ContactLinks.allowed(in: [space]).contains(field) },
            set: { enabled in
                var fields = ContactLinks.allowed(in: [space])
                if enabled { fields.formUnion(field) } else { fields.subtract(field) }
                ContactLinks.setAllowed(fields, in: space, for: owner)
            }
        ))
        .disabled(directory.linkFields.isDisjoint(with: field))
    }

    private func field(_ title: LocalizedStringKey, explanation: LocalizedStringKey, field: ContactLinkFields) -> some View {
        Toggle(isOn: Binding(
            get: { directory.linkFields.contains(field) },
            set: { selected in
                var fields = directory.linkFields
                if selected { fields.insert(field) } else { fields.remove(field) }
                directory.linkFields = fields
            }
        )) {
            Text(title)
            Text(explanation).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func openSettings() {
        #if os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts") {
            NSWorkspace.shared.open(url)
        }
        #elseif os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        #endif
    }
}
