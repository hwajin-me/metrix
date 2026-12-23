// DeviceApproval.swift
//
// Lets the devices of one iCloud account approve each other. A device that
// signs in to the account is not trusted until another device verifies it; with
// this on, the two compare their emoji through iCloud instead of through a
// person, and a verified device approves a new one without anyone at it.
//
// iCloud only stands in for the person who would compare the emoji. A new
// device announces itself there, the two post a digest of the emoji each shows,
// and each approves only when the other's digest is the same: a server or a
// proxy in between would give the two different emoji. Nothing secret goes
// to iCloud, only a digest of seven emoji that is useless a few minutes later.

import CryptoKit
import Foundation
import Observation
import os
import RelayInterface
import SwiftUI

/// What the devices leave each other in iCloud's store.
struct DeviceApprovalChannel {
    enum Side: String {
        case new, old
        var other: Side { self == .new ? .old : .new }
    }

    static let enabledKey = "deviceApproval.on"
    /// How long what a device left stays good.
    static let lifetime: TimeInterval = 600

    let cloud: any SettingsCloud
    let userId: String
    var now: () -> Date = { Date() }

    var isOn: Bool {
        cloud.flush()
        return cloud.value(Self.enabledKey) as? Bool ?? false
    }

    func turn(on value: Bool) {
        if value { cloud.put(true, Self.enabledKey) } else { cloud.delete(Self.enabledKey) }
        cloud.flush()
    }

    /// The new device says it is asking: its own ID is what the others check.
    @discardableResult
    func announce(deviceId: String) -> String {
        let flowId = UUID().uuidString
        put(.new, deviceId, flowId: flowId, sas: nil)
        return flowId
    }

    func announcedFlowId(deviceId: String) -> String? {
        record(.new, deviceId)?["flowId"] as? String
    }

    /// Whether the device asked in the last minutes.
    func isAnnounced(deviceId: String) -> Bool {
        announcedFlowId(deviceId: deviceId) != nil
    }

    /// Leaves a digest of the emoji this side shows.
    func post(_ side: Side, deviceId: String, flowId: String, sas: String) {
        put(side, deviceId, flowId: flowId, sas: sas)
    }

    /// The digest the given side left, if it is current.
    func sas(of side: Side, deviceId: String, flowId: String) -> String? {
        guard let value = record(side, deviceId),
              value["flowId"] as? String == flowId else { return nil }
        return value["sas"] as? String
    }

    func clear(deviceId: String) {
        for side in [Side.new, .old] { cloud.delete(key(side, deviceId)) }
        cloud.flush()
    }

    /// What two devices that see the same emoji both work out, and nobody else.
    static func digest(userId: String, newDeviceId: String, flowId: String, symbols: [String]) -> String {
        let text = (["metrix.sas.v2", userId, newDeviceId, flowId] + symbols).joined(separator: "|")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func key(_ side: Side, _ deviceId: String) -> String {
        // Hashed: the store's keys are not for reading.
        let name = SHA256.hash(data: Data("\(userId)|\(deviceId)".utf8)).prefix(12)
            .map { String(format: "%02x", $0) }.joined()
        return "deviceApproval.\(side.rawValue).\(name)"
    }

    private func put(_ side: Side, _ deviceId: String, flowId: String, sas: String?) {
        var value: [String: Any] = ["t": now().timeIntervalSince1970, "flowId": flowId]
        if let sas { value["sas"] = sas }
        cloud.put(value, key(side, deviceId))
        cloud.flush()
    }

    private func record(_ side: Side, _ deviceId: String) -> [String: Any]? {
        cloud.flush()
        guard let value = cloud.value(key(side, deviceId)) as? [String: Any],
              let time = value["t"] as? Double else { return nil }
        let age = now().timeIntervalSince1970 - time
        // Not from the future either: a clock that is far off cannot approve.
        guard age >= -60, age <= Self.lifetime else { return nil }
        return value
    }
}

/// Runs one device's side of an approval against a verification view model.
@MainActor
struct DeviceApprovalFlow {
    let channel: DeviceApprovalChannel
    let side: DeviceApprovalChannel.Side
    let newDeviceId: String
    let flowId: String
    var wait: Duration = .milliseconds(500)
    var timeout: Duration = .seconds(180)

    enum Outcome: Equatable { case approved, refused, timedOut }

    /// Follows the flow until the view model is done: posts the digest of the
    /// emoji it shows, approves when the other side's is the same, and refuses
    /// when it is not.
    func run(_ model: any SessionVerificationViewModelProtocol) async -> Outcome {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var posted = false
        var decided = false
        while clock.now < deadline, !Task.isCancelled {
            guard channel.isOn else {
                await model.cancelVerification()
                return .refused
            }
            switch model.state {
            case .verified:
                return .approved
            case .cancelled, .failed:
                return decided ? .refused : .timedOut
            case .showingEmojis where !decided:
                let mine = DeviceApprovalChannel.digest(
                    userId: channel.userId, newDeviceId: newDeviceId, flowId: flowId, symbols: model.emojis.map(\.symbol)
                )
                if !posted {
                    channel.post(side, deviceId: newDeviceId, flowId: flowId, sas: mine)
                    posted = true
                }
                if let theirs = channel.sas(of: side.other, deviceId: newDeviceId, flowId: flowId) {
                    decided = true
                    if theirs == mine {
                        guard channel.isOn, !Task.isCancelled else {
                            await model.cancelVerification()
                            return .refused
                        }
                        await model.approveVerification()
                    } else {
                        await model.declineVerification()
                        return .refused
                    }
                }
            default:
                break
            }
            try? await Task.sleep(for: wait)
        }
        await model.cancelVerification()
        return .timedOut
    }
}

@MainActor
@Observable
final class DeviceApproval {
    static let shared = DeviceApproval()

