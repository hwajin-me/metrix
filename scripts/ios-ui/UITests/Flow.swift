import XCTest
@MainActor final class Flow: XCTestCase {
    let app = XCUIApplication(bundleIdentifier: "us.myong.metrix")
    func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
    func start(_ args: [String] = []) {
        continueAfterFailure = false
        app.launchArguments = args + ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 40))
    }
    func testColdStart() {
        start()
        _ = app.buttons.firstMatch.waitForExistence(timeout: 15)
        capture("cold")
        XCTAssertTrue(app.buttons.count > 0)
    }
}
extension Flow {
    func element(_ label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", label)).firstMatch
    }
    func hit(_ node: XCUIElement, _ title: String) {
        guard node.waitForExistence(timeout: 12) else {
            capture("missing-" + title)
            XCTFail("missing " + title)
            return
        }
        node.tap()
    }
    func fixture() {
        start(["-metrix-ui-fixture"])
        XCTAssertTrue(app.navigationBars["Messages"].waitForExistence(timeout: 25))
    }
    func testSettings() {
        fixture()
        capture("list")
        hit(element("Account and Spaces"),"account")
        capture("spaces")
        hit(app.buttons["Settings"],"settings")
        let sign = app.buttons["account.signInAgain"]
        XCTAssertTrue(sign.waitForExistence(timeout: 10))
        capture("settings")
        hit(sign,"signin")
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        capture("confirm")
        hit(app.alerts.buttons["Cancel"],"cancel")
        XCTAssertTrue(sign.exists)
    }
    func testSendMenu() {
        start(["-metrix-ui-fixture", "-metrix-stream-fixture"])
        hit(element("서울 디자인 회의"), "openStream")
        let input = app.textViews.firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        let send = app.buttons["Send"]
        XCTAssertTrue(app.buttons["Record a voice message"].waitForExistence(timeout: 5))
        capture("sendEmpty")
        hit(input, "draft")
        input.typeText("Menu check")
        send.press(forDuration: 0.8)
        let later = app.buttons["Send Later"]
        XCTAssertTrue(later.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Voice Message"].exists)
        XCTAssertTrue(app.buttons["Text Input"].exists)
        XCTAssertEqual(input.value as? String, "Menu check")
        capture("sendMenu")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        XCTAssertTrue(later.waitForNonExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "Menu check")
        send.press(forDuration: 0.8)
        XCTAssertTrue(later.waitForExistence(timeout: 5))
        hit(app.buttons["Text Input"], "textInput")
        Thread.sleep(forTimeInterval: 1)
        capture("textInputSheet")
        app.buttons["Cancel"].firstMatch.tap()
        send.press(forDuration: 0.8)
        XCTAssertTrue(later.waitForExistence(timeout: 5))
        hit(later, "later")
        Thread.sleep(forTimeInterval: 1)
        capture("sendLaterSheet")
    }
    func testTypingWhileLoading() {
        start(["-metrix-ui-fixture", "-metrix-stream-fixture"])
        hit(element("서울 디자인 회의"), "openStream")
        let input = app.textViews.firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        capture("streamOpen")
        hit(input, "draft")
        input.typeText("Draft 12345")
        XCTAssertEqual(input.value as? String, "Draft 12345")
        capture("streamDraft")
        hit(app.buttons["Send"], "send")
        input.typeText("Keep this draft")
        XCTAssertEqual(input.value as? String, "Keep this draft")
        capture("streamSent")
        app.swipeDown(velocity: .slow)
        let latest = app.buttons["Scroll to Latest Messages"]
        XCTAssertTrue(latest.waitForExistence(timeout: 6))
        capture("streamHistory")
        let viewport = input.frame.minY
        Thread.sleep(forTimeInterval: 1.1)
        capture("streamSettled")
        let centerY = (viewport + 150) / 2
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.30, dy: centerY / app.frame.height))
            .press(forDuration: 0.85)
        let reply = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Reply'")).firstMatch
        capture("streamMenu")
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        hit(reply, "reply")
        capture("streamReply")
        XCTAssertEqual(input.value as? String, "Keep this draft")
        XCTAssertTrue(latest.exists)
        let quote = app.staticTexts["compose.replyExcerpt"]
        XCTAssertTrue(quote.waitForExistence(timeout: 5))
        let original = quote.label
        XCTAssertFalse(original.isEmpty)
        hit(latest, "latest")
        XCTAssertTrue(latest.waitForNonExistence(timeout: 6))
        XCTAssertEqual(input.value as? String, "Keep this draft")
        XCTAssertEqual(quote.label, original)
        capture("streamLatest")
    }

    func testPartialCopy() {
        start(["-metrix-ui-fixture"])
        hit(element("서울 디자인 회의"), "selectionRoom")
        let input = app.textViews.firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.79)).press(forDuration: 0.85)
        hit(element("Select"), "select")
        let text = app.descendants(matching: .any).matching(identifier: "selection.text").firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        capture("selectionOpen")
        text.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 19, dy: 18)).doubleTap()
        capture("selectionWord")
        hit(app.buttons["selection.copy"], "copyWord")
        XCTAssertTrue(text.waitForNonExistence(timeout: 4))
        input.tap()
        input.press(forDuration: 1.0)
        hit(element("Paste"), "pasteWord")
        XCTAssertEqual(input.value as? String, "Yeah")
        capture("selectionPaste")
    }

    func testMenuPerformance() {
        start(["-metrix-ui-fixture"])
        hit(element("서울 디자인 회의"), "menuRoom")
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 8))
        capture("beforeMenu")
        let reply = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Reply'")).firstMatch
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [XCTCPUMetric(application: app), XCTMemoryMetric(application: app)], options: options) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.79)).press(forDuration: 0.85)
            XCTAssertTrue(reply.waitForExistence(timeout: 4))
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
            XCTAssertTrue(reply.waitForNonExistence(timeout: 3))
        }
        capture("afterMenu")
    }

    func testConversation() {
        fixture()
        hit(element("서울 디자인 회의"),"seoul")
        XCTAssertTrue(app.navigationBars.buttons.firstMatch.waitForExistence(timeout: 8))
        capture("chat")
        XCTAssertTrue(app.textViews.count > 0 || app.textFields.count > 0 || element("Message").exists)
        app.swipeDown()
        capture("chatScrolled")
    }
    func testScheduledMessages() {
        start(["-metrix-ui-fixture", "-metrix-stream-fixture"])
        hit(element("서울 디자인 회의"), "openStream")
        let input = app.textViews.firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        hit(input, "draft")
        input.typeText("Later check")
        app.buttons["Send"].press(forDuration: 0.8)
        hit(app.buttons["Send Later"], "later")
        hit(app.buttons["Schedule"], "schedule")
        let waiting = app.buttons["scheduled.open"]
        XCTAssertTrue(waiting.waitForExistence(timeout: 5))
        capture("scheduledPill")
        hit(waiting, "openScheduled")
        let item = app.buttons["scheduled.item"].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        capture("scheduledList")
        while item.exists {
            item.swipeLeft()
            hit(app.buttons["Delete"].firstMatch, "delete")
            Thread.sleep(forTimeInterval: 1)
        }
        XCTAssertTrue(element("No Scheduled Messages").waitForExistence(timeout: 5))
        hit(app.buttons["Done"], "done")
        XCTAssertTrue(waiting.waitForNonExistence(timeout: 5))
    }

    func testRecentSearches() {
        fixture()
        let search = app.searchFields.firstMatch
        hit(search,"search")
        search.typeText("Matrix\n")
        hit(app.buttons["Clear text"].firstMatch,"clear text")
        let recent = app.buttons["Matrix"]
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        capture("recentSearches")
        recent.tap()
        XCTAssertTrue(element("Matrix HQ").waitForExistence(timeout: 5))
        hit(app.buttons["Clear text"].firstMatch,"clear text")
        hit(app.buttons["search.clearRecents"],"clear all")
        XCTAssertFalse(recent.waitForExistence(timeout: 1))
    }

    func testSearch() {
        fixture()
        let search = app.searchFields.firstMatch
        hit(search,"search")
        search.typeText("Matrix")
        let retry = app.buttons["Try Again"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        XCTAssertTrue(element("Matrix HQ").waitForExistence(timeout: 5))
        capture("search")
        hit(retry,"retry")
        XCTAssertTrue(retry.waitForExistence(timeout: 8))
        XCTAssertEqual(app.alerts.count,0)
        hit(app.buttons["Media"],"media")
        capture("media")
    }
    func testNewMessage() {
        fixture()
        hit(element("New Message"),"new")
        XCTAssertTrue(app.navigationBars["New Message"].waitForExistence(timeout: 10))
        capture("new")
        hit(app.buttons["Cancel"],"cancelNew")
    }
}
extension Flow {
    func testRoomInitials() {
        fixture()
        let search = app.searchFields.firstMatch
        hit(search, "search")
        search.typeText("ㅅㅇ")
        hit(app.buttons["Rooms"], "rooms")
        capture("initials")
        XCTAssertFalse(element("Matrix HQ").exists)
        let row = app.cells.containing(NSPredicate(format: "label CONTAINS %@", "서울 디자인 회의")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).tap()
        // A wide iPad keeps its sidebar search field after opening a result.
        if app.frame.width < 700 { XCTAssertTrue(search.waitForNonExistence(timeout: 8)) }
        XCTAssertTrue(app.navigationBars["서울 디자인 회의"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 10) || element("Message").exists)
        capture("opened")
    }
}

