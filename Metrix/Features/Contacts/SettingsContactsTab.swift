// Copyright 2026 Link Dupont
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import RelayInterface
import SwiftUI

/// The Contacts page of the settings: what the address book is used for, and
/// which conversations belong to whom.
struct SettingsContactsTab: View {
    @Environment(\.matrixService) private var matrixService
    @AppStorage(ContactGrouping.key) private var groupsByContact = true

    var body: some View {
        Form {
            ContactsSettingsSection()
            if ContactsDirectory.shared.enabled {
                ContactLinksSection()
                Section {
                    Toggle("Trust Bridge Accounts on \(matrixService.ownServer ?? "My Server")", isOn: Binding(
                        get: {
                            _ = ContactsDirectory.shared.revision
                            return ContactLinks.trustsBridges(on: matrixService.ownServer)
                        },
                        set: { ContactLinks.setTrustsBridges($0, on: matrixService.ownServer) }
                    ))
                } footer: {
                    Text("Accounts a bridge makes on your own server carry the person's number or address in their ID, and Metrix can show the contact for them without asking. Turn this on only if nobody else can register on your server: otherwise anyone could register such an ID.")
                }
                ContactSuggestionsSection()
            }
            if ContactsDirectory.shared.enabled {
                Section {
                    Toggle("Keep One Row per Person", isOn: $groupsByContact)
                } footer: {
                    Text("Conversations with the same person, such as their messages over different bridges, share a row in the list. The others are in its context menu.")
                }
            }
        }
        .formStyle(.grouped)
    }
}
