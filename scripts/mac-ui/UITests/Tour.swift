import XCTest

/// A walk through the Mac app on sample data: switching conversations (timed),
/// scrolling, the settings panes added lately and the banner preview, with a
/// screenshot at each stop.
@MainActor final class Tour: XCTestCase {
    let app = XCUIApplication(url: URL(fileURLWithPath: QAApp.path))

    func capture(_ label: String) {
        let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        shot.lifetime = .keepAlways
        shot.name = label
        add(shot)
    }

    private func element(_ text: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ OR value == %@ OR title == %@ OR label BEGINSWITH %@",
                                  text, text, text, text + ", ")).firstMatch
    }

    private func launch() {
        continueAfterFailure = false
        app.launchEnvironment = ["METRIX_TEST_SAMPLE_DATA": "1"]
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 12))
    }

    /// Time from a click on a conversation to its first message on screen.
    func testRoomSwitchTiming() {
        launch()
        defer { app.terminate() }
        capture("tourStart")
        var timings: [String] = []
        for name in ["Design Team", "Alice", "Matrix HQ", "Bob Chen", "Design Team", "Alice"] {
            let row = element(name)
            XCTAssertTrue(row.waitForExistence(timeout: 8), name)
            let input = app.windows.firstMatch.textViews.firstMatch
            let start = Date()
            row.click()
            // This conversation's row selected, then its composer: the last
            // one's composer alone would answer at once.
            // A list row, or a pinned tile labelled "Name, Pinned, …".
            let cell = app.windows.firstMatch.cells.matching(NSPredicate(format: "selected == true"))
                .containing(NSPredicate(format: "label == %@ OR value == %@", name, name)).firstMatch
            let tile = app.windows.firstMatch.buttons.matching(NSPredicate(
                format: "selected == true AND label BEGINSWITH %@", name + ", ")).firstMatch
            // Either one, polled together: waiting on one first would add its timeout.
            let deadline = Date().addingTimeInterval(8)
            var picked = false
            while !picked, Date() < deadline { picked = cell.exists || tile.exists }
            _ = input.waitForExistence(timeout: 8)
            guard picked else {
                capture("unselected-\(name)")
                timings.append("\(name)=unselected")
                continue
            }
            let cells = app.windows.firstMatch.tables.cells
            _ = cells.firstMatch.waitForExistence(timeout: 8)
            timings.append("\(name)=\(Int(Date().timeIntervalSince(start) * 1000))ms")
            capture("room-\(name)")
        }
        let note = XCTAttachment(string: timings.joined(separator: " "))
        note.name = "roomSwitchTimings"
        note.lifetime = .keepAlways
        add(note)
        print("ROOM_SWITCH_TIMINGS " + timings.joined(separator: " "))
    }

    /// Scrolling a long conversation, and pulling the list down to refresh.
    func testScrollAndRefresh() {
        launch()
        defer { app.terminate() }
        let row = element("Design Team")
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.click()
        let table = app.windows.firstMatch.tables.firstMatch
        XCTAssertTrue(table.waitForExistence(timeout: 8))
        let start = Date()
        for _ in 0..<6 { table.scroll(byDeltaX: 0, deltaY: 600) }
        capture("scrolledUp")
        for _ in 0..<6 { table.scroll(byDeltaX: 0, deltaY: -600) }
        print("SCROLL_MS \(Int(Date().timeIntervalSince(start) * 1000))")
        capture("scrolledDown")
        let list = app.windows.firstMatch.outlines.firstMatch.exists
            ? app.windows.firstMatch.outlines.firstMatch : app.windows.firstMatch.collectionViews.firstMatch
        if list.exists {
            list.scroll(byDeltaX: 0, deltaY: -400)
            capture("listPulled")
        }
    }

    /// Settings: Notifications with its preview, and Devices & Sync.
    func testSettingsPanes() {
        launch()
        defer { app.terminate() }
        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows.matching(NSPredicate(format: "title CONTAINS 'Settings' OR identifier CONTAINS 'Settings'")).firstMatch
        _ = settings.waitForExistence(timeout: 6)
        for pane in ["Notifications", "Devices & Sync", "Behavior"] {
            let item = app.descendants(matching: .any).matching(
                NSPredicate(format: "(label == %@ OR title == %@) AND elementType IN %@", pane, pane,
                            [XCUIElement.ElementType.toolbarButton.rawValue, XCUIElement.ElementType.button.rawValue,
                             XCUIElement.ElementType.cell.rawValue, XCUIElement.ElementType.staticText.rawValue])
            ).firstMatch
            if item.waitForExistence(timeout: 5) { item.click() }
            Thread.sleep(forTimeInterval: 0.8)
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.lifetime = .keepAlways
            shot.name = "settings-\(pane)"
            add(shot)
            if pane == "Notifications" {
                let banner = app.buttons["Show Metrix Banner"]
                if banner.waitForExistence(timeout: 3) {
                    banner.click()
                    Thread.sleep(forTimeInterval: 0.6)
                    let preview = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                    preview.lifetime = .keepAlways
                    preview.name = "bannerPreview"
                    add(preview)
                }
            }
        }
    }
}

/// A large account on the Mac: 1,500 extra rooms updating every 50 ms and a
/// 2,000 message conversation.
@MainActor final class Load: XCTestCase {
    let app = XCUIApplication(url: URL(fileURLWithPath: QAApp.path))

    func testLargeAccount() {
        continueAfterFailure = false
        app.launchEnvironment = ["METRIX_TEST_SAMPLE_DATA": "1", "METRIX_TEST_ROOMS": "1500"]
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 20))
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Load ' OR value BEGINSWITH 'Load '")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        var opens: [Int] = []
        for _ in 0..<3 {
            let start = Date()
            row.click()
            _ = app.windows.firstMatch.textViews.firstMatch.waitForExistence(timeout: 10)
            opens.append(Int(Date().timeIntervalSince(start) * 1000))
        }
        let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        shot.name = "load-room"
        shot.lifetime = .keepAlways
        add(shot)
        // Every query walks the accessibility of the whole table: a short scroll.
        let table = app.windows.firstMatch.tables.firstMatch
        measure(metrics: [XCTCPUMetric(application: app), XCTMemoryMetric(application: app)]) {
            table.scroll(byDeltaX: 0, deltaY: 1_600)
            table.scroll(byDeltaX: 0, deltaY: -1_600)
        }
        print("LOAD_ROOM_OPEN_MS \(opens.map(String.init).joined(separator: " "))")
    }
}