extension Flow {
    private func enterDemo() {
        hit(app.buttons["demo.enter"], "enterDemo")
        XCTAssertTrue(app.buttons["demo.exit"].waitForExistence(timeout: 12))
        XCTAssertEqual(app.alerts.count, 0)
    }

    /// The demo is the app: the same list, conversation and search.
    func testDemoSendAndReset() {
        start()
        capture("welcome")
        enterDemo()
        capture("demoList")
        hit(element("Tokyo Café"), "cafe")
        let input = app.textViews.firstMatch
        hit(input, "input")
        input.typeText("Local echo 608")
        hit(app.buttons["Send"], "send")
        XCTAssertTrue(element("Local echo 608").waitForExistence(timeout: 8))
        capture("sent")
        hit(app.navigationBars.buttons.firstMatch, "back")
        hit(app.buttons["demo.exit"], "exit")
        enterDemo()
        XCTAssertFalse(element("Local echo 608").exists)
        hit(app.buttons["demo.exit"], "exitAgain")
        XCTAssertTrue(app.buttons["demo.enter"].waitForExistence(timeout: 8))
    }

    /// Walks the demo like a person would, timing each step.
    func testDemoExperience() {
        func step(_ name: String, _ work: () -> Void) {
            let begin = Date()
            work()
            print("TIMING \(name) \(Int(Date().timeIntervalSince(begin) * 1000)) ms")
            capture("exp-" + name)
        }
        start()
        step("enterDemo") { enterDemo() }
        step("listFling") {
            app.swipeUp(velocity: .fast); app.swipeUp(velocity: .fast)
            app.swipeDown(velocity: .fast); app.swipeDown(velocity: .fast)
        }
        step("openCafe") {
            hit(element("Tokyo Café"), "cafe")
            XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 8))
        }
        step("historyFling") {
            app.swipeDown(velocity: .fast); app.swipeDown(velocity: .fast); app.swipeDown(velocity: .fast)
        }
        step("backToLatest") {
            let latest = app.buttons["Scroll to Latest Messages"]
            if latest.waitForExistence(timeout: 3) { latest.tap() }
        }
        step("typeAndSend") {
            let input = app.textViews.firstMatch
            input.tap(); input.typeText("Perf check 1")
            app.buttons["Send"].tap()
            XCTAssertTrue(element("Perf check 1").waitForExistence(timeout: 8))
        }
        step("sendMenu") {
            let input = app.textViews.firstMatch
            input.typeText("Later")
            app.buttons["Send"].press(forDuration: 0.8)
            XCTAssertTrue(app.buttons["Send Later"].waitForExistence(timeout: 5))
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        }
        step("back") { app.navigationBars.buttons.firstMatch.tap() }
        step("openSecondRoom") {
            let cells = app.cells.allElementsBoundByIndex.filter { $0.isHittable }
            if cells.count > 3 { cells[3].tap() }
            Thread.sleep(forTimeInterval: 0.5)
        }
        step("backAgain") { app.navigationBars.buttons.firstMatch.tap() }
        step("spaces") {
            let open = app.buttons["spaces.open"]
            if open.waitForExistence(timeout: 3) { open.tap(); Thread.sleep(forTimeInterval: 0.8) }
        }
        step("closeSpaces") { app.swipeDown(velocity: .fast); Thread.sleep(forTimeInterval: 0.5) }
        step("search") {
            let search = app.searchFields.firstMatch
            if search.waitForExistence(timeout: 3) { search.tap(); search.typeText("café"); Thread.sleep(forTimeInterval: 0.8) }
        }
        step("exitDemo") {
            if app.buttons["Cancel"].exists { app.buttons["Cancel"].tap() }
            hit(app.buttons["demo.exit"], "exit")
        }
    }

    func testDemoIsGoneAfterRelaunch() {
        start()
        enterDemo()
        app.terminate()
        start()
        XCTAssertTrue(app.buttons["demo.enter"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["demo.exit"].exists)
    }

}

