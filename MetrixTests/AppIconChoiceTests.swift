import Testing
@testable import Metrix
#if os(macOS)
import AppKit
#endif

@MainActor
struct AppIconChoiceTests {
    @Test("Every icon but the first has a name the system knows it by")
    func names() {
        #expect(AppIconChoice.automatic.iconName == nil)
        #expect(AppIconChoice.installed(nil) == .automatic)
        #expect(AppIconChoice(rawValue: "") == .violet)
        #expect(AppIconChoice.violet.iconName == "AppIcon-Violet")
        #expect(AppIconChoice.allCases.count == 17)
        #expect(Set(AppIconChoice.allCases.compactMap(\.iconName)).count == 16)
        for icon in AppIconChoice.allCases {
            #expect(AppIconChoice.installed(icon.iconName) == icon)
            #expect(AppIconChoice(rawValue: icon.rawValue) == icon)
        }
        #expect(AppIconChoice.allCases.dropFirst().allSatisfy { $0.iconName?.hasPrefix("AppIcon-") == true })
        #expect(AppIconChoice.colorful.count + AppIconChoice.simple.count == AppIconChoice.allCases.count)
    }

    #if os(macOS)
    @Test("The Mac finds each icon for the Dock", arguments: AppIconChoice.allCases.dropFirst())
    func dockImage(_ choice: AppIconChoice) {
        #expect(NSImage(named: choice.iconName ?? "") != nil)
    }
    #endif
}