    /// Whether this build may use iCloud.
    private(set) var isAvailable: Bool
    private(set) var isOn: Bool
    /// The last device approved or approving this one, for the setting's own line.
    private(set) var lastApproval: (deviceId: String, date: Date)?

    @ObservationIgnored private let cloud: any SettingsCloud
    @ObservationIgnored private var lastAttempt: Date?
    @ObservationIgnored private var busy = false
    private static let logger = Logger(subsystem: "us.myong.metrix", category: "DeviceApproval")
    /// Between two tries of a new device that was not approved.
    private static let retryAfter: TimeInterval = 300

    init(cloud: any SettingsCloud = NSUbiquitousKeyValueStore.default) {
        self.cloud = cloud
        isAvailable = cloud.flush()
        isOn = (cloud.value(DeviceApprovalChannel.enabledKey) as? Bool) ?? false
    }

    func turn(on value: Bool, userId: String?) {
        guard let userId else { return }
        DeviceApprovalChannel(cloud: cloud, userId: userId).turn(on: value)
        isOn = value
    }

    /// For as long as someone is signed in: approves a new device of the same
    /// account that asks, and, while this device is not verified, asks.
    func run(service: any MatrixServiceProtocol) async {
        while !Task.isCancelled {
            guard let userId = service.userId(), let deviceId = service.deviceId() else {
                try? await Task.sleep(for: .seconds(20))
                continue
            }
            let channel = DeviceApprovalChannel(cloud: cloud, userId: userId)
            let on = channel.isOn
            if on != isOn { isOn = on }
            if on, !busy {
                if service.isSessionVerified {
                    if let request = service.pendingVerificationRequest {
                        await approve(request, service: service, channel: channel, ownDevice: deviceId)
                    }
                } else if service.hasCheckedVerificationState, canAsk() {
                    await ask(service: service, channel: channel, deviceId: deviceId)
                }
            }
            await wait(for: service, seconds: 20)
        }
    }

    /// Until another device asks, which needs an answer at once, or `seconds`
    /// went by. Asking iCloud each second would wake the device for nothing.
    private func wait(for service: any MatrixServiceProtocol, seconds: Int) async {
        let verified = service.isSessionVerified
        let checked = service.hasCheckedVerificationState
        for _ in 0..<seconds {
            do { try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(500)) } catch { return }
            // Its announcement in iCloud may come after the request itself:
            // looked for each second while one waits.
            if isOn, service.pendingVerificationRequest != nil { return }
            if service.isSessionVerified != verified || service.hasCheckedVerificationState != checked { return }
        }
    }

    private func canAsk() -> Bool {
        guard let lastAttempt else { return true }
        return Date().timeIntervalSince(lastAttempt) > Self.retryAfter
    }

    /// A verified device: takes the request of a new one that announced itself
    /// in iCloud. Any other request stays for the person to answer.
    private func approve(
        _ request: IncomingVerificationRequest, service: any MatrixServiceProtocol,
        channel: DeviceApprovalChannel, ownDevice: String
    ) async {
        guard request.senderId == channel.userId, request.deviceId != ownDevice,
              let flowId = channel.announcedFlowId(deviceId: request.deviceId) else { return }
        busy = true
        defer { busy = false }
        service.pendingVerificationRequest = nil
        guard let model = try? await service.makeSessionVerificationViewModel(acceptingIncomingRequest: true) else { return }
        let outcome = await DeviceApprovalFlow(channel: channel, side: .old, newDeviceId: request.deviceId, flowId: flowId).run(model)
        Self.logger.info("\(outcome == .approved ? "Approved a new device through iCloud" : "Did not approve a new device", privacy: .public)")
        if outcome == .approved { lastApproval = (request.deviceId, Date()) }
    }

    /// An unverified device: announces itself and asks the others to verify it.
    private func ask(service: any MatrixServiceProtocol, channel: DeviceApprovalChannel, deviceId: String) async {
        busy = true
        lastAttempt = Date()
        defer {
            busy = false
            channel.clear(deviceId: deviceId)
        }
        let flowId = channel.announce(deviceId: deviceId)
        guard let model = try? await service.makeSessionVerificationViewModel(acceptingIncomingRequest: false) else { return }
        // The answer to whether other devices are verified comes a moment later.
        try? await Task.sleep(for: .seconds(1))
        guard model.hasOtherDevices else { return }
        await model.requestVerification()
        let outcome = await DeviceApprovalFlow(channel: channel, side: .new, newDeviceId: deviceId, flowId: flowId).run(model)
        Self.logger.info("\(outcome == .approved ? "This device was approved through iCloud" : "This device was not approved through iCloud", privacy: .public)")
        if outcome == .approved { lastApproval = (deviceId, Date()) }
    }
}

/// In the Devices & Sync settings, under the iCloud sections.
struct DeviceApprovalSection: View {
    @Environment(\.matrixService) private var matrixService
    private var approval = DeviceApproval.shared

    var body: some View {
        Section {
            Toggle("Approve New Devices with iCloud", isOn: Binding(
                get: { approval.isOn },
                set: { approval.turn(on: $0, userId: matrixService.userId()) }
            ))
            .disabled(!approval.isAvailable && !approval.isOn)
            if let last = approval.lastApproval {
                LabeledContent("Last Approval") {
                    Text(last.date, format: .relative(presentation: .named))
                }
            }
        } footer: {
            Text(approval.isAvailable
                 ? "A new device you sign in to this account is trusted without comparing emoji, once another of your devices that is signed in to the same iCloud account has seen the same emoji. This applies to all your devices at once. Anyone who can sign in to both your Matrix account and your iCloud account could add a device this way: turn it off if you do not trust either."
                 : "This build of Metrix was not signed for iCloud.")
        }
    }
}