extension Flow {
    func testSpaceSheet() {
        fixture()
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.002, dy: 0.66))
        start.press(forDuration: 0.06, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.66)))
        XCTAssertFalse(app.navigationBars["Spaces"].exists)
        hit(app.buttons["spaces.open"], "account")
        XCTAssertTrue(app.navigationBars["Spaces"].waitForExistence(timeout: 8))
        capture("nativeSpaces")
        hit(app.buttons["spaces.close"], "close")
        hit(app.buttons["spaces.open"], "reopen")
        app.swipeUp()
        capture("expandedSpaces")
        hit(element("Engineering"), "engineering")
        XCTAssertTrue(app.navigationBars["Engineering"].waitForExistence(timeout: 8))
        hit(app.buttons["space.dashboard"], "dashboard")
        XCTAssertTrue(app.buttons["dashboard.close"].waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 1.5)
        capture("spaceDashboard")
        hit(app.buttons["dashboard.close"], "closeDashboard")
        hit(app.buttons["spaces.open"], "reopenSelected")
        hit(element("All Messages"), "all")
        XCTAssertTrue(app.navigationBars["Messages"].waitForExistence(timeout: 8))
    }
}
extension Flow {
    func testBubbleControls() {
        fixture()
        hit(element("Account and Spaces"), "account")
        hit(app.buttons["Settings"], "settings")
        hit(element("Appearance"), "appearance")
        XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 8))
        capture("appearance")
        for (page, title) in [("icon", "appIconPage"), ("pictures", "picturesPage"), ("list", "listPage"),
                              ("background", "backgroundPage")] {
            let row = app.descendants(matching: .any)["appearance." + page].firstMatch
            for _ in 0..<6 where !row.isHittable { app.swipeUp() }
            hit(row, page)
            Thread.sleep(forTimeInterval: 0.8)
            capture(title)
            app.navigationBars.buttons.firstMatch.tap()
        }
        let messages = app.descendants(matching: .any)["appearance.messages"].firstMatch
        for _ in 0..<6 where !messages.isHittable { app.swipeUp() }
        for _ in 0..<6 where !messages.isHittable { app.swipeDown() }
        hit(messages, "messages")
        Thread.sleep(forTimeInterval: 0.8)
        capture("messagesPage")
        // The largest of everything on screen, seen in the preview and the room.
        for slider in app.sliders.allElementsBoundByIndex.prefix(4) where slider.isHittable {
            slider.adjust(toNormalizedSliderPosition: 1)
        }
        capture("messagesLargest")
        app.terminate()
        fixture()
        hit(element("서울 디자인 회의"),"room")
        XCTAssertTrue(app.navigationBars["서울 디자인 회의"].waitForExistence(timeout: 15))
        capture("glassRoom")
        app.terminate()
        clearLayout()
    }
    /// What a test changed must not reach the next one on this simulator.
    func clearLayout() {
        fixture()
        openAppearance()
        let reset = app.buttons["layout.resetAll"]
        for _ in 0..<10 where !reset.isHittable { app.swipeUp() }
        hit(reset, "resetAll")
        hit(app.buttons["Reset"].firstMatch, "confirmReset")
        XCTAssertTrue(app.buttons["Reset"].waitForNonExistence(timeout: 5))
    }
    func openAppearance() {
        hit(element("Account and Spaces"), "account")
        hit(app.buttons["Settings"], "settings")
        hit(element("Appearance"), "appearance")
        XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 8))
    }
}

