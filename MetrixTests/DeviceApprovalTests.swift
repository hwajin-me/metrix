// SPDX-License-Identifier: Apache-2.0

import Foundation
import Observation
import RelayInterface
import Testing
@testable import Metrix

@MainActor
struct DeviceApprovalTests {
    final class Cloud: SettingsCloud {
        var store: [String: Any] = [:]
        func value(_ key: String) -> Any? { store[key] }
        func put(_ value: Any, _ key: String) { store[key] = value }
        func delete(_ key: String) { store[key] = nil }
        func flush() -> Bool { true }
        var keys: [String] { Array(store.keys) }
    }

    @Observable
    final class Model: SessionVerificationViewModelProtocol {
        var state: VerificationState = .idle
        var emojis: [VerificationEmoji] = []
        var hasOtherDevices = true
        var approved = 0
        var declined = 0
        var cancelled = 0
        func requestVerification() async {}
        func approveVerification() async { approved += 1; state = .verified }
        func declineVerification() async { declined += 1; state = .cancelled }
        func cancelVerification() async { cancelled += 1; state = .cancelled }
        func resetToIdle() {}
        func startRecoveryKeyEntry() {}
        func submitRecoveryKey(_ key: String) async {}

        func show(_ symbols: [String]) {
            emojis = symbols.enumerated().map { VerificationEmoji(id: $0.offset, symbol: $0.element, label: $0.element) }
            state = .showingEmojis
        }
    }

    private let user = "@ann:example.org"
    private let seen = ["🐶", "🔥", "🎩", "🌲", "🍕", "🚀", "🔑"]

    private func channel(_ cloud: Cloud, at date: @escaping () -> Date = { Date() }) -> DeviceApprovalChannel {
        DeviceApprovalChannel(cloud: cloud, userId: user, now: date)
    }

    /// A channel with approval turned on, as a running flow needs.
    private func onChannel(_ cloud: Cloud, at date: @escaping () -> Date = { Date() }) -> DeviceApprovalChannel {
        let channel = channel(cloud, at: date)
        channel.turn(on: true)
        return channel
    }

    @Test func aNewDeviceIsKnownForTenMinutes() {
        let cloud = Cloud()
        var time = Date(timeIntervalSince1970: 1_000_000)
        let channel = channel(cloud) { time }
        #expect(!channel.isAnnounced(deviceId: "NEW"))
        channel.announce(deviceId: "NEW")
        #expect(channel.isAnnounced(deviceId: "NEW"))
        #expect(!channel.isAnnounced(deviceId: "OTHER"))
        time += 599
        #expect(channel.isAnnounced(deviceId: "NEW"))
        time += 2
        #expect(!channel.isAnnounced(deviceId: "NEW"))
    }

    @Test func aRecordFromTheFutureCountsForNothing() {
        let cloud = Cloud()
        var time = Date(timeIntervalSince1970: 1_000_000)
        let channel = channel(cloud) { time }
        time += 3600
        channel.announce(deviceId: "NEW")
        time -= 3600
        #expect(!channel.isAnnounced(deviceId: "NEW"))
    }

    @Test func theStoreHoldsNoIDsInItsKeys() {
        let cloud = Cloud()
        let channel = channel(cloud)
        channel.announce(deviceId: "SECRETDEVICE")
        #expect(cloud.keys.allSatisfy { !$0.contains("SECRETDEVICE") && !$0.contains("ann") })
        channel.clear(deviceId: "SECRETDEVICE")
        #expect(cloud.keys.isEmpty)
    }

    @Test func theSwitchLivesInTheStore() {
        let cloud = Cloud()
        let channel = channel(cloud)
        #expect(!channel.isOn)
        channel.turn(on: true)
        #expect(channel.isOn)
        channel.turn(on: false)
        #expect(!channel.isOn)
    }

    @Test func theDigestTellsTheEmojiAndTheDeviceApart() {
        let base = DeviceApprovalChannel.digest(userId: user, newDeviceId: "NEW", flowId: "FLOW", symbols: seen)
        #expect(base == DeviceApprovalChannel.digest(userId: user, newDeviceId: "NEW", flowId: "FLOW", symbols: seen))
        #expect(base != DeviceApprovalChannel.digest(userId: user, newDeviceId: "NEW", flowId: "FLOW", symbols: seen.reversed()))
        #expect(base != DeviceApprovalChannel.digest(userId: user, newDeviceId: "ANOTHER", flowId: "FLOW", symbols: seen))
        #expect(base != DeviceApprovalChannel.digest(userId: "@bob:example.org", newDeviceId: "NEW", flowId: "FLOW", symbols: seen))
    }

