// MacUpdates.swift
//
// Looks for a newer Metrix once a day, and when asked. Never with a modal
// alert: behind a hidden app nobody answers one, and until then nothing else
// on the main actor runs, the sync included.

#if os(macOS)
import AppKit
import Observation
import UserNotifications

@MainActor
@Observable
final class MacUpdates {
    static let shared = MacUpdates()
    static let automaticKey = "automaticallyChecksForMacUpdates"
    static let lastCheckKey = "lastMacUpdateCheck"
    static let announcedKey = "announcedMacUpdate"
    nonisolated static let notificationIdentifier = "metrix-update"

    struct Release: Equatable {
        let tag: String
        var version: String { String(tag.dropFirst()) }
        var page: URL { URL(string: "https://github.com/hwajin-me/homebrew-tap/releases/tag/metrix-\(tag)")! }

        /// Only `v1.2.3-4`: the tag becomes part of an address.
        init?(tag: String) {
            guard tag.wholeMatch(of: /v[0-9]+\.[0-9]+\.[0-9]+-[0-9]+/) != nil else { return nil }
            self.tag = tag
        }

        func isNewer(than installed: String) -> Bool {
            version.compare(installed, options: .numeric) == .orderedDescending
        }
    }

    enum Answer: Equatable { case available(Release), upToDate, failed }

    /// A newer release, offered in the app menu until it is installed.
    private(set) var available: Release?
    private(set) var isChecking = false
    var isAutomatic: Bool {
        didSet {
            defaults.set(isAutomatic, forKey: Self.automaticKey)
            if loop != nil || isAutomatic { begin() }
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let installed: String?
    @ObservationIgnored private let latest: @MainActor () async throws -> String
    /// Tells of an answer without waiting for the person.
    @ObservationIgnored private let notify: @MainActor (Answer) -> Void
    @ObservationIgnored private var loop: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, installed: String? = MacUpdates.installedVersion,
         latest: @escaping @MainActor () async throws -> String = MacUpdates.latestTag,
         notify: @escaping @MainActor (Answer) -> Void = MacUpdates.postNotification) {
        self.defaults = defaults
        self.installed = installed
        self.latest = latest
        self.notify = notify
        isAutomatic = defaults.object(forKey: Self.automaticKey) as? Bool ?? true
    }

    func begin() {
        loop?.cancel()
        loop = nil
        guard isAutomatic, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkIfDue()
                do { try await Task.sleep(for: .seconds(3_600), tolerance: .seconds(600)) } catch { return }
            }
        }
    }

    /// The daily check: silent unless there is something new, and then only once.
    func checkIfDue(now: Date = .now) async {
        guard now.timeIntervalSince1970 - defaults.double(forKey: Self.lastCheckKey) >= 86_400,
              case .available(let release) = await check(now: now),
              defaults.string(forKey: Self.announcedKey) != release.tag else { return }
        defaults.set(release.tag, forKey: Self.announcedKey)
        notify(.available(release))
    }

    /// Asked for in the menu: always answers, in the window there is.
    func checkNow() async {
        guard let answer = await check() else { return }
        guard let window = [NSApp.keyWindow, MainWindow.window].compactMap({ $0 }).first(where: \.isVisible) else {
            notify(answer)
            return
        }
        let alert = NSAlert()
        let text = Self.text(of: answer)
        alert.messageText = text.title
        alert.informativeText = text.body
        guard case .available(let release) = answer else {
            await alert.beginSheetModal(for: window)
            return
        }
        alert.addButton(withTitle: String(localized: "View Release"))
        alert.addButton(withTitle: String(localized: "Later"))
        if await alert.beginSheetModal(for: window) == .alertFirstButtonReturn { NSWorkspace.shared.open(release.page) }
    }

    /// `nil` while another check runs.
    private func check(now: Date = .now) async -> Answer? {
        guard !isChecking else { return nil }
        isChecking = true
        defer { isChecking = false }
        guard let installed, let tag = try? await latest(), let release = Release(tag: tag) else { return .failed }
        defaults.set(now.timeIntervalSince1970, forKey: Self.lastCheckKey)
        available = release.isNewer(than: installed) ? release : nil
        return available.map(Answer.available) ?? .upToDate
    }

    // MARK: - Defaults

    static var installedVersion: String? {
        guard let info = Bundle.main.infoDictionary, let version = info["CFBundleShortVersionString"] as? String,
              let build = info["CFBundleVersion"] as? String else { return nil }
        return "\(version)-\(build)"
    }

    static func latestTag() async throws -> String {
        struct Feed: Decodable { let tag_name: String }
        let feed = URL(string: "https://raw.githubusercontent.com/hwajin-me/homebrew-tap/main/updates/metrix.json")!
        let (data, response) = try await URLSession.shared.data(from: feed)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Feed.self, from: data).tag_name
    }

    private static func text(of answer: Answer) -> (title: String, body: String) {
        switch answer {
        case .available(let release): (String(localized: "A Metrix update is available."), release.version)
        case .upToDate: (String(localized: "Metrix is up to date."), "")
        case .failed: (String(localized: "Could not check for updates."), "")
        }
    }

    static func postNotification(_ answer: Answer) {
        let content = UNMutableNotificationContent()
        (content.title, content.body) = text(of: answer)
        if case .available(let release) = answer { content.userInfo = ["release": release.tag] }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: notificationIdentifier, content: content, trigger: nil))
    }
}
#endif
