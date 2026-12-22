import Foundation
import RelayInterface
import SwiftUI
import Testing
@testable import Metrix

@Suite struct AvatarStyleTests {
    @Test func lettersOfAName() {
        #expect(AvatarContent.initials.text(for: "Mina Park") == "MP")
        #expect(AvatarContent.initials.text(for: "bob") == "BO")
        #expect(AvatarContent.initials.text(for: "서울 디자인 회의") == "서디")
        #expect(AvatarContent.initials.text(for: "@alice:example.org") == "AL")
        #expect(AvatarContent.initials.text(for: "Notes (old)") == "NO")
        #expect(AvatarContent.letter.text(for: "Mina Park") == "M")
        #expect(AvatarContent.symbol.text(for: "Mina Park") == nil)
    }

    @Test func namesWithoutLettersHaveNone() {
        #expect(AvatarContent.initials.text(for: "+82 10-1234-5678") == nil)
        #expect(AvatarContent.initials.text(for: "") == nil)
        #expect(AvatarContent.initials.text(for: " # ") == nil)
    }

    /// Vivid keeps the white letters people know it by; the others are readable at every hue.
    @Test(arguments: [AvatarStyle.soft, .gradient, .monochrome], [false, true])
    func lettersAreReadable(style: AvatarStyle, dark: Bool) {
        let tones = style.tones(dark: dark)
        for hue in stride(from: 0.0, to: 360, by: 5) {
            let ink = luminance(tones.ink, hue)
            // The letters are in the middle, between the two ends.
            let middle = (l: (tones.top.l + tones.bottom.l) / 2, c: (tones.top.c + tones.bottom.c) / 2)
            let ground = luminance(middle, hue)
            let ratio = (max(ink, ground) + 0.05) / (min(ink, ground) + 0.05)
            #expect(ratio >= 4.5, "\(style) dark \(dark) hue \(hue): \(ratio)")
        }
    }

    private func luminance(_ tone: (l: Double, c: Double), _ hue: Double) -> Double {
        let (r, g, b) = Color.oklchToSRGB(L: tone.l, C: tone.c, H: hue)
        func linear(_ x: CGFloat) -> Double { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }
}

@MainActor @Suite struct SpaceMarksTests {
    private let spaces = [
        RoomSummary(id: "!a", name: "A", isSpace: true), RoomSummary(id: "!b", name: "B", isSpace: true)
    ]

    @Test func roomsInSeveralSpacesTakeTheFirstListed() {
        let marks = SpaceMarks(spaces, mark: .badge, selected: nil)
        #expect(marks.space(of: RoomSummary(id: "!1", name: "1", parentSpaceIds: ["!b", "!a"]))?.id == "!a")
        #expect(marks.space(of: RoomSummary(id: "!2", name: "2", parentSpaceIds: ["!b", "!unknown"]))?.id == "!b")
        #expect(marks.space(of: RoomSummary(id: "!3", name: "3")) == nil)
    }

    @Test func noneOnlyWhenOff() {
        let room = RoomSummary(id: "!1", name: "1", parentSpaceIds: ["!a"])
        #expect(SpaceMarks(spaces, mark: .off, selected: nil).space(of: room) == nil)
        #expect(SpaceMarks(spaces, mark: .label, selected: "!a").space(of: room)?.id == "!a")
        let both = RoomSummary(id: "!2", name: "2", parentSpaceIds: ["!a", "!b"])
        #expect(SpaceMarks(spaces, mark: .badge, selected: "!b").space(of: both)?.id == "!b")
    }

    @Test func settingsAreSynced() {
        for key in [AvatarStyle.key, AvatarContent.key, SpaceMark.key, SpaceMarkCorner.key, VerificationReminder.storageKey] {
            #expect(SettingsSync.general.contains(key))
        }
    }
}