extension Flow {
    func testProfilePhotoSources() {
        fixture()
        hit(app.buttons["spaces.open"], "account")
        hit(app.buttons["Settings"], "settings")
        hit(app.buttons["settings.account"], "accountPage")
        hit(app.buttons["account.avatar"], "avatarMenu")
        XCTAssertTrue(app.buttons["Photo Library"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["Choose File"].exists)
        capture("avatarSources")
    }

    func testSearchScopeSwitch() {
        fixture()
        let search = app.searchFields.firstMatch
        hit(search, "search")
        search.typeText("Matrix")
        let retry = app.buttons["Try Again"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        hit(app.buttons["Rooms"], "rooms")
        XCTAssertTrue(retry.waitForNonExistence(timeout: 5))
        XCTAssertTrue(element("Matrix HQ").waitForExistence(timeout: 6))
        hit(app.buttons["Media"], "media")
        XCTAssertTrue(element("Choose a room").waitForExistence(timeout: 6))
        XCTAssertFalse(retry.exists)
        capture("mediaScope")
        hit(app.buttons["Messages"], "messages")
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        XCTAssertEqual(app.alerts.count, 0)
    }
}

extension Flow {
    func testMediaRoomPicker() {
        fixture()
        let search = app.searchFields.firstMatch
        hit(search, "openSearch")
        search.typeText("poster")
        hit(app.buttons["Media"], "media")
        hit(app.buttons["media.chooseRoom"], "chooseRoom")
        let roomSearch = app.searchFields["Find a room"]
        hit(roomSearch, "roomSearch")
        roomSearch.typeText("ㅅㅇ")
        let seoul = app.buttons["media.room.!seoul:example.org"]
        XCTAssertTrue(seoul.waitForExistence(timeout: 8))
        capture("roomPicker")
        hit(seoul, "chooseSeoul")
        XCTAssertTrue(roomSearch.waitForNonExistence(timeout: 8))
        XCTAssertEqual(search.value as? String, "poster")
        XCTAssertTrue(element("서울 디자인 회의").exists)
        capture("pickedRoom")
    }
}

extension Flow {
    func testSwipeUpOpensSpaces() {
        fixture()
        let grabber = app.descendants(matching: .any)["spaces.swipe"]
        XCTAssertTrue(grabber.waitForExistence(timeout: 8))
        capture("grabber")
        let from = grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -140)))
        XCTAssertTrue(app.navigationBars["Spaces"].waitForExistence(timeout: 8))
        capture("swipedSpaces")
        hit(app.buttons["spaces.close"], "close")
    }

    /// Every place a thumb starts from: the grabber, a flick, beside it, and
    /// the search field under it. Again after each close.
    func testSwipeUpFromTheBottomBar() {
        continueAfterFailure = true
        fixture()
        let grabber = app.descendants(matching: .any)["spaces.swipe"]
        XCTAssertTrue(grabber.waitForExistence(timeout: 8))
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        let spots: [(String, XCUICoordinate)] = [
            ("grabber", grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))),
            ("search", field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))),
            ("searchLeft", field.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.8))),
        ]
        for (name, from) in spots {
            for (kind, velocity) in [("slow", XCUIGestureVelocity.slow), ("flick", .fast)] {
                from.press(forDuration: 0, thenDragTo: from.withOffset(CGVector(dx: 6, dy: -150)),
                           withVelocity: velocity, thenHoldForDuration: 0)
                let opened = app.buttons["spaces.close"].waitForExistence(timeout: 5)
                XCTAssertTrue(opened, "\(name) \(kind)")
                if opened {
                    app.buttons["spaces.close"].tap()
                    XCTAssertTrue(app.buttons["spaces.close"].waitForNonExistence(timeout: 5))
                }
            }
        }
        // A tap on the field still searches, and typing puts the grabber away.
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(grabber.waitForNonExistence(timeout: 5))
        capture("searchTyping")
    }

    func testRoomPreviewCard() {
        fixture()
        let room = element("서울 디자인 회의")
        XCTAssertTrue(room.waitForExistence(timeout: 10))
        room.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Leave"].waitForExistence(timeout: 5) || element("Leave").waitForExistence(timeout: 2))
        capture("previewCard")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)).tap()
    }

    /// Leaving hides the conversation at once; Undo brings it back, and
    /// without it the conversation is gone after the wait.
    func testLeaveAndUndo() {
        fixture()
        let name = "서울 디자인 회의"
        func leave() {
            let room = element(name)
            XCTAssertTrue(room.waitForExistence(timeout: 10))
            room.press(forDuration: 1.0)
            hit(app.buttons["Leave"].firstMatch, "leaveAction")
            hit(app.alerts.buttons["Leave"].firstMatch, "leaveConfirm")
        }
        let undo = app.buttons["undo-leave"].firstMatch
        let row = app.cells.containing(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        leave()
        XCTAssertTrue(undo.waitForExistence(timeout: 4))
        capture("leaveUndoNotice")
        XCTAssertFalse(row.exists, "still listed while leaving")
        undo.tap()
        XCTAssertTrue(element(name).waitForExistence(timeout: 5))
        XCTAssertTrue(undo.waitForNonExistence(timeout: 3))
        capture("leaveUndone")
        leave()
        XCTAssertTrue(undo.waitForExistence(timeout: 4))
        XCTAssertTrue(undo.waitForNonExistence(timeout: 16))
        XCTAssertFalse(element(name).exists)
        capture("left")
    }

    func testMessageDefaults() {
        fixture()
        hit(element("Account and Spaces"), "account")
        hit(app.buttons["Settings"], "settings")
        hit(element("Notifications"), "notifications")
        let type = app.descendants(matching: .any)["notifications.default.type"].firstMatch
        for _ in 0..<4 where !type.isHittable { app.swipeUp() }
        hit(type, "defaultType")
        hit(app.buttons["Mentions only"].firstMatch, "mentionsOnly")
        let reset = app.buttons["notifications.default.reset"].firstMatch
        for _ in 0..<3 where !reset.waitForExistence(timeout: 2) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["notifications.default.list"].firstMatch.exists)
        capture("messageDefaults")
        hit(reset, "resetDefaults")
        XCTAssertTrue(reset.waitForNonExistence(timeout: 5))
    }

    func testFocusListSettings() {
        fixture()
        hit(element("Account and Spaces"), "account")
        hit(app.buttons["Settings"], "settings")
        hit(element("Notifications"), "notifications")
        let add = app.buttons["notifications.focus.new"].firstMatch
        for _ in 0..<3 where !add.isHittable { app.swipeUp() }
        hit(add, "newFocusList")
        let type = app.descendants(matching: .any)["notifications.focus.type"].firstMatch
        hit(type, "listType")
        hit(app.buttons["Mentions only"].firstMatch, "listMentions")
        let name = app.textFields["notifications.focus.name"].firstMatch
        hit(name, "name")
        let label = "Example " + UUID().uuidString.prefix(6)
        name.typeText(String(label))
        let search = app.textFields["notifications.focus.search"].firstMatch
        hit(search, "matrix")
        search.typeText("@alice:example.test")
        hit(element("Add @alice:example.test"), "addSender")
        XCTAssertTrue(element("Selected senders (1)").waitForExistence(timeout: 5))
        hit(app.buttons["Save"].firstMatch, "save")
        hit(element(String(label)), "editList")
        XCTAssertTrue(element("Selected senders (1)").waitForExistence(timeout: 5))
        capture("focusList")
        hit(app.textFields["notifications.focus.name"].firstMatch, "editName")
        app.textFields["notifications.focus.name"].firstMatch.typeText(" update")
        hit(app.buttons["Cancel"].firstMatch, "cancel")
        hit(app.buttons["Discard Changes"].firstMatch, "discard")
        XCTAssertTrue(element(String(label)).waitForExistence(timeout: 5))
        capture("focusSettings")
        hit(app.buttons.matching(NSPredicate(format: "label == %@", "Delete " + String(label))).firstMatch, "deleteList")
        hit(app.buttons["Delete"].firstMatch, "confirmDelete")
        XCTAssertTrue(element(String(label)).waitForNonExistence(timeout: 5))
    }

    func testPushAndBridgeSettings() {
        fixture()
        hit(element("Account and Spaces"), "account")
        hit(app.buttons["Settings"], "settings")
        hit(element("Notifications"), "notifications")
        let enabled = app.switches["push.enabled"]
        XCTAssertTrue(enabled.waitForExistence(timeout: 10))
        XCTAssertEqual(enabled.value as? String, "1")
        XCTAssertTrue(element("Device priority").waitForExistence(timeout: 6))
        capture("pushDefault")
        let bridge = app.buttons["notifications.bridges"]
        for _ in 0..<4 where !bridge.isHittable { app.swipeUp() }
        hit(bridge, "bridgeStatus")
        XCTAssertTrue(element("WhatsApp").waitForExistence(timeout: 10))
        let picker = app.descendants(matching: .any)["bridge.notifications.whatsapp"].firstMatch
        if !picker.isHittable { app.swipeUp() }
        hit(picker, "bridgeLevel")
        hit(element("Mentions Only"), "mentions")
        XCTAssertTrue(element("Mentions Only").waitForExistence(timeout: 5) || (picker.value as? String) == "Mentions Only")
        capture("bridgeStatus")
        hit(app.buttons["Done"], "close")
        XCTAssertTrue(app.navigationBars["Notifications"].waitForExistence(timeout: 5))
    }

    func testAppIconAndNotificationSettings() {
        fixture()
        hit(element("Account and Spaces"), "account")
        hit(app.buttons["Settings"], "settings")
        hit(element("Appearance"), "appearance")
        let icons = app.descendants(matching: .any)["appearance.icon"].firstMatch
        for _ in 0..<12 where !icons.isHittable { app.swipeUp(velocity: .slow) }
        hit(icons, "icons")
        XCTAssertTrue(element("Ocean").waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["appIcon.default"].exists)
        XCTAssertTrue(app.buttons["appIcon.AppIcon-Violet"].exists)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "appIcon.")).count, 17)
        capture("appIcons")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        hit(element("Notifications"), "notifications")
        XCTAssertTrue(element("APNs environment").waitForExistence(timeout: 8))
        capture("notificationSettings")
    }

    func testDemoListPerformance() {
        start()
        enterDemo()
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [XCTCPUMetric(application: app), XCTMemoryMetric(application: app), XCTClockMetric()], options: options) {
            app.swipeUp(velocity: .fast)
            app.swipeUp(velocity: .fast)
            app.swipeDown(velocity: .fast)
            app.swipeDown(velocity: .fast)
        }
        capture("demoPerformance")
    }
}
extension Flow {
    func testVisibleRoomPreparedBeforeOpening() {
        start(["-metrix-ui-fixture", "-metrix-reader-fixture", "-metrix-prepare-fixture"])
        hit(element("서울 디자인 회의"), "openVisibleRoom")
        let newest = element("Prepared message 40")
        XCTAssertTrue(newest.waitForExistence(timeout: 5))
        XCTAssertTrue(app.frame.intersects(newest.frame))
        capture("preparedRoom")
    }

