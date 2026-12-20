import Foundation
import Testing
@testable import Metrix

@MainActor @Suite struct InterfaceStyleTests {
    @Test func theOldGlassAppearanceBecomesDarkGlass() throws {
        let name = "InterfaceStyleTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("glass", forKey: "appearance.mode")
        InterfaceStyle.migrateAppearance(in: defaults)
        #expect(defaults.string(forKey: "appearance.mode") == "dark")
        #expect(defaults.string(forKey: InterfaceStyle.key) == "glass")
        // Choosing another style afterwards stays chosen.
        defaults.set("standard", forKey: InterfaceStyle.key)
        InterfaceStyle.migrateAppearance(in: defaults)
        #expect(defaults.string(forKey: InterfaceStyle.key) == "standard")
    }

    @Test func theDemoGivesTheOpenRoomBack() {
        let key = "selectedRoomId"
        let before = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        UserDefaults.standard.set("!mine:example.org", forKey: key)
        let actions = AppActions()
        actions.startDemo()
        #expect(actions.demo != nil)
        #expect(UserDefaults.standard.string(forKey: key) == nil)
        UserDefaults.standard.set("!trip:demo.metrix", forKey: key)
        actions.endDemo()
        #expect(actions.demo == nil)
        #expect(UserDefaults.standard.string(forKey: key) == "!mine:example.org")
    }

    @Test func aRoomAskedForFromOutsideEndsTheDemo() {
        let key = "selectedRoomId"
        let before = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        let actions = AppActions()
        actions.startDemo()
        actions.pendingRoomId = "!mine:example.org"
        #expect(actions.demo == nil)
        #expect(actions.pendingRoomId == "!mine:example.org")
    }
}
