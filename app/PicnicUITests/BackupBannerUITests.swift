import XCTest

/// A swipe the server never took stays on the phone across a relaunch and is
/// counted on screen. Attaches the banner and its list as screenshots.
/// `--offline-events` makes the DEBUG journal's send fail like no network.
final class BackupBannerUITests: XCTestCase {
    private func launch(_ flags: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--seed-library", "--offline-events"] + flags
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for container in [app, springboard] {
            let allow = container.buttons["Allow Full Access"]
            if allow.waitForExistence(timeout: 5) { allow.tap(); break }
        }
        return app
    }

    private func attach(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testUnsentSwipeIsCountedAfterRelaunch() {
        let first = launch(["--reset-sort-state"])
        let card = first.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 120), "deck should open on launch")
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: card.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)))
        sleep(2)
        first.terminate()

        let app = launch(["--skip-auto-open-deck"])
        let banner = app.descendants(matching: .any)["notBackedUpBanner"].firstMatch
        // Shown only once the swipe has waited more than ten seconds.
        let shown = banner.waitForExistence(timeout: 90)
        attach("backup-banner", app)
        XCTAssertTrue(shown, "an unsent swipe must be counted on screen")
        XCTAssertGreaterThanOrEqual(banner.frame.height, 44, "big enough to tap")
        banner.tap()
        let list = app.descendants(matching: .any)["notBackedUpList"].firstMatch
        let opened = list.waitForExistence(timeout: 10)
        attach("backup-list", app)
        XCTAssertTrue(opened)
        XCTAssertTrue(app.staticTexts["Not backed up"].waitForExistence(timeout: 5), "the sheet has a title")
        let close = app.buttons["Close"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 5), "and a way out other than swiping")
        close.tap()
        XCTAssertTrue(list.waitForNonExistence(timeout: 10))
    }

    func testMixedRowsStackedBannersAndDeckCount() {
        let app = launch(["--reset-sort-state", "--seed-backup-mix", "--skip-auto-open-deck"])
        let banner = app.buttons["notBackedUpBanner"].firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 90))
        app.swipeUp()
        attach("pill-stacked-over-photos", app)
        banner.tap()
        XCTAssertTrue(app.staticTexts["Keep · Dec 2024"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Delete · Nov 2024"].exists)
        XCTAssertTrue(app.staticTexts["Skip · Oliver! album"].exists)
        XCTAssertTrue(app.staticTexts["Trim · Oliver! album"].exists)
        XCTAssertTrue(app.staticTexts["Group compared"].exists)
        XCTAssertTrue(app.staticTexts["Keep · Dec 5, 2024, 3:42 PM"].exists, "a dated photo is named by its own time")
        XCTAssertTrue(app.buttons["Send now"].exists)
        attach("sheet-mixed", app)
        app.terminate()

        let deck = launch([])
        let count = deck.buttons["deck.notBackedUp"].firstMatch
        XCTAssertTrue(count.waitForExistence(timeout: 120))
        attach("deck-count", deck)
        XCTAssertEqual(count.label, "125 not backed up")
        let title = deck.descendants(matching: .any).matching(identifier: "deck.title").allElementsBoundByIndex
        XCTAssertFalse(title.isEmpty)
        for text in title {
            XCTAssertLessThanOrEqual(count.frame.maxX, text.frame.minX, "three digits must not reach the title")
        }
        deck.terminate()

        launch(["--reset-sort-state", "--skip-auto-open-deck"]).terminate()
    }
}
