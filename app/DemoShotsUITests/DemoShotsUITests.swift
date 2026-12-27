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

    private func press(_ key: XCUIKeyboardKey) { app.typeKey(key, modifierFlags: []) }

    private func waitForPosition(_ prefix: String, _ why: String) {
        let match = NSPredicate(format: "label BEGINSWITH %@", prefix)
        let position = app.staticTexts.matching(identifier: "deck.position").matching(match).firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "\(why): expected \(prefix), got \(any("deck.position").label)")
    }

    private func waitForComparePage(_ index: Int, _ why: String) {
        let selected = app.descendants(matching: .any).matching(identifier: "compare.thumb.\(index)")
            .matching(NSPredicate(format: "isSelected == true")).firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 10), why)
    }

    /// Position in the deck ("3 OF 32" -> 3).
    private func position() -> Int { Int(any("deck.position").label.split(separator: " ").first ?? "") ?? -1 }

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

        // The newest month holds a near-duplicate burst: open Compare, then leave it.
        let pill = app.buttons["deck.comparePill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 15), "Compare pill on the burst")
        pill.tap()
        XCTAssertTrue(app.staticTexts["Compare"].waitForExistence(timeout: 10))
        shot("05-compare", delay: 3)
        // Arrow keys page Compare and leave it, like its swipes.
        // Left stops at the first photo, so extra presses give a known start.
        for _ in 0..<6 { press(.leftArrow) }
        waitForComparePage(0, "left arrow pages back")
        press(.rightArrow)
        waitForComparePage(1, "right arrow pages forward")
        shot("06-compare-after-right-arrow", delay: 1)
        press(.downArrow)
        XCTAssertTrue(any("deck.position").waitForExistence(timeout: 10), "down arrow leaves Compare")

        // Back on the deck (this also proves the card took the keyboard back):
        // right keeps, left marks for deletion, and each moves one photo on.
        let start = position()
        XCTAssertGreaterThan(start, 0, "readable deck position")
        press(.rightArrow)
        waitForPosition("\(start + 1) OF", "right arrow keeps")
        XCTAssertFalse(any("deck.pendingCount").exists, "keep marks nothing for deletion")
        press(.leftArrow)
        waitForPosition("\(start + 2) OF", "left arrow deletes")
        XCTAssertEqual(any("deck.pendingCount").label, "1", "left arrow marked one photo")
        shot("07-deck-after-arrows", delay: 1)

        let title = any("deck.title")
        XCTAssertTrue(title.waitForExistence(timeout: 10), "deck title after compare")
        title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)),
                   withVelocity: .default, thenHoldForDuration: 0.1)
        XCTAssertTrue(app.staticTexts["My life"].waitForExistence(timeout: 15))
        shot("02-my-life-grid", delay: 3)
        // The oldest month is seeded last, so its card means seeding finished.
        XCTAssertTrue(scrollTo(any("monthCard.2024-01")), "oldest month seeded")
        shot("03-my-life-oldest", delay: 2)
    }
}