    func testColdRoomAndAccountCircle() {
        for size in ["22", "36"] {
            start(["-metrix-ui-fixture", "-metrix-reader-fixture", "-appearance.layout.profileSize", size])
            let account = app.buttons["spaces.open"].firstMatch
            XCTAssertTrue(account.waitForExistence(timeout: 15))
            XCTAssertTrue(account.isHittable)
            capture("accountCircle" + size)
            for visit in 1...2 {
                hit(element("서울 디자인 회의"), "openColdRoom")
                let latest = element("Sent message 40")
                XCTAssertTrue(latest.waitForExistence(timeout: 8))
                let initial = latest.frame
                let viewport = app.frame
                if !viewport.intersects(initial) { capture("offscreen-\(size)-\(visit)") }
                XCTAssertTrue(viewport.intersects(initial), "visit \(visit) at \(size): \(initial), viewport \(viewport)")
                let readers = app.buttons.matching(NSPredicate(format: "label == 'Read by'"))
                XCTAssertTrue(readers.firstMatch.waitForExistence(timeout: 6))
                Thread.sleep(forTimeInterval: 0.8)
                XCTAssertEqual(initial.midY, latest.frame.midY, accuracy: 3)
                XCTAssertLessThan(readers.firstMatch.frame.height, 50)
                capture("coldRoom" + size + "-" + String(visit))
                app.navigationBars.buttons.firstMatch.tap()
                XCTAssertTrue(account.waitForExistence(timeout: 6))
            }
            hit(account, "openSpaces")
            XCTAssertTrue(app.buttons["spaces.profile"].waitForExistence(timeout: 6))
        }
    }

    func testAvatarAcrossViews() {
        start(["-metrix-ui-fixture", "-metrix-wide-avatar"])
        let row = element("서울 디자인 회의")
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        XCTAssertTrue(element("Design Team").exists)
        capture("avatarListAndPins")
        hit(row, "openRoom")
        let picture = app.buttons["Conversation info"].firstMatch
        hit(picture, "openRoomInfo")
        XCTAssertTrue(app.navigationBars["Info"].waitForExistence(timeout: 8))
        capture("avatarRoomInfo")
        hit(app.navigationBars["Info"].buttons.firstMatch, "closeInfo")
        XCTAssertTrue(app.navigationBars["Info"].waitForNonExistence(timeout: 6))
        XCTAssertTrue(picture.waitForExistence(timeout: 6))
        XCTAssertTrue(picture.isHittable)
        capture("avatarReturn")
    }

    /// The header picture at both ends of its setting, upright and sideways.
    func testHeaderPictureSizes() {
        defer { XCUIDevice.shared.orientation = .portrait }
        for size in ["28", "64"] {
            start(["-metrix-ui-fixture", "-metrix-stream-fixture", "-metrix-wide-avatar", "-appearance.layout.headerPicture", size])
            hit(element("서울 디자인 회의"), "openStream")
            let picture = app.buttons.matching(NSPredicate(format: "label IN {'Show profile', 'Conversation info'}")).firstMatch
            XCTAssertTrue(picture.waitForExistence(timeout: 8))
            XCTAssertGreaterThanOrEqual(picture.frame.height, 44)
            let limit = max(44, CGFloat(Int(size)!)) + 1
            XCTAssertLessThanOrEqual(picture.frame.width, limit)
            XCTAssertLessThanOrEqual(picture.frame.height, limit)
            capture("header\(size)")
            XCUIDevice.shared.orientation = .landscapeLeft
            sleep(2)
            // The whole screen: the app's own picture is cut off sideways.
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "header\(size)Landscape"
            shot.lifetime = .keepAlways
            add(shot)
            XCTAssertTrue(picture.isHittable)
            XCUIDevice.shared.orientation = .portrait
            sleep(1)
        }
    }
}
extension Flow {
    private static let areas = ["list", "pins", "search", "header", "compose", "sendMenu", "message", "reactions", "media",
                                "info", "spaces", "calls", "banners", "pages"]
    private static func layout(size: String, gap: String) -> [String] {
        areas.map { $0 == "message" ? "messageDetail" : $0 }.flatMap {
            ["-appearance.layout.\($0)Size", size, "-appearance.layout.\($0)Gap", gap]
        }
    }
    /// Every part of the app has a page with its preview and two sliders.
    private func visitAreas(_ name: String, _ args: [String]) {
        start(["-metrix-ui-fixture"] + args)
        XCTAssertTrue(app.navigationBars["Messages"].waitForExistence(timeout: 25))
        openAppearance()
        for area in Self.areas {
            let link = app.descendants(matching: .any)["appearance.area." + area].firstMatch
            for _ in 0..<8 where !link.isHittable { app.swipeUp(velocity: .slow) }
            hit(link, area)
            let key = area == "message" ? "messageDetail" : area
            XCTAssertTrue(app.sliders["layout.\(key)Size"].waitForExistence(timeout: 6), area)
            XCTAssertTrue(app.sliders["layout.\(key)Gap"].isHittable, area)
            Thread.sleep(forTimeInterval: 0.6)
            capture("area-\(name)-\(area)")
            app.navigationBars.buttons.firstMatch.tap()
        }
    }
    func testNavigationStyle() {
        start(["-metrix-ui-fixture"])
        XCTAssertTrue(app.navigationBars["Messages"].waitForExistence(timeout: 25))
        capture("profile-glass")
        openAppearance()
        let fade = app.sliders["layout.headerFade"]
        let glass = app.switches["layout.profileGlass"].firstMatch
        XCTAssertTrue(fade.waitForExistence(timeout: 6))
        XCTAssertTrue(glass.isHittable)
        fade.adjust(toNormalizedSliderPosition: 0.65)
        glass.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(glass.value as? String, "0")
        hit(app.buttons["appearance.wwdc26"], "restore-navigation")
        XCTAssertEqual(glass.value as? String, "1")
        XCTAssertEqual(fade.value as? String, "0%")
        capture("default-navigation")
    }
    func testAreaPages() { visitAreas("usual", []) }
    func testAreaPagesLargest() { visitAreas("largest", Self.layout(size: "1.4", gap: "1.8")) }
    /// The app itself at both ends.
    func testAppAtLayoutLimits() {
        for (name, size, gap) in [("smallest", "0.8", "0.4"), ("largest", "1.4", "1.8")] {
            start(["-metrix-ui-fixture", "-metrix-stream-fixture"] + Self.layout(size: size, gap: gap))
            XCTAssertTrue(app.navigationBars["Messages"].waitForExistence(timeout: 25))
            capture("limit-\(name)-list")
            hit(element("서울 디자인 회의"), "room")
            let send = app.buttons["Send"]
            XCTAssertTrue(send.waitForExistence(timeout: 8))
            XCTAssertTrue(send.isHittable)
            capture("limit-\(name)-room")
        }
    }
}

