// MacBackground.swift
//
// Keeping Metrix connected on the Mac when no window is up: opening at
// login, a menu bar item that stays when windows close, and keeping macOS
// from napping the app, which would hold back the sync and its
// notifications.

#if os(macOS)
import AppKit
import Observation
import RelayInterface
import RelayKit
import ServiceManagement
import SwiftUI

@MainActor
@Observable
final class MacBackground {
    static let shared = MacBackground()
    static let menuBarKey = "background.menuBar"
    static let noNapKey = "background.preventAppNap"

    /// Whether macOS opens Metrix at login, as System Settings has it.
    private(set) var opensAtLogin = SMAppService.mainApp.status == .enabled
    /// Why the last change to it failed.
    private(set) var loginProblem: String?
    /// macOS asks the person to allow it in System Settings first.
    var needsApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    var showsMenuBar: Bool {
        didSet { UserDefaults.standard.set(showsMenuBar, forKey: Self.menuBarKey) }
    }

    var preventsAppNap: Bool {
        didSet {
            UserDefaults.standard.set(preventsAppNap, forKey: Self.noNapKey)
            applyNap()
        }
    }

    @ObservationIgnored private var activity: (any NSObjectProtocol)?
    @ObservationIgnored private var isSignedIn = false

    private init() {
        let defaults = UserDefaults.standard
        showsMenuBar = defaults.object(forKey: Self.menuBarKey) as? Bool ?? true
        preventsAppNap = defaults.object(forKey: Self.noNapKey) as? Bool ?? true
    }

    // Only the app menu and ⌘Q use this path. Leave system termination alone.
    func handleQuitCommand() {
        if showsMenuBar {
            NSApp.hide(nil)
            return
        }

        let alert = NSAlert()
        alert.messageText = "Keep Metrix running in the background?"
        alert.informativeText = "You can reopen Metrix from the Dock. Quitting stops message sync and notifications."
        alert.addButton(withTitle: "Keep Running in Background")
        alert.addButton(withTitle: "Quit Metrix")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        switch alert.runModal() {
        case .alertFirstButtonReturn: NSApp.hide(nil)
        case .alertSecondButtonReturn: NSApp.terminate(nil)
        default: break
        }
    }

    func setOpensAtLogin(_ isOn: Bool) {
        loginProblem = nil
        do {
            if isOn { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            loginProblem = error.localizedDescription
        }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }

    func refreshLoginStatus() {
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Told whether an account is signed in: only then is there a sync to
    /// keep awake.
    func signedIn(_ isSignedIn: Bool) {
        self.isSignedIn = isSignedIn
        applyNap()
    }

    private func applyNap() {
        let wanted = preventsAppNap && isSignedIn
        if wanted, activity == nil {
            // Not the user's work, nor keeping the Mac awake: only the app
            // running at its pace while hidden or behind other windows.
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.automaticTerminationDisabled, .suddenTerminationDisabled, .background],
                reason: "Receiving Matrix messages")
        } else if !wanted, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }
}

/// In the Devices & Sync settings, on the Mac.
struct MacBackgroundSection: View {
    @Bindable private var background = MacBackground.shared

    var body: some View {
        Section {
            Toggle("Open at Login", isOn: Binding(
                get: { background.opensAtLogin },
                set: { background.setOpensAtLogin($0) }))
            if background.needsApproval {
                Button("Allow in System Settings\u{2026}") { SMAppService.openSystemSettingsLoginItems() }
            }
            if let problem = background.loginProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }
            Toggle("Show in Menu Bar", isOn: $background.showsMenuBar)
            Toggle("Keep Receiving When Hidden", isOn: $background.preventsAppNap)
        } header: {
            Text("Background")
        } footer: {
            Text("Metrix stays connected after you close its windows, until you quit it. Keep Receiving When Hidden stops macOS from slowing Metrix down while it is out of sight, so messages and notifications arrive at once.")
        }
        .onAppear { background.refreshLoginStatus() }
    }
}

/// The menu bar item: unread conversations, and a way back to the window.
struct MetrixMenuBarContent: View {
    let service: any MatrixServiceProtocol
    let open: () -> Void
    let openRoom: (String) -> Void

    var body: some View {
        let unread = service.rooms
            .filter { !$0.isSpace && !$0.isMuted && ($0.notificationCount > 0 || $0.isMarkedUnread) }
            .sorted { ($0.lastMessageTimestamp ?? .distantPast) > ($1.lastMessageTimestamp ?? .distantPast) }
        Button("Open Metrix", action: open)
        Divider()
        if unread.isEmpty {
            Text("No Unread Messages")
        } else {
            Section("Unread") {
                ForEach(unread.prefix(8)) { room in
                    Button {
                        openRoom(room.id)
                    } label: {
                        Text(room.notificationCount > 0 ? "\(room.name) (\(room.notificationCount))" : room.name)
                    }
                }
            }
        }
        Divider()
        Button("Refresh") { Task { await service.refreshNow() } }
        Divider()
        Button("Quit Metrix") { NSApp.terminate(nil) }
    }
}

/// The menu bar icon, with a dot while anything is unread.
struct MetrixMenuBarLabel: View {
    let service: any MatrixServiceProtocol

    var body: some View {
        let hasUnread = service.rooms.contains { !$0.isSpace && !$0.isMuted && $0.notificationCount > 0 }
        Image(systemName: hasUnread ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
            .accessibilityLabel(hasUnread ? "Metrix, unread messages" : "Metrix")
    }
}
#endif
