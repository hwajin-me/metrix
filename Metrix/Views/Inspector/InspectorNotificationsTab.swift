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

/// The Notifications tab of the timeline inspector, showing per-room notification settings.
struct InspectorNotificationsTab: View {
    let viewModel: TimelineInspectorViewModel

    var body: some View {
        Form {
            if viewModel.isLoadingNotifications {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
            } else {
                notificationContent
            }
        }
        .formStyle(.grouped)
        .task {
            await viewModel.loadNotificationSettings()
        }
    }

    // MARK: - Content

    private var notificationContent: some View {
        Group {
            modeSection
            defaultSection
        }
    }

    // MARK: - Mode Selection

    private var modeSection: some View {
        Section {
            ForEach(
                RoomNotificationMode.allCases.enumerated(),
                id: \.element
            ) { index, mode in
                NotificationModeRow(
                    mode: mode,
                    isSelected: viewModel.roomNotificationMode == mode,
                    action: { viewModel.setNotificationMode(mode) }
                )
            }
        } header: {
            Label("Notification Level", systemImage: "bell")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Default Section

    private var defaultSection: some View {
        Section {
            if viewModel.isNotificationDefault {
                Label("Using default settings", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack {
                    Text("Custom override active")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Restore Default") {
                        viewModel.restoreDefaultNotifications()
                    }
                    .controlSize(.small)
                }
            }
        } header: {
            Label("Default", systemImage: "arrow.uturn.backward.circle")
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Notification Mode Row

private struct NotificationModeRow: View {
    let mode: RoomNotificationMode
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: mode.icon)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 1) {
                    Text(mode.label)

                    Text(mode.description)
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

extension RoomNotificationMode {
    fileprivate var description: String {
        switch self {
        case .allMessages: "Get notified for every message"
        case .mentionsAndKeywordsOnly: "Only when you are mentioned"
        case .mute: "No notifications from this room"
        }
    }
}

#Preview {
    InspectorNotificationsTab(viewModel: .preview())
        .environment(\.matrixService, PreviewMatrixService())
        .frame(width: 280, height: 600)
}
