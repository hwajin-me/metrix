import Foundation
import Testing
@testable import Metrix

@MainActor struct AppearanceLayoutTests {
    private func defaults() -> UserDefaults { UserDefaults(suiteName: "layout-tests-" + UUID().uuidString)! }

    @Test func defaultsAndClamping() {
        let store = defaults()
        #expect(LayoutValue.headerFade.read(store) == 0.85)
        #expect(LayoutFlag.profileGlass.read(store))
        #expect(LayoutFlag.spaceBadges.read(store))
        #expect(LayoutValue.radius.read(store) == 17)
        #expect(LayoutValue.roomCorners.read(store) == 1)
        #expect(LayoutValue.horizontal.read(store) == 12)
        #expect(LayoutValue.vertical.read(store) == 7)
        #expect(LayoutValue.messageGap.read(store) == 4)
        #expect(LayoutValue.picture.read(store) == 32)
        #expect(LayoutValue.listPadding.read(store) == 6)
        for setting in LayoutValue.allCases {
            store.set(Double.nan, forKey: setting.key)
            #expect(setting.read(store) == setting.standard)
            store.set(-100, forKey: setting.key)
            #expect(setting.read(store) == setting.range.lowerBound)
            store.set(1000, forKey: setting.key)
            #expect(setting.read(store) == setting.range.upperBound)
        }
        #expect(LayoutValue.radius.range.lowerBound == 0)
        #expect(LayoutValue.fieldRadius.range.lowerBound == 0)
        #expect(LayoutValue.roomCorners.isShare)
        #expect(LayoutValue.roomCorners.step == 0.05)
        #expect(LayoutValue.roomCorners.read(store) == 1)
        store.set(0, forKey: LayoutValue.roomCorners.key)
        #expect(LayoutValue.roomCorners.read(store) == 0)
    }
    @Test func legacyChoices() {
        let cases: [(String, String, LayoutValue, Double)] = [
            ("bubbleSize", "Compact", .radius, 14), ("bubbleSize", "Regular", .horizontal, 12), ("bubbleSize", "Large", .vertical, 10),
            ("bubbleSpacing", "Tight", .messageGap, 2), ("bubbleSpacing", "Regular", .messageGap, 4), ("bubbleSpacing", "Roomy", .messageGap, 9),
            ("senderPictureSize", "Hidden", .picture, 0), ("senderPictureSize", "Small", .picture, 24), ("senderPictureSize", "Regular", .picture, 32), ("senderPictureSize", "Large", .picture, 40), ("senderPictureSize", "Extra Large", .picture, 48),
            ("senderPictureGap", "Tight", .pictureGap, 4), ("senderPictureGap", "Regular", .pictureGap, 7), ("senderPictureGap", "Roomy", .pictureGap, 12),
            ("senderSpacing", "Tight", .senderGap, 5), ("senderSpacing", "Regular", .senderGap, 10), ("senderSpacing", "Roomy", .senderGap, 18),
            ("listSize", "small", .listPicture, 36), ("listSize", "medium", .listPadding, 6), ("listSize", "large", .listPicture, 60)
        ]
        for (old, choice, setting, expected) in cases {
            let store = defaults()
            store.set(choice, forKey: "appearance." + old)
            AppearanceLayout.migrate(store)
            #expect(setting.read(store) == expected)
            store.set(setting.standard, forKey: setting.key)
            AppearanceLayout.migrate(store)
            #expect(setting.read(store) == setting.standard)
        }
    }
    @Test func newChoiceWinsAndPresetsMatch() {
        let store = defaults()
        store.set(20, forKey: LayoutValue.radius.key)
        store.set("Compact", forKey: "appearance.bubbleSize")
        AppearanceLayout.migrate(store)
        #expect(LayoutValue.radius.read(store) == 20)
        let layout = AppearanceLayout(defaults: store)
        for preset in ListLayoutPreset.allCases {
            for (setting, value) in preset.values { layout.set(value, for: setting) }
            #expect(preset.matches(layout))
            layout.set(42, for: .listPicture)
            #expect(!preset.matches(layout))
        }
    }
}

@MainActor struct UIAreaTests {
    @Test func usualSizesAreUnchanged() {
        for area in UIArea.allCases {
            #expect(area.sizeSetting != area.gapSetting)
            #expect(area.sizeSetting.standard == 1 && area.gapSetting.standard == 1)
            #expect(area.sizeSetting.isShare && area.gapSetting.isShare)
        }
        #expect(Set(UIArea.allCases.flatMap { [$0.sizeSetting, $0.gapSetting] }).count == UIArea.allCases.count * 2)
        #expect(!LayoutValue.radius.isShare)
    }
    /// iCloud's store takes keys of 64 bytes at most.
    @Test func cloudKeysFit() {
        for key in SettingsSync.perPlatform { #expect("ios.\(key)".utf8.count <= 64) }
    }
}