extension Flow {
    func testConversationPinAndPersonShortcut() {
        let args = ["-metrix-ui-fixture", "-metrix-pin-fixture"]
        start(args + ["-metrix-reset-pin-fixture"])
        let room = element("서울 디자인 회의")
        XCTAssertTrue(room.waitForExistence(timeout: 12))
        room.press(forDuration: 0.9)
        hit(app.buttons["Pin"].firstMatch, "pinAction")
        let tile = element("서울 디자인 회의, Pinned")
        XCTAssertTrue(tile.waitForExistence(timeout: 8))
        capture("pinnedConversation")
        tile.press(forDuration: 0.9)
        hit(app.buttons["Unpin"].firstMatch, "unpinAction")
        let removed = tile.waitForNonExistence(timeout: 6)
        capture("afterUnpin")
        XCTAssertTrue(removed)
        XCTAssertTrue(element("Design Team, Pinned").exists)
        let bob = element("Bob Chen")
        XCTAssertTrue(bob.waitForExistence(timeout: 6))
        bob.press(forDuration: 0.9)
        hit(app.buttons["Pin Person"].firstMatch, "pinBob")
        let person = app.buttons["person.shortcut"].firstMatch
        XCTAssertTrue(person.waitForExistence(timeout: 8))
        capture("pinnedPerson")
        start(args)
        XCTAssertTrue(person.waitForExistence(timeout: 10))
        hit(person, "openPinnedDM")
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 8))
        hit(app.buttons["Show profile"].firstMatch, "profile")
        hit(app.buttons["person.pin"].firstMatch, "unpinBob")
        start(args)
        XCTAssertTrue(bob.waitForExistence(timeout: 10))
        XCTAssertFalse(person.exists)
    }

    func testQuickReactionPalette() {
        start(["-metrix-ui-fixture", "-metrix-reader-fixture"])
        hit(element("서울 디자인 회의"), "openForReactions")
        let message = element("Sent message 40")
        XCTAssertTrue(message.waitForExistence(timeout: 8))
        message.press(forDuration: 0.9)
        let more = app.buttons["More Reactions"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        capture("quickReactions")
        hit(more, "openMore")
        let keyboard = app.buttons["More Emoji"].firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 6))
        XCTAssertTrue(keyboard.isHittable)
        XCTAssertTrue(app.frame.contains(keyboard.frame))
        capture("moreReactions")
    }
}

extension Flow {
    func testHeaderBackgroundModes() {
        for mode in ["transparent", "black", "white", "automatic"] {
            start(["-metrix-ui-fixture", "-metrix-reader-fixture", "-appearance.conversationBackdrop", mode,
                   "-appearance.layout.headerFade", mode == "transparent" ? "0" : "0.95"])
            hit(element("서울 디자인 회의"), "openBackdrop")
            XCTAssertTrue(element("Sent message 40").waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["Conversation info"].firstMatch.isHittable)
            capture("backdrop" + mode)
            app.terminate()
        }
    }
}

extension Flow {
    func testMediaGalleryCards() {
        start(["-metrix-ui-fixture", "-metrix-reader-fixture", "-metrix-gallery-fixture"])
        hit(element("서울 디자인 회의"), "openGalleryRoom")
        hit(app.buttons["Conversation info"].firstMatch, "info")
        hit(element("Photos and Videos"), "gallery")
        for kind in ["Photos", "Videos", "Files"] {
            hit(element(kind), kind)
            XCTAssertTrue(app.navigationBars["Media"].firstMatch.waitForExistence(timeout: 5))
            capture("gallery" + kind)
        }
    }
}

extension Flow {
    func testWebPPlayback() throws {
        for mode in ["always", "never"] {
            start(["-metrix-ui-fixture", "-metrix-reader-fixture", "-metrix-webp-fixture", "-behavior.animateWebP", mode])
            hit(element("서울 디자인 회의"), "openWebP")
            var colors = Set<Int>()
            // Sample the two solid fixture colors, ignoring clock and chrome.
            for frame in 0..<12 {
                let shot = app.screenshot()
                let bitmap = try XCTUnwrap(shot.image.cgImage)
                let context = try XCTUnwrap(CGContext(data: nil, width: 128, height: 256, bitsPerComponent: 8,
                    bytesPerRow: 512, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(bitmap, in: CGRect(x: 0, y: 0, width: 128, height: 256))
                let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
                var orange = 0, gold = 0
                for i in stride(from: 0, to: 512 * 256, by: 4) where pixels[i] > 220 && pixels[i + 2] < 60 {
                    if pixels[i + 1] < 150 { orange += 1 } else { gold += 1 }
                }
                if orange > 500 { colors.insert(0) }
                if gold > 500 { colors.insert(1) }
                if colors.count == 2 || frame == 11 {
                    capture("webp" + mode)
                    break
                }
            }
            XCTAssertEqual(colors, mode == "always" ? [0, 1] : [0])
            app.terminate()
        }
    }
}

extension Flow {
    func testLocalVideoFixturePlayback() {
        start(["-metrix-ui-fixture", "-metrix-reader-fixture", "-metrix-video-fixture"])
        hit(element("서울 디자인 회의"), "openVideoFixtureRoom")
        hit(app.buttons["Conversation info"].firstMatch, "info")
        hit(element("Photos and Videos"), "gallery")
        hit(element("Videos"), "videos")
        hit(element("qa-video.mp4"), "playVideo")
        let close = app.buttons["Close"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        let player = app.descendants(matching: .any)["media.videoPlayer"].firstMatch
        XCTAssertTrue(player.waitForExistence(timeout: 8))
        XCTAssertFalse(element("Can’t Play Video").exists)
        capture("videoPlayer")
        XCTAssertTrue(player.exists)
        capture("videoPlaying")
        hit(close, "closeVideo")
        XCTAssertTrue(app.navigationBars["Media"].waitForExistence(timeout: 6))
    }
}

extension Flow {
    func testPhotoAndMissingVideo() {
        start(["-metrix-ui-fixture", "-metrix-reader-fixture", "-metrix-gallery-fixture"])
        hit(element("서울 디자인 회의"), "openGalleryRoom")
        hit(app.buttons["Conversation info"].firstMatch, "info")
        hit(element("Photos and Videos"), "gallery")
        hit(element("Photo from Mina"), "showPhoto")
        let close = app.buttons["Close"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Share Original"].firstMatch.waitForExistence(timeout: 8))
        capture("photoViewer")
        hit(close, "closePhoto")
        hit(element("Videos"), "videos")
        hit(element("Garden.mov"), "openMissingVideo")
        XCTAssertTrue(app.buttons["Retry"].firstMatch.waitForExistence(timeout: 8))
        hit(app.buttons["Retry"].firstMatch, "retryMissing")
        XCTAssertTrue(app.buttons["Retry"].firstMatch.waitForExistence(timeout: 8))
        capture("missingVideo")
        hit(close, "closeMissing")
    }
}

extension Flow {
    func testIndividualPhotoEdits() throws {
        start(["-metrix-ui-fixture", "-metrix-reader-fixture", "-metrix-edit-photos"])
        hit(element("서울 디자인 회의"), "photoRoom")
        let photos = app.buttons.matching(identifier: "attachment.editPhoto")
        let first = photos.element(boundBy: 0), second = photos.element(boundBy: 1)
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        XCTAssertEqual(photos.count, 2)
        capture("stagedPhotos")
        hit(second, "secondPhoto")
        let canvas = app.descendants(matching: .any)["photo.canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 6))
        func draw() {
            canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.3))
                .press(forDuration: 0.1, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.7)))
        }
        draw()
        let done = app.buttons["photo.done"]
        XCTAssertTrue(done.isEnabled)
        hit(app.buttons["Undo"], "undo")
        XCTAssertFalse(done.isEnabled)
        draw()
        capture("inkPhoto")
        for tool in ["Box", "Circle", "Mosaic"] {
            hit(app.buttons[tool], tool)
            draw()
        }
        hit(app.buttons["Text"], "textTool")
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.4)).tap()
        let textPrompt = app.alerts["Add Text"]
        XCTAssertTrue(textPrompt.waitForExistence(timeout: 5))
        textPrompt.textFields.firstMatch.tap()
        textPrompt.textFields.firstMatch.typeText("Photo note")
        hit(textPrompt.buttons["Add"], "addText")
        hit(app.buttons["Adjust"], "adjust")
        let brightness = app.sliders["Brightness"]
        XCTAssertTrue(brightness.waitForExistence(timeout: 5))
        brightness.adjust(toNormalizedSliderPosition: 0.7)
        hit(app.buttons["Crop"], "crop")
        let handle = app.descendants(matching: .any)["photo.corner.0"]
        XCTAssertTrue(handle.waitForExistence(timeout: 5))
        handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.15)))
        capture("cropPhoto")
        hit(done, "applyPhoto")
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertEqual(first.value as? String, "sample-0.jpg")
        XCTAssertEqual(second.value as? String, "sample-1.png")
        capture("editedPhotos")
        hit(first, "firstPhoto")
        XCTAssertTrue(canvas.waitForExistence(timeout: 6))
        draw()
        hit(app.buttons["photo.cancel"], "cancelPhoto")
        XCTAssertTrue(first.waitForExistence(timeout: 6))
        XCTAssertEqual(first.value as? String, "sample-0.jpg")
        XCTAssertEqual(second.value as? String, "sample-1.png")
        hit(second, "reopenPhoto")
        XCTAssertTrue(canvas.waitForExistence(timeout: 6))
        XCTAssertEqual(canvas.frame.width / canvas.frame.height, 450.0 / 340.0, accuracy: 0.05)
        capture("savedPhoto")
        hit(app.buttons["photo.cancel"], "closePhoto")
    }
}

