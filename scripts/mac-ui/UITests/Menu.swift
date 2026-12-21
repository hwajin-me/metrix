import XCTest
@MainActor final class ChatMenu: XCTestCase {
    let app = XCUIApplication(url: URL(fileURLWithPath: QAApp.path))
    func capture(_ label: String) {
        let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        shot.lifetime = .keepAlways
        shot.name = label
        add(shot)
    }
    func testMenu() {
        continueAfterFailure = false
        app.launchEnvironment = ["METRIX_TEST_SAMPLE_DATA":"1"]
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 12))
        capture("macStart")
        let room = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Design Team' OR value CONTAINS 'Design Team'")).firstMatch
        XCTAssertTrue(room.waitForExistence(timeout: 8))
        room.click()
        let text = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS 'reply threading' OR value CONTAINS 'reply threading'"
        )).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 8))
        capture("macRoom")
        text.rightClick()
        capture("macMenu")
        XCTAssertTrue(app.menuItems["Select"].waitForExistence(timeout: 3))
        app.menuItems["Select"].click()
        let field = app.descendants(matching: .any).matching(identifier: "selection.text").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        field.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 13, dy: 9)).doubleClick()
        capture("macSelection")
        // The Mac sheet's action button carries its title, not an identifier.
        let copy = app.buttons.matching(NSPredicate(format: "identifier == 'selection.copy' OR label == 'Copy'")).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        XCTAssertTrue(copy.isEnabled)
        copy.click()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        let input = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.53, dy: 0.96))
        input.click()
        app.typeKey("v", modifierFlags: .command)
        let pasted = app.descendants(matching: .any).matching(NSPredicate(format: "value == 'One'")).firstMatch
        XCTAssertTrue(pasted.waitForExistence(timeout: 3))
        capture("macPaste")
        app.typeKey("a", modifierFlags: .command)
        app.typeKey(.delete, modifierFlags: [])
        text.rightClick()
        XCTAssertTrue(app.menuItems["Reply"].waitForExistence(timeout: 3))
        app.menuItems["Reply"].click()
        capture("macReply")
    }
}
