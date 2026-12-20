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

import LocalAuthentication
import SwiftUI
import UIKit

/// Metrix behind Face ID, Touch ID or the device passcode, when the user asks
/// for it: locked as it leaves the screen, unlocked on their face or code.
@Observable
final class AppLock {
    static let key = "security.requireDeviceAuthentication"

    private(set) var isLocked = UserDefaults.standard.bool(forKey: AppLock.key)
    private var isAuthenticating = false
    /// Asked at launch too, when Metrix starts locked.
    private var asksOnReturn = UserDefaults.standard.bool(forKey: AppLock.key)

    /// Locks, if the user has asked for the lock, as Metrix goes to the background.
    func lockIfEnabled() {
        guard UserDefaults.standard.bool(forKey: Self.key) else { return }
        isLocked = true
        asksOnReturn = true
    }

    /// Asks for the face or code as Metrix comes back from the background,
    /// once: the prompt itself makes Metrix inactive and active again, and a
    /// cancelled prompt must not come straight back.
    func returnedToForeground() async {
        guard asksOnReturn else { return }
        asksOnReturn = false
        await unlock()
    }

    /// Asks for the user's face, finger or passcode, and opens Metrix on it.
    func unlock() async {
        guard isLocked, !isAuthenticating else { return }
        // With the device's passcode removed nothing can be checked, and the
        // lock would keep its owner out for good.
        var problem: NSError?
        if !LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem),
           problem?.code == LAError.passcodeNotSet.rawValue {
            isLocked = false
            return
        }
        isAuthenticating = true
        defer { isAuthenticating = false }
        do {
            if try await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock your conversations.") {
                isLocked = false
            }
        } catch let error as LAError where [.systemCancel, .appCancel, .notInteractive].contains(error.code) {
            // Not the user's refusal: asked too early, as at launch, or cut
            // short by the system. Asked again when Metrix is next in front.
            asksOnReturn = true
        } catch {}
    }

    /// Whether the device can check its owner: a passcode at least.
    static var isAvailable: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    /// What the device checks its owner with, as the system names it.
    static var methodName: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
        return switch context.biometryType {
        case .faceID: "Face ID"
        case .touchID: "Touch ID"
        case .opticID: "Optic ID"
        default: "Passcode"
        }
    }

    /// The system's own prompt: biometrics, falling back to the passcode.
    static func authenticate(reason: String) async -> Bool {
        (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}

/// The cover in a window of its own above each of the app's windows, so
/// sheets and full-screen calls are hidden too: an overlay on the main view
/// sits below them.
final class AppLockWindows {
    private var windows: [UIWindow] = []
    /// The windows that had the keyboard, given it back as the cover goes.
    private var keyWindows: [UIWindow] = []
    /// Scenes whose app beneath is shut off.
    private var lockedScenes: Set<ObjectIdentifier> = []

    /// Covers every window of the app, a new one opened while locked too,
    /// and shuts the app beneath off once it is locked: a cover put up for
    /// the app switcher becomes the lock's as the lock comes on.
    func show(_ appLock: AppLock) {
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            let id = ObjectIdentifier(scene)
            let window = windows.first { $0.windowScene.map(ObjectIdentifier.init) == id } ?? {
                let window = AppLockWindow(windowScene: scene)
                window.windowLevel = .alert + 1
                let host = UIHostingController(rootView: AppLockCover(appLock: appLock))
                host.view.backgroundColor = .systemBackground
                host.view.accessibilityViewIsModal = true
                window.rootViewController = host
                window.isHidden = false
                windows.append(window)
                return window
            }()
            guard appLock.isLocked, !lockedScenes.contains(id) else { continue }
            // Nothing typed, read aloud or tapped reaches the app beneath. A
            // cover for the app switcher alone leaves the keyboard where it was.
            lockedScenes.insert(id)
            if let key = scene.keyWindow, !(key is AppLockWindow) { keyWindows.append(key) }
            for other in scene.windows where !(other is AppLockWindow) {
                other.endEditing(true)
                other.accessibilityElementsHidden = true
            }
            window.makeKeyAndVisible()
        }
    }

    func hide() {
        let scenes = windows.compactMap(\.windowScene)
        windows.forEach { $0.isHidden = true }
        windows = []
        lockedScenes = []
        for scene in scenes {
            for window in scene.windows { window.accessibilityElementsHidden = false }
        }
        // The windows that had the keyboard take it back.
        for window in keyWindows where !window.isHidden { window.makeKey() }
        keyWindows = []
    }
}

/// The window of the cover, which nothing is presented from.
final class AppLockWindow: UIWindow {}

/// What covers Metrix while it is locked, and in the app switcher.
struct AppLockCover: View {
    let appLock: AppLock

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.fill")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("Metrix Is Locked")
                .font(.title2.bold())
            if appLock.isLocked {
                Button("Unlock with \(AppLock.methodName)") {
                    Task { await appLock.unlock() }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }
}

/// The settings row that turns the lock on and off; either way takes the
/// user's face or code, so nobody holding an unlocked phone can switch it.
struct AppLockSettingsSection: View {
    @AppStorage(AppLock.key) private var requireAuthentication = false

    var body: some View {
        Section {
            Toggle("Require \(AppLock.methodName)", isOn: Binding(
                get: { requireAuthentication },
                set: { newValue in
                    Task {
                        let reason = newValue ? "Lock Metrix behind \(AppLock.methodName)." : "Stop locking Metrix."
                        if await AppLock.authenticate(reason: reason) {
                            requireAuthentication = newValue
                        }
                    }
                }
            ))
            .disabled(!AppLock.isAvailable)
        } header: {
            Text("Lock")
        } footer: {
            Text(AppLock.isAvailable
                 ? "Metrix locks whenever it leaves the screen, and hides your conversations in the app switcher."
                 : "Set a passcode for this device to lock Metrix.")
        }
    }
}
