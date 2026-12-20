import Testing
@testable import Metrix
#if os(macOS)
import AppKit
#endif

@MainActor
struct AppIconChoiceTests {
    @Test("Every icon but the first has a name the system knows it by")
    func names() {
        #expect(AppIconChoice.violet.iconName == nil)
        #expect(AppIconChoice.allCases.dropFirst().allSatisfy { $0.iconName?.hasPrefix("AppIcon-") == true })
        #expect(AppIconChoice.colorful.count + AppIconChoice.simple.count == AppIconChoice.allCases.count)
    }

    #if os(macOS)
    @Test("The Mac finds each icon for the Dock", arguments: AppIconChoice.allCases.dropFirst())
    func dockImage(_ choice: AppIconChoice) {
        #expect(NSImage(named: choice.rawValue) != nil)
    }
    #endif
}
