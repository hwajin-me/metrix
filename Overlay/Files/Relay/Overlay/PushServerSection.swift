// PushServerSection.swift (this fork's overlay)
//
// "Push Server" in the Notifications settings, on iPhone and iPad: which push
// gateway the homeserver sends this device's notifications to
// (Overlay/Patches/0019-sso-push-server.patch).

import RelayKit
import SwiftUI

struct PushServerSection: View {
    #if os(iOS)
    @AppStorage(PushServer.storageKey) private var chosen = ""
    @State private var text = ""
    @State private var isInvalid = false

    var body: some View {
        Section {
            TextField("push.example.org", text: $text)
                .textContentType(.URL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit(save)
            HStack {
                Button("Use", action: save).disabled(text == chosen)
                Spacer()
                Button("Turn Off") {
                    text = ""
                    save()
                }
                .disabled(chosen.isEmpty)
            }
        } header: {
            Text("Push Server")
        } footer: {
            if isInvalid {
                Text("Enter a host name or an https address of a Matrix push gateway.").foregroundStyle(.red)
            } else {
                Text("With the app closed, notifications arrive only through a push gateway, which your homeserver calls and which passes them to Apple. None is built in: enter the one your server's operator runs for this build of Plic (its app ID and APNs key). Empty: no push notifications while Plic is closed.")
            }
        }
        .onAppear { text = chosen }
    }

    private func save() {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            chosen = ""
            isInvalid = false
            return
        }
        guard let url = PushServer.normalized(text) else {
            isInvalid = true
            return
        }
        isInvalid = false
        chosen = url
        text = url
    }
    #else
    var body: some View { EmptyView() }
    #endif
}
