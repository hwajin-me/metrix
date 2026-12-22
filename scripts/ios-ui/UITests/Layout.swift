import XCTest

@MainActor extension Flow {
    /// Rows of one line each stand equally far apart, the newest just above
    /// the compose bar, wherever they were first measured.
    func testRowsKeepTheirHeight() {
        start(["-metrix-ui-fixture", "-metrix-stream-fixture"])
        hit(element("서울 디자인 회의"), "room")
        let input = app.textViews.firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 12))
        for step in ["opened", "typing"] {
            if step == "typing" {
                input.tap()
                XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 8))
            }
            sleep(1)
            capture("rows-" + step)
            // One snapshot: messages keep coming in.
            guard let tree = try? app.snapshot() else { return XCTFail("no snapshot") }
            var tops: [CGFloat] = [], fields: [CGRect] = []
            func walk(_ node: any XCUIElementSnapshot) {
                if node.elementType == .textView { fields.append(node.frame) }
                if node.label.hasPrefix("History row") || node.label.contains("Live update") || node.label.contains(". History row"),
                   node.frame.height > 0 { tops.append(node.frame.maxY.rounded()) }
                node.children.forEach(walk)
            }
            walk(tree)
            let field = fields.map(\.minY).max() ?? 0
            let rows = Set(tops).sorted().filter { $0 > 180 && $0 < field + 20 }
            XCTAssertGreaterThan(rows.count, 4, step)
            let gaps = zip(rows.dropFirst(), rows).map { $0 - $1 }.filter { $0 > 12 }
            XCTAssertLessThan((gaps.max() ?? 0) - (gaps.min() ?? 0), 14, "\(step): \(gaps)")
            XCTAssertLessThan(field - (rows.last ?? 0), 40, "\(step): the newest is not at the bottom")
        }
    }
}
