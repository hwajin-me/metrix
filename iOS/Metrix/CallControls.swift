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
            Button(hasOngoingCall ? "Join Call" : "Voice Call", systemImage: "phone") {
                startCall(video: false)
            }
            Button(hasOngoingCall ? "Join with Video" : "Video Call", systemImage: "video") {
                startCall(video: true)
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
    func callPresentation(_ callManager: CallManager) -> some View {
        fullScreenCover(isPresented: Binding(
            get: { callManager.hasActiveCall },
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
