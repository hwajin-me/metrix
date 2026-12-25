// Copyright 2026 Denis Florent Media Group SRL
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
import UIKit

/// The call menu of a conversation: a voice or a video call, or joining the
/// one already running in the room.
///
/// The Mac shows two toolbar buttons and asks for confirmation; here one
/// button opens a menu, and picking from it is the confirmation.
struct CallMenu: View {
    let roomId: String
    let hasOngoingCall: Bool

    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    @Environment(\.callManager) private var callManager
    @Environment(\.openURL) private var openURL
    @State private var showPermissionDenied = false

    var body: some View {
        Menu {
            Section("MatrixRTC") {
                Button(hasOngoingCall ? "Join with Voice" : "Voice Call", systemImage: "phone") {
                    startCall(video: false)
                }
                Button(hasOngoingCall ? "Join with Video" : "Video Call", systemImage: "video") {
                    startCall(video: true)
                }
            }
        } label: {
            Label(hasOngoingCall ? "Join Call" : "Call", systemImage: hasOngoingCall ? "phone.fill" : "phone")
        }
        .tint(hasOngoingCall ? .green : nil)
        .disabled(callManager.isBusy)
        .alert("Microphone or Camera Access Denied", isPresented: $showPermissionDenied) {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Metrix needs microphone access for calls, and camera access for video calls. Allow it in Settings.")
        }
    }

    private func startCall(video: Bool) {
        guard !callManager.isBusy else { return }
        Task {
            // A refusal given earlier would make the call fail at once; send
            // the user to Settings instead. A voice call never opens the camera.
            if MediaPermissions.isDenied(video: video) {
                showPermissionDenied = true
                return
            }

            await callManager.join(
                roomId: roomId, video: video, rings: !hasOngoingCall,
                matrixService: matrixService, errorReporter: errorReporter
            )
        }
    }
}

extension View {
    /// Shows the active call over everything, as the Mac shows it in a
    /// window of its own.
    func callPresentation(_ callManager: CallManager, isEnabled: Bool = true) -> some View {
        fullScreenCover(isPresented: Binding(
            get: { isEnabled && callManager.hasActiveCall },
            set: { presented in
                if !presented { Task { await callManager.endCall() } }
            }
        )) {
            if let viewModel = callManager.activeCallViewModel {
                CallView(
                    viewModel: viewModel,
                    isPreparingCredentials: callManager.isPreparingCredentials
                ) {
                    Task { await callManager.endCall() }
                }
                .ignoresSafeArea()
            }
        }
    }
}

struct CallSettings: View {
    @Environment(\.callManager) private var callManager
    @State private var showInternalRTC = false
    @AppStorage(CallRinger.soundEnabledKey) private var soundEnabled = true
    @AppStorage("calls.sipDestination") private var sipDestination = ""
    @Environment(\.openURL) private var openURL
    @State private var showSIPError = false

    private var sipURL: URL? {
        let address = sipDestination.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = #"\Asips?:[A-Za-z0-9_.+*-]+@[A-Za-z0-9.-]+(?::[0-9]{1,5})?\z"#
        guard address.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        return URL(string: address)
    }

    var body: some View {
        Form {
            Section("Internal RTC") {
                Button("Local Network Voice Test") { showInternalRTC = true }
            }
            Section("Call Screen Preview") {
                NavigationLink("Voice Call") { CallDesignPreview(video: false) }
                NavigationLink("Video Call") { CallDesignPreview(video: true) }
            }
            Section {
                Toggle("In-App Ringtone", isOn: $soundEnabled)
                    .onChange(of: soundEnabled) { _, enabled in
                        if !enabled { CallRinger.shared.stop() }
                    }
                Button("Play Ringtone Preview", systemImage: "speaker.wave.2") {
                    CallRinger.shared.previewSound()
                }
                .disabled(!soundEnabled)
            } footer: {
                Text("This controls Metrix’s in-app ring. iOS controls the CallKit ringtone.")
            }
            Section {
                TextField("sip:100@gateway.example", text: $sipDestination)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .accessibilityLabel("SIP destination")
                Button("Open in SIP App", systemImage: "phone.arrow.up.right") {
                    guard let sipURL else { return }
                    openURL(sipURL) { accepted in showSIPError = !accepted }
                }
                .disabled(sipURL == nil)
            } header: {
                Text("SIP Gateway")
            } footer: {
                Text("Enter a SIP address with a user and host. Your SIP app handles the call and any gateway sign-in.")
            }
        }
        .sheet(isPresented: $showInternalRTC) { InternalRTCView(manager: callManager) }
        .alert("SIP Address Could Not Be Opened", isPresented: $showSIPError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Install a SIP app that can open SIP addresses and configure your gateway there.")
        }
    }
}