    @Test func recordsFromAnotherFlowAreRejected() async {
        let cloud = Cloud()
        let channel = onChannel(cloud)
        let digest = DeviceApprovalChannel.digest(userId: user, newDeviceId: "NEW", flowId: "FLOW", symbols: seen)
        #expect(digest != DeviceApprovalChannel.digest(userId: user, newDeviceId: "NEW", flowId: "OTHER", symbols: seen))
        channel.post(.new, deviceId: "NEW", flowId: "OTHER", sas: digest)
        #expect(channel.sas(of: .new, deviceId: "NEW", flowId: "FLOW") == nil)
        let model = Model()
        model.show(seen)
        let outcome = await DeviceApprovalFlow(
            channel: channel, side: .old, newDeviceId: "NEW", flowId: "FLOW",
            wait: .milliseconds(5), timeout: .milliseconds(100)
        ).run(model)
        #expect(outcome == .timedOut)
        #expect(model.approved == 0)
    }

    private func flow(_ channel: DeviceApprovalChannel, _ side: DeviceApprovalChannel.Side) -> DeviceApprovalFlow {
        DeviceApprovalFlow(channel: channel, side: side, newDeviceId: "NEW", flowId: "FLOW", wait: .milliseconds(5), timeout: .seconds(30))
    }

    @Test func twoDevicesThatSeeTheSameEmojiApproveEachOther() async {
        let cloud = Cloud()
        let channel = onChannel(cloud)
        let old = Model(), new = Model()
        old.show(seen)
        new.show(seen)
        async let a = flow(channel, .old).run(old)
        async let b = flow(channel, .new).run(new)
        let (outcomeOld, outcomeNew) = await (a, b)
        #expect(outcomeOld == .approved && outcomeNew == .approved)
        #expect(old.approved == 1 && new.approved == 1)
        #expect(old.declined == 0 && new.declined == 0)
    }

    @Test func differentEmojiAreRefusedOnBothSides() async {
        let cloud = Cloud()
        let channel = onChannel(cloud)
        let old = Model(), new = Model()
        old.show(seen)
        new.show(seen.reversed())
        async let a = flow(channel, .old).run(old)
        async let b = flow(channel, .new).run(new)
        let (outcomeOld, outcomeNew) = await (a, b)
        #expect(outcomeOld == .refused || outcomeNew == .refused)
        #expect(old.approved == 0 && new.approved == 0)
        #expect(old.declined + new.declined >= 1)
    }

    @Test func noAnswerFromTheOtherDeviceApprovesNothing() async {
        let cloud = Cloud()
        let model = Model()
        model.show(seen)
        let outcome = await DeviceApprovalFlow(
            channel: onChannel(cloud), side: .old, newDeviceId: "NEW", flowId: "FLOW", wait: .milliseconds(5), timeout: .milliseconds(100)
        ).run(model)
        #expect(outcome == .timedOut)
        #expect(model.approved == 0)
        #expect(model.cancelled == 1)
    }

    @Test func approvalTurnedOffApprovesNothing() async {
        let cloud = Cloud()
        let channel = channel(cloud)
        let model = Model()
        model.show(seen)
        channel.post(.new, deviceId: "NEW", flowId: "FLOW", sas: DeviceApprovalChannel.digest(userId: user, newDeviceId: "NEW", flowId: "FLOW", symbols: seen))
        let outcome = await flow(channel, .old).run(model)
        #expect(outcome == .refused)
        #expect(model.approved == 0)
    }

    @Test func aStaleAnswerIsNotTaken() async {
        let cloud = Cloud()
        var time = Date(timeIntervalSince1970: 1_000_000)
        let channel = onChannel(cloud) { time }
        // The other side's digest was left an hour ago.
        channel.post(.new, deviceId: "NEW", flowId: "FLOW", sas: DeviceApprovalChannel.digest(userId: user, newDeviceId: "NEW", flowId: "FLOW", symbols: seen))
        time += 3600
        let model = Model()
        model.show(seen)
        let outcome = await DeviceApprovalFlow(
            channel: channel, side: .old, newDeviceId: "NEW", flowId: "FLOW", wait: .milliseconds(5), timeout: .milliseconds(100)
        ).run(model)
        #expect(outcome == .timedOut)
        #expect(model.approved == 0)
    }
}
