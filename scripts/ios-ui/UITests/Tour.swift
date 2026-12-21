import XCTest

/// A walk through the demo: open several conversations (timed from the tap
/// to the composer), scroll each one, then back to the list.
@MainActor final class Tour: XCTestCase {
    let app = XCUIApplication(bundleIdentifier: "us.myong.metrix")

    func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func element(_ label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", label)).firstMatch
    }

    func testRoomSwitchTiming() {
        continueAfterFailure = false
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 40))
        let enter = app.buttons["demo.enter"]
        XCTAssertTrue(enter.waitForExistence(timeout: 15))
        enter.tap()
        XCTAssertTrue(app.buttons["demo.exit"].waitForExistence(timeout: 12))
        capture("tour-list")
        var timings: [String] = []
        for (index, name) in ["Tokyo Café", "서울 디자인 회의", "Release Planning", "Busan Trip", "Tokyo Café"].enumerated() {
            let row = element(name)
            XCTAssertTrue(row.waitForExistence(timeout: 10), name)
            let start = Date()
            row.tap()
            XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 10), name)
            timings.append("\(name)=\(Int(Date().timeIntervalSince(start) * 1000))ms")
            capture("tour-room\(index)")
            app.swipeDown(velocity: .fast)
            app.swipeDown(velocity: .fast)
            capture("tour-room\(index)-up")
            app.swipeUp(velocity: .fast)
            app.navigationBars.buttons.firstMatch.tap()
            XCTAssertTrue(app.buttons["demo.exit"].waitForExistence(timeout: 8))
        }
        print("ROOM_SWITCH_TIMINGS " + timings.joined(separator: " "))
        let note = XCTAttachment(string: timings.joined(separator: " "))
        note.name = "roomSwitchTimings"
        note.lifetime = .keepAlways
        add(note)
        app.swipeDown(velocity: .slow)
        capture("tour-pulled")
    }

    /// Flinging back through history while older pages arrive above: the
    /// rows read stay put and the fling is not stopped at the top.
    func testFlingIntoHistory() {
        continueAfterFailure = false
        app.launchArguments = ["-metrix-ui-fixture", "-metrix-stream-fixture", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Messages"].waitForExistence(timeout: 25))
        let room = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "서울 디자인 회의")).firstMatch
        XCTAssertTrue(room.waitForExistence(timeout: 10))
        room.tap()
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 8))
        // Let a few pages come in, then fling up through them as more arrive.
        Thread.sleep(forTimeInterval: 6)
        for index in 0..<8 {
            app.swipeDown(velocity: .fast)
            if index.isMultiple(of: 3) { capture("fling\(index)") }
        }
        let older = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Page ' OR label BEGINSWITH 'History row'")).firstMatch
        XCTAssertTrue(older.waitForExistence(timeout: 5))
        capture("flingTop")
        XCTAssertEqual(app.state, .runningForeground)
    }
}

/// A large account: 1,500 extra rooms with one changing every 50 ms, and a
/// 2,000 message conversation that grows twice a second.
@MainActor final class Load: XCTestCase {
    let app = XCUIApplication(bundleIdentifier: "us.myong.metrix")

    func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func launch() -> Double {
        continueAfterFailure = false
        app.launchArguments = ["-metrix-ui-fixture", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment = ["METRIX_TEST_ROOMS": "1500"]
        let start = Date()
        app.launch()
        XCTAssertTrue(app.navigationBars["Messages"].waitForExistence(timeout: 40))
        return Date().timeIntervalSince(start)
    }

    /// A row of a load room on screen: the list moves all the time.
    private func loadRoom() -> XCUIElement {
        let rows = app.cells.containing(NSPredicate(format: "label BEGINSWITH 'Load '"))
        _ = rows.firstMatch.waitForExistence(timeout: 10)
        for index in 0..<min(rows.count, 12) where rows.element(boundBy: index).isHittable {
            return rows.element(boundBy: index)
        }
        return rows.firstMatch
    }

    func testLargeListScroll() {
        let ready = launch()
        capture("load-list")
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [XCTCPUMetric(application: app), XCTMemoryMetric(application: app), XCTClockMetric()],
                options: options) {
            for _ in 0..<4 { app.swipeUp(velocity: .fast) }
            for _ in 0..<4 { app.swipeDown(velocity: .fast) }
        }
        capture("load-list-after")
        print("LOAD_LAUNCH_MS \(Int(ready * 1000))")
        XCTAssertEqual(app.state, .runningForeground)
    }

    func testLargeConversation() {
        _ = launch()
        var opens: [Int] = []
        for round in 0..<3 {
            let row = loadRoom()
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            let start = Date()
            row.tap()
            XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 15))
            opens.append(Int(Date().timeIntervalSince(start) * 1000))
            capture("load-room\(round)")
            if round == 0 {
                // Each query of a 2,000 row table walks every row's
                // accessibility, so this scrolls little: profile without
                // queries for the conversation's own cost.
                app.swipeDown(velocity: .fast)
                app.swipeUp(velocity: .fast)
                capture("load-room-scrolled")
                let input = app.textViews.firstMatch
                input.tap()
                input.typeText("Typing under load")
                capture("load-typing")
                XCTAssertTrue((input.value as? String ?? "").contains("Typing under load"))
            }
            app.navigationBars.buttons.firstMatch.tap()
            XCTAssertTrue(app.navigationBars["Messages"].waitForExistence(timeout: 10))
        }
        print("LOAD_ROOM_OPEN_MS \(opens.map(String.init).joined(separator: " "))")
        XCTAssertEqual(app.state, .runningForeground)
    }
}
