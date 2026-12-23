import XCTest

/// The sync page, combined spaces, unread counts on spaces, and how the bars
/// look over a scrolled list and conversation.
@MainActor extension Flow {
    func testBarsOverContent() {
        app.launchEnvironment["METRIX_TEST_ROOMS"] = "60"
        fixture()
        app.swipeUp()
        capture("listScrolled")
        app.swipeDown(); app.swipeDown()
        sleep(1)
        // Any row in reach: the first in the list may be under the title, and
        // the rows change places as messages come in.
        for _ in 0..<3 where !app.textViews.firstMatch.exists {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62)).tap()
            _ = app.textViews.firstMatch.waitForExistence(timeout: 5)
        }
        let isOpen = app.textViews.firstMatch.waitForExistence(timeout: 12) || app.textFields.firstMatch.exists
        capture("chat")
        XCTAssertTrue(isOpen)
        app.swipeDown()
        capture("chatScrolled")
    }

    func testSyncNowShowsWhatHappens() {
        fixture()
        openSettings(pane: "Devices & Sync")
        capture("sync")
        let button = app.buttons["sync.now"]
        hit(button, "syncNow")
        XCTAssertTrue(element("Sync active at").waitForExistence(timeout: 10))
        capture("synced")
    }

    func testExpiredSessionBlocksSync() {
        app.launchEnvironment["METRIX_TEST_EXPIRED"] = "1"
        fixture()
        XCTAssertTrue(element("Session expired").waitForExistence(timeout: 8))
        capture("expiredList")
        app.swipeUp()
        capture("expiredListScrolled")
        app.swipeDown(); app.swipeDown()
        openSettings(pane: "Devices & Sync")
        XCTAssertTrue(element("Signed Out").waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["sync.now"].exists)
        XCTAssertTrue(app.buttons["account.signInAgain"].exists)
        capture("expiredSync")
    }

    func testSeveralCombinedSpaces() {
        fixture()
        openSettings(pane: "Behavior")
        for name in ["Work chats", "Friends"] {
            let add = app.buttons["combined.add"]
            for _ in 0..<6 where !add.isHittable { app.swipeUp(velocity: .slow) }
            hit(add, "add")
            let field = app.textFields["combine.name"]
            hit(field, "name")
            field.typeText(name + "\n")
            // By name: the page behind the sheet has switches too.
            let label = name == "Friends" ? "Friends" : "Engineering"
            let space = app.switches.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
            XCTAssertTrue(space.waitForExistence(timeout: 5))
            space.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            expectation(for: NSPredicate(format: "value == '1'"), evaluatedWith: space)
            waitForExpectations(timeout: 5)
            capture("combine " + name)
            hit(app.navigationBars.buttons["Done"], "done")
            XCTAssertTrue(element(name).waitForExistence(timeout: 8))
        }
        capture("combinedSettings")
        app.terminate()
        app.launch()
        hit(app.buttons["spaces.open"], "account")
        XCTAssertTrue(element("Work chats").waitForExistence(timeout: 8))
        capture("spacesSheet")
        hit(element("Friends"), "friends")
        XCTAssertTrue(app.navigationBars["Friends"].waitForExistence(timeout: 8))
        capture("combinedList")
    }

    func testUploadsLinkOpensTheirSheet() {
        fixture()
        app.open(URL(string: "metrix://uploads")!)
        XCTAssertTrue(app.navigationBars["Uploads"].waitForExistence(timeout: 10))
        XCTAssertTrue(element("All uploads are over").exists)
        capture("uploads")
        hit(app.navigationBars["Uploads"].buttons["Done"], "done")
        XCTAssertTrue(app.navigationBars["Uploads"].waitForNonExistence(timeout: 5))
    }

    func testClosedAppDeliveryIsDisabled() {
        fixture()
        openSettings(pane: "Notifications")
        for _ in 0..<8 where !element("Ring for Calls").exists { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(element("Ring for Calls").exists)
        XCTAssertFalse(app.textFields["push.example.org"].exists)
        capture("closedApp")
    }

    func testPDFStartsAtItsTop() {
        app.launchEnvironment["METRIX_TEST_PDF"] = "1"
        fixture()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 12))
        sleep(1)
        capture("pdf")
    }

    func testServerAndBridgeStatus() {
        fixture()
        openSettings(pane: "General")
        XCTAssertTrue(element("Online").waitForExistence(timeout: 8))
        XCTAssertTrue(element("WhatsApp").exists)
        capture("general")
    }

    func testCustomSounds() {
        fixture()
        openSettings(pane: "Notifications")
        let add = app.buttons["alerts.add"]
        for _ in 0..<6 where !add.isHittable { app.swipeUp(velocity: .slow) }
        capture("notifications")
        hit(add, "add")
        // The one in the sheet, not the row of the list behind it.
        let person = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Bob Chen'")).allElementsBoundByIndex.last { $0.isHittable }
        guard let person else { return XCTFail("no person to choose") }
        person.tap()
        XCTAssertTrue(app.staticTexts["For this conversation, unless the person writing has their own."].waitForExistence(timeout: 8)
                      || app.staticTexts["For this person\u{2019}s messages, in every conversation."].exists)
        capture("soundEditor")
    }

    func testOwnProfileOpensAccount() {
        fixture()
        hit(app.buttons["spaces.open"], "account")
        capture("spacesSheet")
        hit(app.buttons["spaces.profile"], "profile")
        XCTAssertTrue(app.navigationBars["Account"].waitForExistence(timeout: 8))
        capture("accountPage")
    }

    func testGrabberOpensSpaces() {
        fixture()
        let grabber = app.descendants(matching: .any)["spaces.swipe"]
        XCTAssertTrue(grabber.waitForExistence(timeout: 8))
        capture("grabber")
        let start = grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -90)))
        XCTAssertTrue(app.buttons["spaces.profile"].waitForExistence(timeout: 8))
        capture("fromGrabber")
    }

    /// One tap beside the picture, not on it, opens the sender's profile.
    func testPictureTargetOpensProfile() {
        fixture()
        hit(element("서울 디자인 회의"), "room")
        XCTAssertTrue(app.navigationBars["서울 디자인 회의"].waitForExistence(timeout: 15))
        sleep(1)
        capture("roomPictures")
    }

    private func openSettings(pane: String) {
        hit(app.buttons["spaces.open"], "account")
        hit(app.buttons["Settings"], "settings")
        let row = element(pane)
        for _ in 0..<3 where !row.isHittable { app.swipeUp() }
        hit(row, pane)
    }
}
extension Flow {
    /// Rows that change places many times a second still open at one tap.
    func testFirstTapOpensInABusyList() {
        app.launchEnvironment["METRIX_TEST_ROOMS"] = "60"
        for round in 0..<4 {
            fixture()
            app.swipeUp(); app.swipeDown(); app.swipeDown()
            sleep(1)
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62)).tap()
            XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 8), "round \(round)")
        }
    }
}
