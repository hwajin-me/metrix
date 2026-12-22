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

import SwiftUI
import UIKit
import PushKit

/// Where the homeserver sends this device's notifications, and the token
/// Apple gave the device to receive them.
@Observable
final class PushRegistration {
    /// The one the app delegate fills in and the app reads.
    static let shared = PushRegistration()

    /// no push gateway is built in. Notifications arrive with the
    /// app closed only once one is set in the Notifications settings.
    static let gatewayURL = ""

    /// Tells the gateway which of Apple's servers holds the device token:
    /// a debug build is signed for the sandbox, any other for production.
    static let appId: String = {
        #if DEBUG
        "us.myong.metrix.ios.dev"
        #else
        "us.myong.metrix.ios"
        #endif
    }()

    /// The device token, in hexadecimal, once Apple has given one.
    var deviceToken: String?

    /// Whether the homeserver has this device's pusher, so notifications
    /// arrive by themselves while the app is out of sight.
    var isDelivering = false
}

/// Receives the device token, which only an application delegate is told.
final class MetrixAppDelegate: NSObject, UIApplicationDelegate {
    private var voip: PKPushRegistry?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        guard CallPush.ringsClosedApp else { return true }
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        voip = registry
        registry.desiredPushTypes = [.voIP]
        return true
    }

    private var push: PushRegistration { .shared }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        push.deviceToken = deviceToken.map { byte in
            let hex = String(byte, radix: 16)
            return byte < 0x10 ? "0" + hex : hex
        }.joined()
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        // Messages still arrive while the app runs; with it closed, nothing
        // does until a later launch registers.
        push.deviceToken = nil
    }
}

// This token has no gateway pusher: only the decrypting extension forwards calls.
extension MetrixAppDelegate: @preconcurrency PKPushRegistryDelegate {
    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {}

    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType, completion: @escaping () -> Void) {
        CallCenter.shared.receivePush(payload.dictionaryPayload, mustReport: true, completion: completion)
    }

    @available(iOS 26.4, *)
    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingVoIPPushWith payload: PKPushPayload,
                      metadata: PKVoIPPushMetadata, withCompletionHandler completion: @escaping () -> Void) {
        CallCenter.shared.receivePush(payload.dictionaryPayload, mustReport: metadata.mustReport, completion: completion)
    }
}
