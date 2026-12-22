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

// MultiParamListeners.swift
// RelayKit
//
// SPDX-License-Identifier: Apache-2.0

/// Adapter for the `SendQueueRoomUpdateListener` protocol which has
/// two parameters (`roomId` and `update`) and cannot be handled by
/// the generic ``SDKListener``.
final class SendQueueUpdateListenerAdapter: SendQueueRoomUpdateListener, @unchecked Sendable {
    private let closure: @Sendable (String, RoomSendQueueUpdate) -> Void

    /// Creates a send queue update listener adapter.
    ///
    /// - Parameter closure: A closure called with the room ID and update.
    init(_ closure: @escaping @Sendable (String, RoomSendQueueUpdate) -> Void) {
        self.closure = closure
    }

    nonisolated func onUpdate(roomId: String, update: RoomSendQueueUpdate) {
        closure(roomId, update)
    }
}

/// Adapter for the `RoomAccountDataListener` protocol which has
/// two parameters (`event` and `roomId`).
final class RoomAccountDataListenerAdapter: RoomAccountDataListener, @unchecked Sendable {
    private let closure: @Sendable (RoomAccountDataEvent, String) -> Void

    /// Creates a room account data listener adapter.
    ///
    /// - Parameter closure: A closure called with the event and room ID.
    init(_ closure: @escaping @Sendable (RoomAccountDataEvent, String) -> Void) {
        self.closure = closure
    }

    nonisolated func onChange(event: RoomAccountDataEvent, roomId: String) {
        closure(event, roomId)
    }
}


/// Adapter for the `SyncNotificationListener` protocol which has two
/// parameters (`notification` and `roomId`).
final class SyncNotificationListenerAdapter: SyncNotificationListener, @unchecked Sendable {
    private let closure: @Sendable (NotificationItem, String) -> Void

    /// - Parameter closure: A closure called with the notification and room ID.
    init(_ closure: @escaping @Sendable (NotificationItem, String) -> Void) {
        self.closure = closure
    }

    nonisolated func onNotification(notification: NotificationItem, roomId: String) {
        closure(notification, roomId)
    }
}

/// SDK callbacks hop to the service actor before changing session state.
final class SessionAuthDelegate: ClientDelegate, @unchecked Sendable {
    let callback: @Sendable (Bool) -> Void
    init(_ callback: @escaping @Sendable (Bool) -> Void) { self.callback = callback }
    func didReceiveAuthError(isSoftLogout: Bool) { callback(isSoftLogout) }
    func onBackgroundTaskErrorReport(taskName: String, error: BackgroundTaskFailureReason) {}
}
