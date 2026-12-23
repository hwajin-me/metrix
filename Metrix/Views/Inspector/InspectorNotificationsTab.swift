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
                    .padding(.vertical, UIArea.info.gap(40))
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

    @ViewBuilder
    private var notificationContent: some View {
        Section {
            ForEach(RoomNotificationMode.allCases, id: \.self) { mode in
                NotificationModeRow(
                    mode: mode,
                    isSelected: viewModel.roomNotificationMode == mode,
                    action: { viewModel.setNotificationMode(mode) }
                )
            }
        } header: {
            Text("Notify Me About")
        } footer: {
            if viewModel.isNotificationDefault {
                Text("This conversation follows your default.")
            }
        }
        AlertChoiceSection(target: .room(viewModel.roomId))
        FocusListShortcut(target: .room(viewModel.roomId))
        if !viewModel.isNotificationDefault {
            Section {
                Button("Restore Default", systemImage: "arrow.uturn.backward") {
                    viewModel.restoreDefaultNotifications()
                }
            }
        }
    }
}

// MARK: - Notification Mode Row

/// One way to be notified, checked when it is the chosen one.
struct NotificationModeRow: View {
    let mode: RoomNotificationMode
    let isSelected: Bool
    var isSpace = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: UIArea.info.gap(12)) {
                Image(systemName: mode.icon)
                    .font(.title3)
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .frame(width: UIArea.info.size(24))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(mode.label)
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)

                if isSelected {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 2)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var detail: LocalizedStringKey {
        switch mode {
        case .allMessages: isSpace ? "Every message in this space" : "Every message"
        case .mentionsAndKeywordsOnly: "Only mentions of you and your keywords"
        case .mute: isSpace ? "Nothing from this space" : "Nothing from this conversation"
        }
    }
}

#Preview {
    InspectorNotificationsTab(viewModel: .preview())
        .environment(\.matrixService, PreviewMatrixService())
        .frame(width: 280, height: 600)
}