extension Flow {
    func testCallsWorkspaceSwitchesFromMessages() {
        fixture()
        hit(app.buttons["calls.open"], "calls")
        XCTAssertTrue(app.navigationBars["Calls"].waitForExistence(timeout: 8))
        XCTAssertTrue(element("No Recent Metrix Calls").waitForExistence(timeout: 5))
        hit(app.buttons["Dial"], "dial")
        XCTAssertTrue(element("Nearby Voice").waitForExistence(timeout: 5))
        hit(app.buttons["5"], "digit")
        XCTAssertEqual(app.staticTexts["calls.dial.number"].label, "5")
        XCTAssertFalse(app.buttons["Call in Phone"].isEnabled)
        hit(app.buttons["Contacts"], "contacts")
        XCTAssertTrue(element("No Linked Contacts").waitForExistence(timeout: 5))
        hit(app.buttons["Messages"], "messagesTab")
        XCTAssertTrue(app.navigationBars["Messages"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.navigationBars["New Message"].exists)
        hit(app.buttons["calls.open"], "callsAgain")
        XCTAssertTrue(app.navigationBars["Calls"].waitForExistence(timeout: 8))
        hit(app.buttons["calls.close"], "closeCalls")
        XCTAssertTrue(app.navigationBars["Messages"].waitForExistence(timeout: 8))
    }

    func testLocalStorageSettings() {
        fixture()
        hit(app.buttons["spaces.open"], "account")
        hit(app.buttons["Settings"], "settings")
        let storage = element("Local Storage")
        for _ in 0..<3 where !storage.isHittable { app.swipeUp() }
        hit(storage, "localStorage")
        XCTAssertTrue(app.navigationBars["Local Storage"].waitForExistence(timeout: 8))
        XCTAssertTrue(element("Saved Media").waitForExistence(timeout: 5))
        XCTAssertTrue(element("No saved media on this device.").waitForExistence(timeout: 8))
    }

    func testReadByOpensReaderProfile() {
        start(["-metrix-ui-fixture", "-metrix-reader-fixture"])
        hit(element("서울 디자인 회의"), "readerRoom")
        let latest = app.otherElements.matching(NSPredicate(format: "label CONTAINS %@", "Sent message 40")).firstMatch
        hit(latest.buttons["Read by"].firstMatch, "readByBadge")
        let reader = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "@reader:example.org")).firstMatch
        hit(reader, "readerProfile")
        XCTAssertTrue(app.buttons["View Picture"].waitForExistence(timeout: 8))
        XCTAssertTrue(element("@reader:example.org").waitForExistence(timeout: 5))
    }

    func testConversationIcon() {
        func openInfo() {
            fixture()
            hit(element("서울 디자인 회의"), "room")
            hit(app.buttons["Conversation info"].firstMatch, "info")
            XCTAssertTrue(app.navigationBars["Info"].waitForExistence(timeout: 8))
        }
        openInfo()
        let change = app.buttons["room.changeIcon"]
        hit(change, "change")
        let rocket = app.buttons["room.icon.🚀"]
        XCTAssertTrue(rocket.waitForExistence(timeout: 6))
        capture("iconPicker")
        hit(rocket, "rocket")
        XCTAssertTrue(rocket.waitForNonExistence(timeout: 6))
        capture("iconChanged")
        hit(app.navigationBars["Info"].buttons.firstMatch, "done")
        XCTAssertTrue(app.navigationBars["Info"].waitForNonExistence(timeout: 6))
        capture("iconHeader")
        app.terminate()
        openInfo()
        hit(change, "changeAgain")
        let reset = app.buttons["room.defaultIcon"]
        XCTAssertTrue(reset.waitForExistence(timeout: 6))
        capture("iconRelaunch")
        hit(reset, "default")
        XCTAssertTrue(reset.waitForNonExistence(timeout: 6))
        hit(change, "checkDefault")
        XCTAssertTrue(rocket.waitForExistence(timeout: 6))
        XCTAssertFalse(reset.exists)
    }

    func testRoundingControls() {
        fixture()
        openAppearance()
        let link = app.descendants(matching: .any)["appearance.rounding"].firstMatch
        for _ in 0..<4 where !link.isHittable { app.swipeUp(velocity: .slow) }
        hit(link, "rounding")
        let icon = app.sliders["layout.roomCorners"]
        XCTAssertTrue(icon.waitForExistence(timeout: 6))
        capture("rounding")
        icon.adjust(toNormalizedSliderPosition: 0)
        XCTAssertEqual(icon.value as? String, "0%")
        app.sliders["layout.radius"].adjust(toNormalizedSliderPosition: 0)
        app.sliders["layout.fieldRadius"].adjust(toNormalizedSliderPosition: 0)
        app.sliders["layout.corners"].adjust(toNormalizedSliderPosition: 0)
        capture("squareCorners")
        hit(app.buttons["layout.reset"], "reset")
        XCTAssertEqual(icon.value as? String, "100%")
        capture("roundingReset")
    }
}

