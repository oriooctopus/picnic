import XCTest

/// Drives the demo build from a plain launch (no launch arguments) and saves
/// named screenshots of the main screens.
final class DemoShotsUITests: XCTestCase {
    private var app: XCUIApplication!
    private var dir: URL?

    override func setUpWithError() throws {
        continueAfterFailure = true
        if let path = ProcessInfo.processInfo.environment["DEMO_SHOT_DIR"] {
            dir = URL(fileURLWithPath: path)
            try? FileManager.default.createDirectory(at: dir!, withIntermediateDirectories: true)
        }
        app = XCUIApplication()
    }

    private func shot(_ name: String, delay: TimeInterval = 1.5) {
        Thread.sleep(forTimeInterval: delay)
        let s = app.screenshot()
        let a = XCTAttachment(screenshot: s)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
        if let dir { try? s.pngRepresentation.write(to: dir.appendingPathComponent("\(name).png")) }
    }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func scrollTo(_ el: XCUIElement) -> Bool {
        if el.waitForExistence(timeout: 5) { return true }
        for _ in 0..<8 { app.swipeDown(); if el.waitForExistence(timeout: 1) { return true } }
        for _ in 0..<16 { app.swipeUp(); if el.waitForExistence(timeout: 1) { return true } }
        return false
    }

    func testDemoWalk() throws {
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for c in [app!, springboard] {
            let allow = c.buttons["Allow Full Access"]
            if allow.waitForExistence(timeout: 4) { allow.tap(); break }
        }

        // Seeding runs on first launch; the app then opens the newest month's deck.
        let card = any("deck.card")
        XCTAssertTrue(card.waitForExistence(timeout: 240), "deck should open once the library is seeded")
        shot("01-swipe-deck-latest-month", delay: 3)

        let title = any("deck.title")
        title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)),
                   withVelocity: .default, thenHoldForDuration: 0.1)
        XCTAssertTrue(app.staticTexts["My life"].waitForExistence(timeout: 15))
        shot("02-my-life-grid", delay: 3)
        app.swipeDown()
        shot("03-my-life-grid-older-months")

        let month = any("monthCard.2025-12")
        XCTAssertTrue(scrollTo(month), "December 2025 card")
        month.tap()
        XCTAssertTrue(card.waitForExistence(timeout: 20))
        shot("04-swipe-deck-december", delay: 3)
        let pill = app.buttons["deck.comparePill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "Compare pill on the burst")
        pill.tap()
        XCTAssertTrue(app.staticTexts["Compare"].waitForExistence(timeout: 10))
        shot("05-compare", delay: 3)

        // Back out to the tab bar and show Utilities.
        // The X is disabled until a photo is sorted; swipe down from the header instead.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)),
                   withVelocity: .default, thenHoldForDuration: 0.1)
        XCTAssertTrue(title.waitForExistence(timeout: 10), "deck title after compare")
        let close = app.buttons["deck.commit"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), "deck.commit")
        close.tap()
        XCTAssertTrue(app.buttons["tab.utilities"].waitForExistence(timeout: 15), "tab.utilities")
        app.buttons["tab.utilities"].tap()
        XCTAssertTrue(app.staticTexts["utilities.title"].waitForExistence(timeout: 10) || app.staticTexts["Utilities"].waitForExistence(timeout: 10))
        shot("06-utilities", delay: 2)
    }
}
