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

/// A Form section that displays notification mode controls for a space.
///
/// Allows the user to choose between All Messages, Mentions Only, or Mute
/// for the space room itself. The selection is persisted via the Matrix
/// push rules system through ``MatrixServiceProtocol``.
struct SpaceNotificationSection: View {
    @Environment(\.matrixService) private var matrixService
    @Environment(\.errorReporter) private var errorReporter
    @State private var lastChange: Task<Void, Never>?

    let spaceId: String
    @Binding var notificationMode: RoomNotificationMode?
    @State private var notificationGeneration = 0
    @Binding var isLoading: Bool

    var body: some View {
        Section("Notifications") {
            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
            } else {
                ForEach(RoomNotificationMode.allCases, id: \.self) { mode in
                    NotificationModeRow(
                        mode: mode,
                        isSelected: notificationMode == mode,
                        isSpace: true,
                        action: { setMode(mode) }
                    )
                }

                if notificationMode != nil {
                    Button("Restore Default", systemImage: "arrow.uturn.backward") {
                        restoreDefault()
                    }
                }
            }
        }
    }

    private func setMode(_ mode: RoomNotificationMode) {
        change(to: mode) { try await $0.setRoomNotificationMode(roomId: spaceId, mode: mode) }
    }

    private func restoreDefault() {
        change(to: nil) { try await $0.restoreDefaultRoomNotificationMode(roomId: spaceId) }
    }

    private func change(to mode: RoomNotificationMode?, _ send: @escaping (any MatrixServiceProtocol) async throws -> Void) {
        notificationGeneration += 1
        let generation = notificationGeneration
        let previousMode = notificationMode
        notificationMode = mode
        // In the order chosen: sent at once, the older could arrive last.
        let before = lastChange
        lastChange = Task {
            await before?.value
            do {
                try await send(matrixService)
            } catch {
                errorReporter.report(.notificationSettingsFailed(error.readableDescription))
                guard generation == notificationGeneration else { return }
                notificationMode = previousMode
            }
        }
    }
}

// MARK: - Previews

#Preview {
    Form {
        SpaceNotificationSection(
            spaceId: "!space-work:matrix.org",
            notificationMode: .constant(.allMessages),
            isLoading: .constant(false)
        )
    }
    .formStyle(.grouped)
    .environment(\.matrixService, PreviewMatrixService())
    .frame(width: 600, height: 300)
}

#Preview("Muted") {
    Form {
        SpaceNotificationSection(
            spaceId: "!space-work:matrix.org",
            notificationMode: .constant(.mute),
            isLoading: .constant(false)
        )
    }
    .formStyle(.grouped)
    .environment(\.matrixService, PreviewMatrixService())
    .frame(width: 600, height: 300)
}