extension Flow {
    func testMediaStripAndReturnToMessage() {
        start(["-metrix-ui-fixture", "-metrix-reader-fixture", "-metrix-gallery-fixture"])
        hit(element("서울 디자인 회의"), "openMediaRoom")
        hit(app.buttons["Conversation info"].firstMatch, "showMediaInfo")
        hit(element("Photos and Videos"), "openMedia")
        let photo = app.buttons["gallery.photo.beach"].firstMatch
        hit(photo, "openPhoto")
        let next = app.buttons["Next attachment"].firstMatch
        if !next.waitForExistence(timeout: 3) && photo.exists { photo.tap() }
        hit(next, "nextPhoto")
        XCTAssertTrue(app.buttons["Previous attachment"].firstMatch.isEnabled)
        capture("mediaStrip")
        hit(app.buttons["media.showMessage"].firstMatch, "jumpFromMedia")
        let origin = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label MATCHES %@", ".*Sent message 2([^0-9].*)?")).firstMatch
        XCTAssertTrue(origin.waitForExistence(timeout: 10))
        XCTAssertTrue(origin.frame.intersects(app.frame))
        XCTAssertFalse(app.navigationBars["Media"].exists)
        capture("mediaOrigin")
    }

    func testLongMessagePreview() {
        start(["-metrix-ui-fixture", "-metrix-reader-fixture", "-metrix-long-preview"])
        hit(element("서울 디자인 회의"), "openLongMessage")
        let body = element("A long message with multiple lines")
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        let visible = body.frame.intersection(app.frame)
        XCTAssertFalse(visible.isEmpty)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: visible.midX, dy: visible.midY))
            .press(forDuration: 0.9)
        XCTAssertTrue(app.buttons["More Reactions"].firstMatch.waitForExistence(timeout: 6))
        capture("longMenu")
    }

    func testDeviceLabelsAndPreview() {
        fixture()
        hit(app.buttons["spaces.open"], "spaces")
        hit(app.buttons["Settings"], "openSettings")
        let row = element("Devices & Sync")
        for _ in 0..<3 where !row.isHittable { app.swipeUp() }
        hit(row, "devices")
        let name = element("Metrix · Work")
        for _ in 0..<4 where !name.isHittable { app.swipeUp() }
        capture("devices")
        hit(name, "editDevice")
        XCTAssertTrue(element("Device type").waitForExistence(timeout: 6))
        capture("deviceEditor")
        hit(app.buttons["device.cancel"].firstMatch, "cancelDevice")
        XCTAssertTrue(app.navigationBars["Devices & Sync"].waitForExistence(timeout: 5))
    }
}

extension Flow {
    func testChatPreferencesAndLinks() {
        fixture()
        hit(app.buttons["spaces.open"], "account")
        hit(app.buttons["Settings"], "settings")
        let behavior = element("Behavior")
        for _ in 0..<3 where !behavior.isHittable { app.swipeUp() }
        hit(behavior, "behavior")
        let manual = app.switches.matching(NSPredicate(format: "label CONTAINS %@", "Mark as Read Manually")).firstMatch
        for _ in 0..<4 where !manual.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(manual.waitForExistence(timeout: 5))
        let old = manual.value as? String
        manual.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        XCTAssertNotEqual(manual.value as? String, old)
        capture("manualRead")
        manual.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        XCTAssertEqual(manual.value as? String, old)
        let links = element("Space Links")
        for _ in 0..<3 where !links.isHittable { app.swipeUp(velocity: .slow) }
        hit(links, "spaceLinks")
        XCTAssertTrue(element("Associated App").waitForExistence(timeout: 5))
        capture("bridgeRules")
        app.navigationBars.buttons.firstMatch.tap()
        let spacing = app.sliders["Letter Spacing"].firstMatch
        for _ in 0..<4 where !spacing.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(spacing.waitForExistence(timeout: 6))
        spacing.adjust(toNormalizedSliderPosition: 0.7)
        capture("spacing")
        let reset = element("Use System Spacing")
        if !reset.isHittable { app.swipeUp(velocity: .slow) }
        hit(reset, "spacingReset")
    }

    func testReadingPositionDuringTraffic() {
        start(["-metrix-ui-fixture", "-metrix-stream-fixture"])
        hit(element("서울 디자인 회의"), "stream")
        XCTAssertTrue(element("Live update").waitForExistence(timeout: 10))
        app.swipeDown(velocity: .slow)
        let latest = app.buttons["Scroll to Latest Messages"]
        XCTAssertTrue(latest.waitForExistence(timeout: 6))
        Thread.sleep(forTimeInterval: 0.8)
        let rows = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "History row")).allElementsBoundByIndex
        guard let middle = rows.min(by: { abs($0.frame.midY - app.frame.midY) < abs($1.frame.midY - app.frame.midY) }) else {
            capture("noHistoryAnchor")
            XCTFail("No visible history row")
            return
        }
        let label = middle.label
        let y = middle.frame.midY
        capture("positionBefore")
        Thread.sleep(forTimeInterval: 3)
        let retained = app.staticTexts[label].firstMatch
        XCTAssertTrue(retained.exists)
        XCTAssertEqual(retained.frame.midY, y, accuracy: 2)
        capture("positionAfter")
        hit(latest, "returnToLive")
        XCTAssertTrue(latest.waitForNonExistence(timeout: 8))
        capture("positionLive")
    }
}

extension Flow {
    func testCompactPinReturnsUnselected() {
        start(["-metrix-ui-fixture", "-metrix-pin-fixture", "-metrix-reset-pin-fixture"])
        let tile = element("Design Team, Pinned")
        hit(tile, "openPinnedConversation")
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 8))
        hit(app.navigationBars.buttons.firstMatch, "backToPins")
        XCTAssertTrue(tile.waitForExistence(timeout: 6))
        XCTAssertFalse(tile.isSelected)
        capture("pinAfterReturn")
    }

    func testHistorySettings() {
        fixture()
        hit(app.buttons["spaces.open"], "account")
        hit(app.buttons["Settings"], "settings")
        let behavior = element("Behavior")
        for _ in 0..<3 where !behavior.isHittable { app.swipeUp() }
        hit(behavior, "behavior")
        let history = app.switches.matching(NSPredicate(format: "label CONTAINS %@", "Keep Edit and Deletion History")).firstMatch
        for _ in 0..<4 where !history.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        let saved = history.value as? String
        let toggle = history.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5))
        if saved != "1" { toggle.tap() }
        let forever = app.switches.matching(NSPredicate(format: "label CONTAINS %@", "Keep Forever")).firstMatch
        XCTAssertTrue(forever.waitForExistence(timeout: 5))
        if !forever.isHittable { app.swipeUp(velocity: .slow) }
        capture("historyRetention")
        let old = forever.value as? String
        let control = forever.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5))
        control.tap()
        XCTAssertNotEqual(forever.value as? String, old)
        control.tap()
        XCTAssertEqual(forever.value as? String, old)
        if saved != "1" { history.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap() }
        XCTAssertEqual(history.value as? String, saved)
    }
}
