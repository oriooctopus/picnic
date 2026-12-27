import XCTest

/// Full-UI visual walkthrough: seeds a real photo library via PhotoKit
/// (`--seed-library` launch argument, see SeedLibrary.swift), then drives
/// every screen/interaction state named in the visual-walk task and captures
/// a named screenshot at each step.
///
/// Split into one independent `test0N...` method per screen/state so a
/// single failing assertion can't take out the whole walkthrough — XCTest
/// runs test methods alphabetically, hence the zero-padded numeric prefixes,
/// and each method re-launches the app from scratch via `setUp` (seeding is
/// idempotent) and navigates from the launch state to the screen it covers.
/// `continueAfterFailure = true` additionally lets a soft failure *within* a
/// method keep going, so later captures/asserts in that same method still
/// run and report their own signal instead of aborting silently.
///
/// Screenshots are saved two ways:
///  1. As XCTAttachments (`.keepAlways`) — visible in the .xcresult bundle.
///  2. Directly to a flat directory via `WALKTHROUGH_SCREENSHOT_DIR` (this
///     process is the host-side XCTest runner, not the sandboxed app, so
///     writing to an arbitrary path here works). The workflow's authoritative
///     extraction step still re-derives the same named PNGs from the
///     .xcresult via xcparse, in case this direct write isn't reachable in a
///     given CI sandbox configuration.
final class WalkthroughUITests: XCTestCase {
    private var app: XCUIApplication!
    private var screenshotDir: URL?

    override func setUpWithError() throws {
        // Soft-fail: a single bad assertion inside a test method must not
        // abort the rest of that method's steps/captures — each method is
        // already isolated from the others by XCTest itself.
        continueAfterFailure = true
        app = XCUIApplication()
        app.launchArguments = Self.baseLaunchArguments

        if let dir = ProcessInfo.processInfo.environment["WALKTHROUGH_SCREENSHOT_DIR"] {
            let url = URL(fileURLWithPath: dir)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            screenshotDir = url
        }

        app.launch()
        dismissPhotoPermissionSheetIfPresent()
    }

    override func tearDown() {
        // Always leave a picture of the final state — failing asserts
        // otherwise capture nothing at the moment of failure. Suffixed with
        // the test method name so every test's final state survives (they
        // all run in the same job); see extract_walkthrough_screenshots.py's
        // EXPECTED list for the exact names this produces.
        capture("99-final-\(currentTestMethodName())", delay: 0.2)
        super.tearDown()
    }

    /// XCTest's `name` reads like "-[WalkthroughUITests test01MyLifeGrid]" —
    /// pull out just the method name for use in a filesystem-safe capture
    /// name.
    private func currentTestMethodName() -> String {
        name
            .components(separatedBy: " ")
            .last?
            .trimmingCharacters(in: CharacterSet(charactersIn: "]"))
            ?? "unknown"
    }

    /// The simctl TCC grants don't reliably yield FULL photo access on the
    /// runner's simulator — the app can come up behind the system
    /// "requesting additional access" sheet (Limit Access… / Allow Full
    /// Access / Keep Add Only). Tap Allow Full Access wherever it surfaces
    /// (in-process sheet or springboard alert).
    private func dismissPhotoPermissionSheetIfPresent() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for container in [app!, springboard] {
            let allow = container.buttons["Allow Full Access"]
            if allow.waitForExistence(timeout: 5) {
                allow.tap()
                Thread.sleep(forTimeInterval: 2.0)
                return
            }
        }
    }

    /// Returns the screenshot it saved so a test can also read its pixels.
    @discardableResult
    private func capture(_ name: String, delay: TimeInterval = 1.0) -> XCUIScreenshot {
        Thread.sleep(forTimeInterval: delay)
        let screenshot = app.screenshot()

        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        if let dir = screenshotDir {
            let fileURL = dir.appendingPathComponent("\(name).png")
            try? screenshot.pngRepresentation.write(to: fileURL)
        }
        return screenshot
    }

    /// Tap away from a popover to dismiss it. Prefers UIKit's
    /// system-inserted dismiss-region element — a full-screen `Other` with
    /// identifier `PopoverDismissRegion` (confirmed via an ax-tree dump
    /// attached to CI run 31821936026, captured while the hide-sorted
    /// popover was open: `Other, {{0,0},{390,844}}, identifier:
    /// 'PopoverDismissRegion', label: 'dismiss popup'`) — over a blind
    /// coordinate tap, which at a fixed `dy: 0.04` offset does not reliably
    /// land inside that region (it's roughly the status bar) and was
    /// letting the popover survive past screenshot baselines. Falls back to
    /// the coordinate tap only when the region is absent, which is a
    /// legitimate no-op for the several callers that invoke this
    /// defensively with nothing presented.
    ///
    /// Then VERIFIES the dismissal instead of assuming it: waits for
    /// `deck.hideSortedToggle` — the only popover this helper is ever used
    /// to dismiss (every call site opens it via `deck.filter`) — to stop
    /// existing, and fails loudly if it doesn't. A helper that silently
    /// half-works is what let the filmstrip pixel-diff baseline get
    /// captured with the popover still on screen in the first place.
    /// "Never existed" (defensive callers) counts as success, not failure.
    private func tapOutside() {
        let dismissRegion = app.otherElements["PopoverDismissRegion"]
        if dismissRegion.waitForExistence(timeout: 2) {
            dismissRegion.tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.04)).tap()
        }
        Thread.sleep(forTimeInterval: 1.0)

        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        if sortedPicsToggle.exists {
            let toggleGone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: sortedPicsToggle)
            XCTAssertEqual(XCTWaiter().wait(for: [toggleGone], timeout: 5), .completed,
                           "tapOutside() failed to dismiss the hide-sorted popover")
        }
    }

    /// Waits for `element` to exist; if it doesn't show up within the
    /// initial wait, scrolls the lazy grid to find it — the grid now opens
    /// scrolled to the bottom (most recent month), so the element should
    /// already be on screen, but this keeps the lookup robust against lazy
    /// hydration timing. Tries swiping up first (content is below the fold),
    /// then swiping down (content is above the fold), each bounded to avoid
    /// an infinite loop if the element is genuinely absent.
    private func waitForElementByScrolling(
        _ element: XCUIElement,
        initialTimeout: TimeInterval = 10,
        maxSwipesEachDirection: Int = 6
    ) -> Bool {
        if element.waitForExistence(timeout: initialTimeout) { return true }

        for _ in 0..<maxSwipesEachDirection {
            if element.exists { return true }
            app.swipeUp()
            Thread.sleep(forTimeInterval: 0.5)
        }
        if element.waitForExistence(timeout: 2) { return true }

        for _ in 0..<maxSwipesEachDirection {
            if element.exists { return true }
            app.swipeDown()
            Thread.sleep(forTimeInterval: 0.5)
        }
        return element.waitForExistence(timeout: 2)
    }

    // MARK: - Shared navigation helpers

    /// My Life grid, settled and scrolled to the seeded month. Optionally
    /// captures 00-launch (right after the header appears) and 01-mylife
    /// (right after the seeded month search settles) — only test01 wants
    /// those two shots, but every other test needs this same navigation to
    /// reach its own screen from a fresh launch.
    @discardableResult
    private func openMyLifeGrid(capture00: Bool = false, capture01: Bool = false) -> XCUIElement {
        let myLifeTitle = app.staticTexts["My life"]
        XCTAssertTrue(myLifeTitle.waitForExistence(timeout: 15), "My life header should appear on launch")
        if capture00 { capture("00-launch") }

        // Query any element type: SwiftUI may expose the card as a button,
        // image, or plain view depending on the tap-gesture plumbing.
        let seededMonth = app.descendants(matching: .any)["monthCard.2025-05"].firstMatch
        let monthAppeared = waitForElementByScrolling(seededMonth, initialTimeout: 90)
        if capture01 { capture("01-mylife") }

        // An empty grid means the seed never became readable — almost always
        // a photo-permission scope problem, which the app now names on screen.
        let emptyReason = app.staticTexts["myLife.emptyReason"]
        XCTAssertFalse(emptyReason.exists,
                       "Library came up empty — app reports: \(emptyReason.exists ? emptyReason.label : "n/a")")
        XCTAssertTrue(monthAppeared, "Seeded month 2025-05 (burst cluster A) should appear in the grid, even after scrolling up to 6 screens in each direction")
        return seededMonth
    }

    /// From the My Life grid, taps the seeded month to enter Deck view on
    /// its first card (burst cluster A member 1 -> Compare pill visible).
    @discardableResult
    private func openMayDeck() -> XCUIElement {
        let seededMonth = openMyLifeGrid()

        // Ground-truth AX frames immediately before the tap that has
        // historically resolved one column to the right (July instead of
        // May) — captures the exact geometry XCUITest is about to hit-test
        // against, on a settled, animation-free grid.
        let axDumpPreTap = XCTAttachment(string: app.debugDescription)
        axDumpPreTap.name = "ax-dump-pre-tap"
        axDumpPreTap.lifetime = .keepAlways
        add(axDumpPreTap)

        seededMonth.tap()
        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        // A single retry, not a loop: this exact tap has a documented history
        // of occasionally not registering at all (see the ax-dump above,
        // captured specifically because this tap has "historically resolved
        // one column to the right"). Waiting the full 20s once, then tapping
        // again if nothing happened, tells a genuinely dropped event apart
        // from a real regression without masking one behind blind retries.
        if !deckCard.waitForExistence(timeout: 20) {
            seededMonth.tap()
        }
        XCTAssertTrue(deckCard.waitForExistence(timeout: 10), "Deck first card should appear")
        // Guard against the tap landing on a neighboring card: the header
        // must show the month we asked for.
        XCTAssertTrue(app.staticTexts["May 2025"].waitForExistence(timeout: 5),
                      "Deck header should show May 2025 — a different month means the grid tap resolved to the wrong card")
        return deckCard
    }

    /// From the My Life grid, taps the 2025-07 month to enter Deck view.
    /// Unlike May (burst cluster A, all portrait), July's seed mixes an
    /// extreme-landscape photo (900x500) in with a square and a portrait —
    /// exactly the aspect-ratio mix the filmstrip-overlap bug needs to
    /// reproduce, so this is the navigation path for that regression test
    /// rather than reusing openMayDeck.
    @discardableResult
    private func openJulyDeck() -> XCUIElement {
        openMyLifeGrid()
        let julyMonth = app.descendants(matching: .any)["monthCard.2025-07"].firstMatch
        XCTAssertTrue(waitForElementByScrolling(julyMonth, initialTimeout: 30),
                      "Seeded month 2025-07 (mixed aspect ratios) should appear in the grid")
        julyMonth.tap()
        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 20), "Deck first card should appear")
        XCTAssertTrue(app.staticTexts["July 2025"].waitForExistence(timeout: 5),
                      "Deck header should show July 2025 — a different month means the grid tap resolved to the wrong card")
        return deckCard
    }

    /// From the My Life grid, taps the 2025-09 month to enter Deck view on
    /// its first card (burst cluster B -> Compare pill visible). A separate
    /// cluster from May's (cluster A): test06 now genuinely resolves cluster
    /// A's Compare group (sortStore persists across relaunches within one
    /// job — see confirmResolution()'s markGroupResolved), so any later test
    /// that also needs an un-resolved Compare pill has to reach for a
    /// cluster test06 never touched.
    @discardableResult
    private func openSeptemberDeck() -> XCUIElement {
        openMyLifeGrid()
        let septemberMonth = app.descendants(matching: .any)["monthCard.2025-09"].firstMatch
        XCTAssertTrue(waitForElementByScrolling(septemberMonth, initialTimeout: 30),
                      "Seeded month 2025-09 (burst cluster B) should appear in the grid")
        septemberMonth.tap()
        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 20), "Deck first card should appear")
        XCTAssertTrue(app.staticTexts["September 2025"].waitForExistence(timeout: 5),
                      "Deck header should show September 2025 — a different month means the grid tap resolved to the wrong card")
        return deckCard
    }

    /// From the My Life grid, taps the 2025-11 month to enter Deck view on
    /// its first card (burst cluster C -> Compare pill visible). Neither
    /// cluster A (May) nor cluster B (September) is safe to reuse for a new
    /// Compare-reaching test added after test33: test32 (May) and test33
    /// (September) both TAP CONFIRM on their group, which permanently
    /// resolves it (sortStore persists across relaunches within a job — see
    /// confirmResolution's markGroupResolved), and both sort alphabetically
    /// before any test3-8-and-up method — so by the time a later test in a
    /// full-suite run reaches either month, its Compare pill is gone.
    /// November's cluster C is landscape (800x600, like cluster B) but no
    /// test ever confirms it, so its pill survives regardless of run order.
    @discardableResult
    private func openNovemberDeck() -> XCUIElement {
        openMyLifeGrid()
        let novemberMonth = app.descendants(matching: .any)["monthCard.2025-11"].firstMatch
        XCTAssertTrue(waitForElementByScrolling(novemberMonth, initialTimeout: 30),
                      "Seeded month 2025-11 (burst cluster C) should appear in the grid")
        novemberMonth.tap()
        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 20), "Deck first card should appear")
        XCTAssertTrue(app.staticTexts["November 2025"].waitForExistence(timeout: 5),
                      "Deck header should show November 2025 — a different month means the grid tap resolved to the wrong card")
        return deckCard
    }

    /// From Deck view on the burst-cluster card, taps the Compare pill and
    /// waits for the Compare view to appear.
    private func openCompare() {
        let comparePill = app.buttons["deck.comparePill"]
        XCTAssertTrue(comparePill.waitForExistence(timeout: 10), "Compare pill should appear on the burst-cluster card")
        // Ground-truth AX frames immediately before the pill tap, mirroring
        // ax-dump-pre-tap above — if the pill's reported AX frame ever
        // diverges from where it's actually rendered again, this is what
        // will prove it.
        let axDumpPrePill = XCTAttachment(string: app.debugDescription)
        axDumpPrePill.name = "ax-dump-pre-pill"
        axDumpPrePill.lifetime = .keepAlways
        add(axDumpPrePill)
        comparePill.tap()
        XCTAssertTrue(app.staticTexts["Compare"].waitForExistence(timeout: 10), "Compare header should appear")
    }

    /// Thumbs-up the first photo in the Compare group and return the
    /// (now-enabled) confirm button.
    @discardableResult
    private func acceptFirstComparePhoto() -> XCUIElement {
        let acceptButton = app.buttons["compare.accept"].firstMatch
        XCTAssertTrue(acceptButton.waitForExistence(timeout: 5))
        acceptButton.tap()
        Thread.sleep(forTimeInterval: 1.0)
        let confirmButton = app.buttons["compare.confirm"]
        XCTAssertTrue(confirmButton.isEnabled, "Confirm should be enabled once at least one photo is sorted")
        return confirmButton
    }

    /// PhotoKit's system delete-confirmation dialog (like the photo-access
    /// request sheet handled in dismissPhotoPermissionSheetIfPresent above)
    /// can be hosted by springboard rather than the app process, depending
    /// on the simulator/OS build. Poll both containers instead of assuming
    /// `app.alerts` is where it lands.
    private func firstSystemAlert(timeout: TimeInterval) -> XCUIElement? {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if app.alerts.firstMatch.exists { return app.alerts.firstMatch }
            if springboard.alerts.firstMatch.exists { return springboard.alerts.firstMatch }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return nil
    }

    private func goToUtilities() {
        app.buttons["tab.utilities"].tap()
        XCTAssertTrue(app.staticTexts["Utilities"].waitForExistence(timeout: 10))
    }

    // MARK: - Tests (alphabetical == numeric order)

    func test01MyLifeGrid() throws {
        openMyLifeGrid(capture00: true, capture01: true)
    }

    func test02DeckFirstCard() throws {
        openMayDeck()
        capture("03-deck-first-card")
    }

    func test03DeckSwipeAndUndo() throws {
        let deckCard = openMayDeck()

        // MARK: Swipe left one card -> X badge = 1
        // A sustained press-and-drag, not swipeLeft()'s quick flick: it
        // reproduces how a person actually drags a card across and gives
        // the gesture recognizer an unambiguous translation.
        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        let pendingBadge = app.staticTexts["deck.pendingCount"]
        XCTAssertTrue(pendingBadge.waitForExistence(timeout: 5), "Pending-delete badge should appear after a swipe-left")
        XCTAssertEqual(pendingBadge.label, "1", "Badge should read 1 after exactly one swipe-left")
        capture("04-deck-swiped-x1")

        // MARK: Undo
        let undoButton = app.buttons["deck.undo"]
        XCTAssertTrue(undoButton.waitForExistence(timeout: 5))
        undoButton.tap()
        Thread.sleep(forTimeInterval: 1.0)
        capture("05-deck-undo")
    }

    func test04DeckFilterPopover() throws {
        openMayDeck()

        app.buttons["deck.filter"].tap()
        XCTAssertTrue(app.staticTexts["Hide:"].waitForExistence(timeout: 5), "Hide-sorted popover should appear")
        capture("06-deck-filter-popover")
        tapOutside()
    }

    func test05CompareInitialAndThumbsUp() throws {
        openMayDeck()
        openCompare()
        capture("07-compare-initial")

        // MARK: Thumbs-up one photo in the group -> controls enabled + green dot
        acceptFirstComparePhoto()
        capture("08-compare-thumbsup")
    }

    func test06CompareConfirmDialog() throws {
        openMayDeck()
        openCompare()
        let confirmButton = acceptFirstComparePhoto()

        // MARK: Also reject the second photo before confirming, so this
        // exercises the mixed-marks path (accept-only confirm is covered by
        // test46). Either way the point is the same — proving Compare
        // defers to the deck's pending-delete cue instead of showing
        // PhotoKit's own dialog. Paging via compare.thumb.1 (not a card swipe) sets
        // pageIndex synchronously, same reasoning as test32/33/42 below.
        let secondThumb = app.descendants(matching: .any)["compare.thumb.1"].firstMatch
        XCTAssertTrue(secondThumb.waitForExistence(timeout: 5), "Second group member's thumbnail should exist in the bottom strip")
        secondThumb.tap()
        Thread.sleep(forTimeInterval: 0.5)
        let reject = app.buttons["compare.reject"].firstMatch
        XCTAssertTrue(reject.waitForExistence(timeout: 5), "Reject button should exist on the second card")
        reject.tap()
        Thread.sleep(forTimeInterval: 0.5)

        // MARK: Confirm resolution -> Compare defers to the deck's
        // pending-delete cue instead of deleting immediately, so no PhotoKit
        // system dialog appears here anymore (that only fires later, from
        // the deck's own X commit). Confirming should just resolve/dismiss
        // Compare and grow the deck's pending-delete badge by the ONE
        // rejected member — the accepted first photo is marked kept, not
        // deleted, and is not part of this badge.
        confirmButton.tap()
        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 10), "Confirming in Compare should return to the deck")
        XCTAssertFalse(app.staticTexts["Compare"].exists, "Compare header should be gone after confirming")

        XCTAssertNil(firstSystemAlert(timeout: 3),
                     "PhotoKit's delete dialog should NOT appear from Compare confirm anymore — deletion is deferred to the deck's X button")

        let pendingBadge = app.staticTexts["deck.pendingCount"]
        XCTAssertTrue(pendingBadge.waitForExistence(timeout: 5),
                      "Rejected group members should land in the deck's pending-delete cue after Compare confirm")
        capture("09-compare-confirm-pending")

        // No PhotoKit delete has happened (Compare only queued a cue), so
        // unlike the old version of this test there is nothing to Cancel —
        // the seeded library is untouched on disk. Deliberately NOT tapping
        // deck.commit here: that would actually delete the seeded assets,
        // which the old test's Cancel-the-dialog step was specifically
        // written to avoid.
    }

    func test07Utilities() throws {
        goToUtilities()
        capture("10-utilities")
    }

    /// The streak counter (flame) and gift button were removed from the My life
    /// and Utilities headers. Matches on identifier OR label because SwiftUI
    /// exposes SF Symbols by name in one and a localized description in the
    /// other, and which one varies by iOS version.
    func test54HeadersHaveNoStreakOrGift() throws {
        let banned = NSPredicate(format:
            "identifier IN %@ OR label IN[c] %@",
            ["flame.fill", "gift.fill"], ["flame", "fire", "gift"])
        openMyLifeGrid(capture00: false, capture01: false)
        capture("54-mylife-header")
        XCTAssertEqual(app.images.matching(banned).count, 0, "streak/gift still on My life")
        goToUtilities()
        capture("54-utilities-header")
        XCTAssertEqual(app.images.matching(banned).count, 0, "streak/gift still on Utilities")
    }

    func test08SmartCollections() throws {
        goToUtilities()

        // MARK: Each of the 6 Utilities smart collections
        let smartCollections: [(identifier: String, shot: String)] = [
            ("smartCollection.tile.shuffle", "11-smart-shuffle"),
            ("smartCollection.tile.favorites", "12-smart-favorites"),
            ("smartCollection.tile.screenshots", "13-smart-screenshots"),
            ("smartCollection.tile.videos", "14-smart-videos"),
            ("smartCollection.tile.photos", "15-smart-photos"),
            ("smartCollection.tile.livePhotos", "16-smart-livephotos"),
        ]
        for entry in smartCollections {
            let tile = app.descendants(matching: .any)[entry.identifier].firstMatch
            XCTAssertTrue(tile.waitForExistence(timeout: 10), "\(entry.identifier) tile missing")
            tile.tap()
            Thread.sleep(forTimeInterval: 1.0)
            capture(entry.shot)
            let dismiss = app.buttons["smartCollection.dismiss"]
            XCTAssertTrue(dismiss.waitForExistence(timeout: 5))
            dismiss.tap()
            Thread.sleep(forTimeInterval: 1.0)
        }
    }

    func test10LongPressContextMenu() throws {
        // MARK: Long-press month card -> context menu (its zoom animation
        // transforms the grid's AX geometry, so this must be the only thing
        // this test method does with the grid afterward).
        let seededMonth = openMyLifeGrid()
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertTrue(waitForElementByScrolling(seededMonth, initialTimeout: 10),
                      "Month card should be reachable for the context-menu capture")
        seededMonth.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["month.markSorted"].waitForExistence(timeout: 5), "Long-press context menu should appear")
        capture("02-longpress-context-menu")
    }

    /// A month of SeedLibrary.largeMonthCount assets, big enough that
    /// per-asset work in the deck actually costs something. The default seed's
    /// largest month is 5 cards, where a quadratic filmstrip rebuild is
    /// indistinguishable from a linear one — which is exactly how that bug
    /// reached Oliver's phone.
    /// Mirrors `SeedLibrary.largeMonthCount`. UI tests run out of process and
    /// can't reference the app target's types, so this has to be kept in sync
    /// by hand — the position-label assertion below fails loudly if it drifts.
    private static let largeMonthCount = 300

    func test11DeckLargeMonthStaysResponsive() throws {
        relaunch(withExtraArguments: ["--seed-large-month"])

        XCTAssertTrue(app.staticTexts["My life"].waitForExistence(timeout: 30), "My life header should appear")
        let largeMonth = app.descendants(matching: .any)["monthCard.2026-06"].firstMatch
        XCTAssertTrue(waitForElementByScrolling(largeMonth, initialTimeout: 120),
                      "The large seeded month (2026-06) should appear in the grid")

        // Budgets are wall-clock on a shared GitHub macOS runner, which is
        // slower and noisier than a phone, so they are deliberately loose:
        // they exist to catch work that scales with asset count, not to police
        // milliseconds. The pre-fix filmstrip built and re-rendered every one
        // of these assets repeatedly and blew far past both.
        let openStart = Date()
        largeMonth.tap()
        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 60), "Deck should open on the large month")
        let openSeconds = Date().timeIntervalSince(openStart)
        capture("18-deck-large-month")

        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Position label should appear")
        // Proves the test really opened the big deck rather than a small one.
        XCTAssertEqual(totalCount(fromPosition: position.label), Self.largeMonthCount,
                       "Large month's deck should hold every seeded asset — got '\(position.label)'")

        let swipeStart = Date()
        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        XCTAssertTrue(app.staticTexts["deck.pendingCount"].waitForExistence(timeout: 30),
                      "Swipe should register on the large month")
        let swipeSeconds = Date().timeIntervalSince(swipeStart)

        print("PERF: large-month deck open \(String(format: "%.2f", openSeconds))s, swipe \(String(format: "%.2f", swipeSeconds))s")
        XCTAssertLessThan(openSeconds, 25, "Opening a \(Self.largeMonthCount)-asset deck took \(openSeconds)s — work is scaling with asset count")
        XCTAssertLessThan(swipeSeconds, 15, "One swipe on a \(Self.largeMonthCount)-asset deck took \(swipeSeconds)s — work is scaling with asset count")
    }

    /// The X commits pending deletions, but with nothing swiped it should just
    /// leave — no system delete dialog, no confirmation step.
    func test12DeckExitWithNothingPending() throws {
        openMayDeck()
        XCTAssertFalse(app.staticTexts["deck.pendingCount"].exists, "Nothing should be pending before any swipe")

        app.buttons["deck.commit"].tap()
        XCTAssertTrue(app.staticTexts["My life"].waitForExistence(timeout: 10),
                      "X with nothing pending should return to the grid immediately")
        XCTAssertNil(firstSystemAlert(timeout: 3),
                     "No delete confirmation should appear when nothing was swiped")
        capture("19-deck-exit-nothing-pending")
    }

    /// With a photo pending, the X shows a spinner while the commit gathers
    /// and iOS's delete prompt is up, so a tap always changes the screen.
    /// Declines the prompt: the photo stays pending and the deck closes.
    func test12bDeckExitWithPendingShowsSpinner() throws {
        let deckCard = openMayDeck()
        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        XCTAssertTrue(app.staticTexts["deck.pendingCount"].waitForExistence(timeout: 5))

        app.buttons["deck.commit"].tap()
        // The spinner sits under iOS's delete prompt, where XCUITest cannot
        // query app elements; the 19b capture shows it.
        let alert = firstSystemAlert(timeout: 20)
        capture("19b-deck-exit-pending-spinner", delay: 0)
        if let alert {
            let decline = alert.buttons["Don’t Allow"].exists ? alert.buttons["Don’t Allow"] : alert.buttons.element(boundBy: 0)
            decline.tap()
        }
        XCTAssertTrue(app.staticTexts["My life"].waitForExistence(timeout: 10),
                      "Declining the delete prompt should still leave the deck")
    }

    /// Compare's swipe-down exit is scoped to its header, so the drag has to
    /// start there — a drag on the card is the photo carousel's own gesture.
    func test13CompareSwipeDownToExit() throws {
        // Cluster B (September), not May: test06 has already permanently
        // resolved May's Compare group by this point in the run (real
        // product behavior — see openSeptemberDeck()'s doc comment), so
        // reusing May here would find no Compare pill at all.
        openSeptemberDeck()
        openCompare()

        let header = app.staticTexts["Compare"]
        header.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)

        XCTAssertTrue(app.descendants(matching: .any)["deck.card"].firstMatch.waitForExistence(timeout: 10),
                      "Swiping down from the Compare header should return to the deck")
        XCTAssertFalse(header.exists, "Compare header should be gone after the swipe-down")
        capture("20-compare-swipe-down-exit")
    }

    /// The popover toggle is only meaningful if it removes a sorted photo from
    /// the deck. test04 opens the popover but never toggles it, which is how a
    /// non-working toggle shipped.
    func test14HideSortedActuallyFilters() throws {
        let deckCard = openMayDeck()

        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Position label should appear")
        let before = totalCount(fromPosition: position.label)
        XCTAssertGreaterThan(before, 2, "Need at least 3 photos: one to keep, one to land on, one to prove wasn't skipped")

        // Swipe right = keep = sorted. This also auto-advances to card 2
        // (hideSorted is still off here, so the kept card stays in the list
        // and markKept()'s own advance() moves us past it) — landing us on
        // an UNSORTED card that has a kept one sitting before it, which is
        // exactly the arrangement that reproduces the bug below.
        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertEqual(numerator(fromPosition: position.label), 2, "Swiping right once should land on card 2")

        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should offer the 'Sorted pics' toggle")
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        tapOutside()
        capture("21-hide-sorted-on")

        let after = totalCount(fromPosition: position.label)
        XCTAssertLessThan(after, before,
                          "Hiding sorted pics should drop the deck's total (was \(before), now \(after)) — the kept photo is still listed")

        // Regression: a raw numeric currentIndex re-read into the now
        // shorter (kept photo removed) array landed on numerator 2 — the
        // NEXT card past the one actually on screen, silently skipping an
        // unsorted photo. The fix re-anchors on the photo's identity, so
        // this must read 1: still the same photo we were already looking
        // at, just renumbered now that the kept one ahead of it is gone.
        XCTAssertEqual(numerator(fromPosition: position.label), 1,
                       "Toggling hideSorted should stay on the same (unsorted) photo, not skip past it to the next one")
    }

    /// "Mark sorted till here" keeps every unsorted photo before the current
    /// one, so after jumping to card 3 via the filmstrip and hiding sorted
    /// pics, the total drops by 2 and the deck stays on the same photo.
    func test14bMarkSortedTillHere() throws {
        _ = openMayDeck()

        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Position label should appear")
        let before = totalCount(fromPosition: position.label)
        XCTAssertGreaterThan(before, 3, "Need at least 4 photos")

        let thumb = app.descendants(matching: .any)["filmstrip.thumb.2"].firstMatch
        XCTAssertTrue(thumb.waitForExistence(timeout: 10), "Filmstrip should show a third thumbnail")
        thumb.tap()
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertEqual(numerator(fromPosition: position.label), 3)

        app.buttons["deck.filter"].tap()
        let markButton = app.descendants(matching: .any)["deck.markSortedToHere"].firstMatch
        XCTAssertTrue(markButton.waitForExistence(timeout: 5), "Popover should offer 'Mark sorted till here'")
        markButton.tap()
        Thread.sleep(forTimeInterval: 0.5)

        app.buttons["deck.filter"].tap()
        let toggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.tap()
        tapOutside()

        XCTAssertEqual(totalCount(fromPosition: position.label), before - 2)
        XCTAssertEqual(numerator(fromPosition: position.label), 1)
    }

    /// "3 OF 42" -> 42. Returns -1 when the label doesn't parse, so a failed
    /// assertion reports the raw label rather than silently comparing zeros.
    private func totalCount(fromPosition label: String) -> Int {
        guard let tail = label.components(separatedBy: " OF ").last,
              let value = Int(tail.trimmingCharacters(in: .whitespaces)) else { return -1 }
        return value
    }

    /// "3 OF 42" -> 3.
    private func numerator(fromPosition label: String) -> Int {
        guard let head = label.components(separatedBy: " OF ").first,
              let value = Int(head.trimmingCharacters(in: .whitespaces)) else { return -1 }
        return value
    }

    /// Measures the thing the user actually feels: frames dropped while
    /// dragging. test11's wall-clock timings passed comfortably while the app
    /// still stuttered on a real phone, because total latency and smoothness
    /// are different measurements — a drag can finish in 3 seconds and judder
    /// the entire way.
    ///
    /// This does NOT assert a threshold. Its job right now is to report real
    /// numbers so the stutter can be reproduced and attributed before anything
    /// else is changed.
    func test15DeckDragFrameRate() throws {
        // Disabled by the Shuffle migration: the drag/offset/rotation this
        // test measures is now owned entirely by Shuffle's UIKit pan
        // gesture recognizer + CardAnimator (see PicnicSwipeCard), not the
        // hand-rolled DragGesture/withAnimation(.spring) this test was
        // written against. The synthetic-touch mechanics may well still
        // work against the new recognizer, but that's unverified — skip
        // rather than leave a stale-mechanism assertion silently green or
        // silently red. Re-enable once someone can confirm on-device that
        // deckCard.frame still displaces the way this test expects.
        throw XCTSkip("Drag mechanism migrated to Shuffle — see PicnicSwipeCard; re-verify on-device before re-enabling.")

        // SMALL-MONTH ONLY. Deliberately does not pass --seed-large-month:
        // that seed took long enough (300 camera-sized photos, chunked and
        // detached) that bootstrap's sequencing bug (see AppState.bootstrap)
        // could starve this control month of ever appearing. This test's
        // whole point is to be the fast, trustworthy proof that a drag lands
        // and displaces the card — it shouldn't depend on the large seed at
        // all. See test16DeckDragFrameRateAtScale for the at-scale version.
        relaunch(withExtraArguments: [])
        XCTAssertTrue(app.staticTexts["My life"].waitForExistence(timeout: 30))

        let small = measureDrags(onMonth: "monthCard.2025-05", label: "SMALL-5-photos", expectedCount: 5)
        capture("22-deck-drag-framerate")

        print("PERFHUD SMALL idle: \(small.idle)")
        print("PERFHUD SMALL drag: \(small.drag)")
        let comparison = """
        SMALL (5 photos)      idle: \(small.idle)
        SMALL (5 photos)      drag: \(small.drag)
        """
        let dump = XCTAttachment(string: comparison)
        dump.name = "perf-stats"
        dump.lifetime = .keepAlways
        add(dump)
    }

    /// At-scale companion to test15: same drag-proving assertions, against
    /// the synthetic 300-photo month. Allowed to stay red for now — kept
    /// separate so a slow/flaky large-month seed can never take test15's
    /// trustworthy small-month evidence down with it.
    func test16DeckDragFrameRateAtScale() throws {
        // See test15DeckDragFrameRate — same Shuffle-migration skip.
        throw XCTSkip("Drag mechanism migrated to Shuffle — see PicnicSwipeCard; re-verify on-device before re-enabling.")

        relaunch(withExtraArguments: ["--seed-large-month"])
        XCTAssertTrue(app.staticTexts["My life"].waitForExistence(timeout: 30))

        let large = measureDrags(onMonth: "monthCard.2026-06", label: "LARGE-300-realistic", expectedCount: Self.largeMonthCount)
        capture("23-deck-drag-framerate-large")

        print("PERFHUD LARGE idle: \(large.idle)")
        print("PERFHUD LARGE drag: \(large.drag)")
        let comparison = """
        LARGE (300 realistic) idle: \(large.idle)
        LARGE (300 realistic) drag: \(large.drag)
        """
        let dump = XCTAttachment(string: comparison)
        dump.name = "perf-stats"
        dump.lifetime = .keepAlways
        add(dump)
    }

    /// Regression test for the filmstrip-overlap bug: FilmstripThumbnail
    /// used to clip the Image while it was still unconstrained by the
    /// 24x36 frame, so an aspect-fill landscape source rendered wider than
    /// its cell and bled into its neighbours. July's seed mixes a
    /// 900x500 landscape photo in with a square and a portrait, so its
    /// filmstrip actually exercises that path (May, used by most other
    /// tests, is all-portrait and never would have caught this).
    ///
    /// Every filmstrip cell carries "filmstrip.thumb.<index>" and this test
    /// waits for all three to exist, then captures the real on-screen state
    /// as "24-deck-filmstrip-mixed-aspect".
    ///
    /// There used to be an XCTAssertEqual loop here comparing each thumb's
    /// XCUITest accessibility-tree `frame.width` against thumb 0's, on the
    /// theory that a pre-fix overflowing cell would report a wider frame.
    /// That assertion is gone: it failed with byte-identical widths
    /// (65.33333587646484 / 36.0 / 27.000000000000014) across three
    /// different commits that each changed the filmstrip's rendering
    /// (0510460, 9588375, f2bceaa) — proof the accessibility-tree frame
    /// this test read was never tracking real rendered geometry for this
    /// view, so the assertion was dead weight regardless of what the code
    /// actually did.
    ///
    /// The real assertion now lives in CI, not here: `visual-walk.yml` runs
    /// `.github/scripts/check_filmstrip_overlap.py` against the
    /// "24-deck-filmstrip-mixed-aspect" screenshot this test captures. That
    /// script measures actual rendered pixels — finds the filmstrip row,
    /// segments it into thumbnails by contrast, and asserts uniform width
    /// plus visible non-overlapping gaps — which is the ground truth this
    /// in-process XCUITest assertion could never reach.
    func test17DeckFilmstripMixedAspectRatios() throws {
        openJulyDeck()

        let thumb0 = app.descendants(matching: .any)["filmstrip.thumb.0"].firstMatch
        let thumb1 = app.descendants(matching: .any)["filmstrip.thumb.1"].firstMatch
        let thumb2 = app.descendants(matching: .any)["filmstrip.thumb.2"].firstMatch
        XCTAssertTrue(thumb0.waitForExistence(timeout: 10), "First filmstrip thumbnail (landscape source) should appear")
        XCTAssertTrue(thumb1.waitForExistence(timeout: 5), "Second filmstrip thumbnail (square source) should appear")
        XCTAssertTrue(thumb2.waitForExistence(timeout: 5), "Third filmstrip thumbnail (portrait source) should appear")
        capture("24-deck-filmstrip-mixed-aspect")
    }

    /// Cold-open regression: the filmstrip's `ThumbnailLoader.thumbnail` waits
    /// behind iCloud downloads, so every cell stayed flat gray. With
    /// --simulate-undownloaded-images that call returns nil (but
    /// `localThumbnail` does not), so the cells must still show the seeded
    /// photos from the local-only request. Asserted on pixels in CI by
    /// check_filmstrip_cells_not_flat.py against "62-filmstrip-undownloaded-cold".
    func testFilmstripShowsLocalThumbnailsWhenNetworkLoadsNeverReturn() throws {
        relaunch(withExtraArguments: ["--simulate-undownloaded-images"])
        openMayDeck()
        let thumb1 = app.descendants(matching: .any)["filmstrip.thumb.1"].firstMatch
        XCTAssertTrue(thumb1.waitForExistence(timeout: 10), "Filmstrip cells should exist")
        capture("62-filmstrip-undownloaded-cold", delay: 4.0)
    }

    /// Regression for a real bug: pendingDeleteIDs (the deck's in-memory
    /// swipe-left cue) was never reseeded from the persisted
    /// .markedForDelete SortStore state on relaunch, so a swipe-left
    /// survived the underlying database but silently vanished from the X
    /// badge, the filmstrip indicator, and the actual X-commit flow the
    /// moment the app was closed and reopened — while a swipe-right (kept)
    /// correctly did survive, since sortStore.state(for:) is read live.
    func test18DeckPendingDeletePersistsAcrossRelaunch() throws {
        let deckCard = openMayDeck()

        // Baseline, not an assumed 0: other tests earlier in this same run
        // (test06's Compare confirm, for one) legitimately leave some of
        // May's assets .markedForDelete via the deferred-delete cue, and
        // that state is real, persisted, and correctly shared across test
        // methods within one app launch — same class of cross-test state
        // as fixed in 916c327. Asserting a relative +1 isolates this test's
        // own swipe from whatever the suite already accumulated.
        let pendingBadge = app.staticTexts["deck.pendingCount"]
        let baseline = pendingBadge.exists ? (Int(pendingBadge.label) ?? 0) : 0

        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        XCTAssertTrue(pendingBadge.waitForExistence(timeout: 5), "Pending-delete badge should appear after a swipe-left")
        XCTAssertEqual(pendingBadge.label, "\(baseline + 1)", "Badge should read baseline+1 after exactly one more swipe-left")
        capture("25-deck-pending-before-relaunch")

        relaunch(withExtraArguments: [])
        openMayDeck()

        let badgeAfterRelaunch = app.staticTexts["deck.pendingCount"]
        XCTAssertTrue(badgeAfterRelaunch.waitForExistence(timeout: 5),
                      "Pending-delete badge should still exist after relaunch — the swipe-left cue must survive, same as a swipe-right does")
        XCTAssertEqual(badgeAfterRelaunch.label, "\(baseline + 1)", "Pending count should still read baseline+1 after relaunch, not drop back to baseline")
        capture("26-deck-pending-after-relaunch")
    }

    /// Swiping down from the deck's own top bar (title/buttons row, above
    /// the card) should exit back to the My Life grid, same recipe as
    /// Compare's header drag-to-exit (test13). Previously there was no
    /// gesture on this region at all — only a downward drag ON THE CARD
    /// itself dismissed, which is a different part of the screen than what
    /// "swipe down from the top" describes.
    func test19DeckSwipeDownFromTopExits() throws {
        openMayDeck()

        let title = app.descendants(matching: .any)["deck.title"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10), "Deck title should appear in the top bar")
        title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)

        // Not app.staticTexts["My life"].waitForExistence: fullScreenCover
        // keeps the presenting view mounted underneath, so that text can
        // already exist in the tree before (and during) the dismiss — it
        // isn't proof the deck actually closed. Waiting for deck.card to
        // disappear is the real signal.
        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        let cardGone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: deckCard)
        XCTAssertEqual(XCTWaiter().wait(for: [cardGone], timeout: 10), .completed,
                       "Deck card should be gone after swiping down from the top bar")
        XCTAssertTrue(app.staticTexts["My life"].waitForExistence(timeout: 10),
                      "Should be back at the My Life grid after the swipe-down")
        capture("27-deck-swipe-down-from-top-exit")
    }

    /// Regression for a real bug: ComparePhotoCardView's photo box had no
    /// .frame at all around its .aspectRatio(.fill) image, so a source
    /// whose aspect ratio didn't match the box let the image report its own
    /// oversized ideal layout size — pushing the caption row, the
    /// reject/accept/favorite row, and the whole bottomBar (X, confirm) off
    /// the bottom of the screen. September's cluster B is landscape
    /// (800x600) specifically to reproduce the mismatch; May's cluster A
    /// (600x800, close to the card's own natural portrait shape) never
    /// triggered it, which is why this shipped unnoticed.
    func test20CompareButtonsReachableWithMismatchedAspect() throws {
        openSeptemberDeck()
        openCompare()

        let reject = app.buttons["compare.reject"].firstMatch
        let accept = app.buttons["compare.accept"].firstMatch
        let favorite = app.buttons["compare.favorite"].firstMatch
        let dismiss = app.buttons["compare.dismiss"].firstMatch
        XCTAssertTrue(reject.waitForExistence(timeout: 10), "Reject button should exist")
        capture("28-compare-mismatched-aspect")

        // isHittable, not just exists: an element pushed off-screen by an
        // inflated ideal layout size can still report exists == true (it's
        // in the tree) while being untappable — exists alone would have let
        // this bug pass silently, same as it did before this test existed.
        XCTAssertTrue(reject.isHittable, "Reject button exists but isn't reachable — likely pushed off-screen")
        XCTAssertTrue(accept.isHittable, "Accept button exists but isn't reachable — likely pushed off-screen")
        XCTAssertTrue(favorite.isHittable, "Favorite button exists but isn't reachable — likely pushed off-screen")
        XCTAssertTrue(dismiss.exists, "Dismiss (X) button in the bottom bar should exist")
        XCTAssertTrue(dismiss.isHittable, "Dismiss button exists but isn't reachable — likely pushed off-screen")
    }

    /// Regression for bug report #2: a swipe LEFT (X-cue, pendingDeleteIDs)
    /// used to be force-shown by recomputeVisibleAssets() regardless of
    /// hideSorted, so an X'd photo never left the filmstrip/deck the way a
    /// swiped-right (kept) one did. Mirrors test14's swipe-right structure
    /// but swipes left, which is the direction Oliver actually reported.
    func test21DeckLiveLeftSwipeHiddenUnderHideSorted() throws {
        // hideSorted's UserDefaults-backed state survives both relaunches and
        // every earlier test method in this run (see the didSet comment on
        // DeckViewModel.hideSorted), so without this reset a bare toggle tap
        // here could just as easily turn hideSorted OFF as ON depending on
        // what test14/18 left it as.
        relaunch(withExtraArguments: ["--reset-hide-sorted"])
        let deckCard = openMayDeck()

        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Position label should appear")
        let before = totalCount(fromPosition: position.label)
        XCTAssertGreaterThan(before, 1, "Need at least 2 photos: one to X, one to land on")

        // Swipe left = X-cue = pending-delete. hideSorted is still off here,
        // so this should behave exactly like it always has: mark, advance.
        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        XCTAssertTrue(app.staticTexts["deck.pendingCount"].waitForExistence(timeout: 5),
                      "Pending-delete badge should appear after the swipe-left")

        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should offer the 'Sorted pics' toggle")
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        tapOutside()

        let after = totalCount(fromPosition: position.label)
        XCTAssertLessThan(after, before,
                          "Hiding sorted pics should drop the deck's total (was \(before), now \(after)) — the X'd photo is still listed")
    }

    /// Regression for bug report #1: a photo swiped left (X'd) in a PRIOR
    /// session, never committed via the X button, was force-shown by
    /// recomputeVisibleAssets() on every later launch no matter what
    /// hideSorted was set to. This test uses the same real-disk persistence
    /// test18 relies on (SortStore is a non-in-memory SwiftData store, and
    /// hideSorted's UserDefaults key persists too) — mark a photo pending
    /// -delete and turn hideSorted on, relaunch (simulating "a prior
    /// session"), and confirm the photo is still hidden rather than
    /// reappearing now that init() has reseeded pendingDeleteIDs from disk.
    func test22DeckPriorSessionMarkedForDeleteStaysHiddenAcrossRelaunch() throws {
        // See test21's comment: force a known hideSorted starting state
        // before this test's own toggle tap, rather than assuming one.
        relaunch(withExtraArguments: ["--reset-hide-sorted"])
        let deckCard = openMayDeck()

        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Position label should appear")

        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        XCTAssertTrue(app.staticTexts["deck.pendingCount"].waitForExistence(timeout: 5),
                      "Pending-delete badge should appear after the swipe-left")

        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should offer the 'Sorted pics' toggle")
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        tapOutside()

        let beforeRelaunch = totalCount(fromPosition: position.label)

        // "Relaunch" here stands in for closing and reopening the app in a
        // later session: SortStore's .markedForDelete row and the
        // deck.hideSorted UserDefaults key both survive it on real disk.
        relaunch(withExtraArguments: [])
        openMayDeck()

        let afterRelaunchPosition = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(afterRelaunchPosition.waitForExistence(timeout: 10), "Position label should reappear after relaunch")
        let afterRelaunch = totalCount(fromPosition: afterRelaunchPosition.label)
        XCTAssertEqual(afterRelaunch, beforeRelaunch,
                       "The prior-session X'd photo reappeared after relaunch (was \(beforeRelaunch), now \(afterRelaunch)) even though hideSorted is on")
    }

    /// Regression for the same index-shift bug markKept() already had to
    /// guard against (see reanchorCurrentIndex's doc comment and
    /// test14HideSortedActuallyFilters), now on the undo path: undoing a
    /// mark that hideSorted had hidden grows visibleAssets back by one, so a
    /// blind `currentIndex - 1` can land on an arbitrary neighboring photo
    /// instead of the one that was just restored. Asserts the deck returns
    /// to the same total count AND the same on-screen position, not just one
    /// or the other.
    func test23DeckUndoAfterHideSortedRestoresPhotoInPlace() throws {
        // See test21's comment: force a known hideSorted starting state
        // before this test's own toggle tap, rather than assuming one.
        relaunch(withExtraArguments: ["--reset-hide-sorted"])
        let deckCard = openMayDeck()

        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Position label should appear")

        // Turn hideSorted on before marking anything, so the mark below is
        // filtered out the instant it happens rather than only after a
        // separate toggle step.
        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should offer the 'Sorted pics' toggle")
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        tapOutside()

        let baseline = totalCount(fromPosition: position.label)
        let baselineNumerator = numerator(fromPosition: position.label)

        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        Thread.sleep(forTimeInterval: 0.5)

        let afterSwipe = totalCount(fromPosition: position.label)
        XCTAssertEqual(afterSwipe, baseline - 1,
                       "Swiping left with hideSorted on should immediately drop the photo out of the deck")

        app.buttons["deck.undo"].tap()
        Thread.sleep(forTimeInterval: 0.5)

        let afterUndo = totalCount(fromPosition: position.label)
        let afterUndoNumerator = numerator(fromPosition: position.label)
        XCTAssertEqual(afterUndo, baseline, "Undo should bring the total back to \(baseline), got \(afterUndo)")
        XCTAssertEqual(afterUndoNumerator, baselineNumerator,
                       "Undo should land back on the same on-screen position (\(baselineNumerator)), not an arbitrary neighbor — got \(afterUndoNumerator)")
    }

    /// Extends test14's pattern to cover pending-delete photos, not just kept
    /// ones: toggling hideSorted OFF should restore BOTH a kept photo and an
    /// X'd photo to the filmstrip/deck, returning the total to exactly what
    /// it was before either mark.
    func test24DeckToggleHideSortedOffRestoresPendingDeleteToo() throws {
        // See test21's comment: force a known hideSorted starting state so
        // the two exact-count assertions below (before - 2, then back to
        // before) aren't thrown off by marks or toggle state any earlier
        // test method left behind.
        relaunch(withExtraArguments: ["--reset-hide-sorted"])
        let deckCard = openMayDeck()

        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Position label should appear")
        let before = totalCount(fromPosition: position.label)
        XCTAssertGreaterThan(before, 2, "Need at least 3 photos: one to keep, one to X, one to land on")

        // Swipe right = keep.
        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        Thread.sleep(forTimeInterval: 1.0)

        // Swipe left = X, on the card that's now current.
        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        Thread.sleep(forTimeInterval: 1.0)

        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should offer the 'Sorted pics' toggle")
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        tapOutside()

        let hidden = totalCount(fromPosition: position.label)
        XCTAssertEqual(hidden, before - 2,
                       "hideSorted on should hide both the kept and the X'd photo (was \(before), now \(hidden))")

        // Toggle back off: both marked photos should reappear. An extra
        // settle beat plus a single retry (same precedent as
        // openMayDeck's seededMonth.tap() retry): re-tapping deck.filter
        // in the same instant tapOutside's dismiss animation is still
        // resolving showHidePopover back to false was seen in CI to
        // occasionally race the popover binding and never reopen it.
        Thread.sleep(forTimeInterval: 0.5)
        app.buttons["deck.filter"].tap()
        if !sortedPicsToggle.waitForExistence(timeout: 3) {
            app.buttons["deck.filter"].tap()
        }
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should reopen with the same toggle")
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        tapOutside()

        let restored = totalCount(fromPosition: position.label)
        XCTAssertEqual(restored, before,
                       "Toggling hideSorted off should restore the full count (expected \(before), got \(restored))")
    }

    /// Coverage gap found in review: test18 proves a swipe-LEFT (X-cue)
    /// survives a relaunch, and its own doc comment asserts — but never
    /// tests — that "a swipe-right (kept) correctly did survive, since
    /// sortStore.state(for:) is read live". This closes that gap directly:
    /// keep a photo, turn hideSorted on (the same technique test14/test22
    /// use to make sort state observable as a count drop), relaunch with NO
    /// reset flag so both the .kept SortStore row AND the hideSorted
    /// UserDefaults value have to survive together, then confirm the count
    /// is still low. Mirrors test22's structure but for the keep path
    /// instead of the pending-delete path.
    func test25DeckSwipeRightKeepPersistsAcrossRelaunch() throws {
        // See test21's comment: force a known hideSorted starting state so
        // the toggle tap below reliably turns it ON rather than flipping
        // whatever an earlier test method left it as.
        relaunch(withExtraArguments: ["--reset-hide-sorted"])
        let deckCard = openMayDeck()

        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Position label should appear")
        let before = totalCount(fromPosition: position.label)
        XCTAssertGreaterThan(before, 1, "Need at least 2 photos: one to keep, one to land on")

        // Swipe right = keep = sorted (same drag pattern as test14).
        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        Thread.sleep(forTimeInterval: 1.0)

        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should offer the 'Sorted pics' toggle")
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        tapOutside()

        let beforeRelaunch = totalCount(fromPosition: position.label)
        XCTAssertLessThan(beforeRelaunch, before,
                          "Hiding sorted pics should drop the deck's total (was \(before), now \(beforeRelaunch)) — the kept photo should be filtered out")

        // Plain relaunch — deliberately no --reset-hide-sorted. That's the
        // actual point of this test: both the .kept sort state AND the
        // hideSorted-on toggle have to survive TOGETHER for the count to
        // still read low after reopening, proving the claim in test18's
        // comment rather than just asserting it in prose.
        relaunch(withExtraArguments: [])
        openMayDeck()

        let afterRelaunchPosition = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(afterRelaunchPosition.waitForExistence(timeout: 10), "Position label should reappear after relaunch")
        let afterRelaunch = totalCount(fromPosition: afterRelaunchPosition.label)
        XCTAssertEqual(afterRelaunch, beforeRelaunch,
                       "The kept photo reappeared after relaunch (was \(beforeRelaunch), now \(afterRelaunch)) — either .kept sort state or the hideSorted toggle failed to survive")
    }

    /// Coverage gap found in review: test22 relaunches with hideSorted
    /// already on and never re-taps it, so a pass there is only indirect
    /// evidence the UserDefaults value survived (the deck could stay
    /// filtered for the wrong reason and this would never notice). This
    /// test reopens the popover itself after a relaunch and reads the
    /// toggle's own accessibilityValue ("on"/"off", added to
    /// HideSortedPopover alongside this test since nothing exposed that
    /// state readably before) — and deliberately performs no swipe/mark at
    /// all, to isolate the toggle's own persistence from any sort-state
    /// persistence (that's test25's and test22's job).
    func test26DeckHideSortedToggleStateSurvivesRelaunch() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted"])
        openMayDeck()

        app.buttons["deck.filter"].tap()
        var sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should offer the 'Sorted pics' toggle")
        XCTAssertEqual(sortedPicsToggle.value as? String, "off", "Toggle should start off after --reset-hide-sorted")
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(sortedPicsToggle.value as? String, "on", "Toggle should read on immediately after tapping it")
        tapOutside()

        // Relaunch stands in for closing and reopening the app in a later
        // session — no reset flag this time, so whatever the toggle reads
        // now comes purely from the UserDefaults key surviving, with no
        // swipe/mark anywhere in this test to confound it.
        relaunch(withExtraArguments: [])
        openMayDeck()

        app.buttons["deck.filter"].tap()
        sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should reopen with the same toggle after relaunch")
        XCTAssertEqual(sortedPicsToggle.value as? String, "on", "Toggle should still read on after relaunch, without any swipe/mark having happened in this test")
    }

    /// Counts the "filmstrip.thumb.N" elements actually present in the tree
    /// (N = 0, 1, 2, ... contiguously from 0), the ground truth for what's
    /// really in the bar — as opposed to trusting deck.position's own count,
    /// which is exactly the thing the redesign's filter logic computes and
    /// therefore can't also be used to verify it.
    private func filmstripThumbCount() -> Int {
        var n = 0
        while app.descendants(matching: .any)["filmstrip.thumb.\(n)"].firstMatch.exists {
            n += 1
        }
        return n
    }

    /// Regression for D1 (the redesign's main symptom): none of the existing
    /// hideSorted tests ever counted the filmstrip's actual contents, only
    /// the "N OF M" label — so a filmstrip that silently diverged from that
    /// label (or went blank) would have shipped unnoticed, which is what
    /// happened. Asserts the two independently, both before and after
    /// toggling hideSorted, so a regression in either one is caught even if
    /// the other still happens to agree.
    func test27FilmstripThumbCountMatchesPositionLabel() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted"])
        openMayDeck()

        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Position label should appear")
        let beforeTotal = totalCount(fromPosition: position.label)
        XCTAssertEqual(filmstripThumbCount(), beforeTotal,
                       "Filmstrip thumb count should match the position label's total before any toggle")

        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5))
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        tapOutside()

        let afterTotal = totalCount(fromPosition: position.label)
        XCTAssertEqual(filmstripThumbCount(), afterTotal,
                       "Filmstrip thumb count should still match the position label's total after toggling hideSorted on")
    }

    /// Regression for the spec's "either direction hides under hideSorted"
    /// rule: swipes both left (X) and right (keep) each drop the thumb
    /// count by exactly one once hideSorted is on.
    func test28SwipeEitherDirectionHidesThumbUnderHideSorted() throws {
        // --reset-sort-state, not just --reset-hide-sorted: this asserts an
        // ABSOLUTE minimum (3+ unsorted photos), and May only has 5, so any
        // earlier test method in the same run that marks May's assets can
        // starve it. test05/test06/test32/42/43/44 all touch May's burst
        // cluster A (marks are per-photo now, so exactly how many of the 5
        // end up marked varies by test) — without this reset, running this
        // method after any of them could leave fewer than 3 unsorted.
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-sort-state"])
        let deckCard = openMayDeck()

        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5))
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        tapOutside()

        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(totalCount(fromPosition: position.label), 2,
                             "Need at least 3 unsorted photos to swipe both directions and still have one left")

        let beforeLeft = filmstripThumbCount()
        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertEqual(filmstripThumbCount(), beforeLeft - 1, "Swiping left under hideSorted should drop the thumb count by exactly one")
        XCTAssertEqual(totalCount(fromPosition: position.label), beforeLeft - 1, "Position label total should agree with the thumb count after the left swipe")

        let beforeRight = filmstripThumbCount()
        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertEqual(filmstripThumbCount(), beforeRight - 1, "Swiping right under hideSorted should drop the thumb count by exactly one")
        XCTAssertEqual(totalCount(fromPosition: position.label), beforeRight - 1, "Position label total should agree with the thumb count after the right swipe")
    }

    /// Regression for D2: swiping the LAST visible photo under hideSorted
    /// used to leave currentIndex one past the end of the (now shorter)
    /// visibleAssets array, so currentAsset went nil and the deck flipped to
    /// its "All sorted" empty state even though unsorted photos remained
    /// (they just weren't at the tail of the array). refresh(follow: nil)'s
    /// clamp in markForDelete()/markKept() is the fix under test here.
    ///
    /// SKIPPED — the setup this needs cannot be driven through XCUITest.
    /// Reaching D2's precondition (currentIndex at the TAIL of visibleAssets
    /// while unsorted photos remain before it) requires jumping the deck
    /// forward without marking anything, and tapping a filmstrip thumbnail
    /// is the only interaction that does that: under hideSorted every swipe
    /// REMOVES the current photo and leaves currentIndex where it is, so
    /// swiping can never walk the index up to the tail, and undo() re-anchors
    /// onto the restored photo rather than moving forward.
    ///
    /// That tap can't be synthesised reliably. XCUITest reports the cells at
    /// y=695 while they render at roughly y=566 (measured off the run
    /// 31719396283 attachments: ax dump frame {{12.0, 695.0}, {24.0, 43.3}}
    /// against a 24x36 cell in the screenshot), so a coordinate tap misses by
    /// ~130pt and `.tap()` reports the element as not hittable. This is the
    /// same defect test17's comment already records — the accessibility-tree
    /// geometry for these cells has never tracked what's actually rendered,
    /// which is why this project's rule is to assert on pixels, never frames.
    ///
    /// The tap works fine for a real user, so D2 IS reachable in the app; it
    /// is only the automation of it that fails. The clamp itself is now
    /// structural rather than a special case — every mutation routes through
    /// `refresh(follow:)`, which always calls `reanchorCurrentIndex` — and
    /// test23 covers re-anchoring on the undo path. Re-enable this if the
    /// filmstrip ever reports honest frames, or if a non-tap route to the
    /// tail appears.
    func test29SwipingLastVisiblePhotoUnderHideSortedDoesNotEmptyDeck() throws {
        throw XCTSkip("Filmstrip thumbnail taps can't be synthesised — XCUITest reports these cells ~130pt away from where they render. See the doc comment above.")

        // --reset-sort-state as well as --reset-hide-sorted: without it,
        // marks left on May by earlier test methods in the same CI run
        // survive (SwiftData persists across relaunch()), and once
        // hideSorted is enabled below they can leave a SINGLE photo visible.
        // Swiping that one photo then empties the deck legitimately, and
        // this test failed asserting against correct behaviour.
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-sort-state"])
        let deckCard = openMayDeck()

        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10))
        let total = totalCount(fromPosition: position.label)
        XCTAssertGreaterThan(total, 1, "Need at least 2 photos: one to leave unsorted, one to navigate to and swipe last")

        // Turn hideSorted on first (no swipes yet), then navigate to the
        // last thumb in the bar and swipe THAT one — the one actually
        // sitting at the tail of visibleAssets, which is what D2 requires.
        //
        // Assert the toggle actually flipped rather than assuming the tap
        // registered. It silently did NOT in run 31719396283: the whole test
        // then ran with hideSorted still OFF, so nothing was ever filtered
        // and every later assertion measured the wrong mode — the final
        // screenshot showed "2 OF 5" with an X'd photo still in the strip,
        // which is correct hideSorted-OFF behaviour, not the D2 bug this
        // test exists to catch. A mis-tap has to fail HERE, loudly, rather
        // than surface as a confusing failure three assertions downstream.
        // Retries once on a missed tap, same as test24's popover handling.
        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5))
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        if sortedPicsToggle.exists, sortedPicsToggle.value as? String != "on" {
            sortedPicsToggle.tap()
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertEqual(sortedPicsToggle.value as? String, "on",
                       "Hide-sorted toggle did not turn on — every assertion below this would measure the wrong mode")
        tapOutside()

        // Guard AFTER the toggle, not before it. The earlier `total > 1`
        // check reads the pre-filter list, which says nothing about how many
        // photos remain once hideSorted drops every marked one — and it's
        // the post-filter count that has to be >= 2 for "swipe the last one
        // and expect a card to remain" to be a meaningful assertion at all.
        let visibleCount = filmstripThumbCount()
        XCTAssertGreaterThanOrEqual(visibleCount, 2,
                                    "Need at least 2 photos still visible under hideSorted, or emptying the deck is correct behaviour rather than the D2 bug")
        let lastIndex = visibleCount - 1
        let lastThumb = app.descendants(matching: .any)["filmstrip.thumb.\(lastIndex)"].firstMatch
        XCTAssertTrue(lastThumb.waitForExistence(timeout: 5))
        // Coordinate tap rather than .tap(): the card can report as not
        // hittable while perfectly visible (a floating overlay overlapping
        // its reported frame is enough) — same issue as elsewhere in this
        // file, and the accessibility-tree frame here (24.0 x 43.3) doesn't
        // even match the thumbnail's real rendered frame (24x36), which is
        // exactly why we never assert on accessibility element frames.
        lastThumb.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(numerator(fromPosition: position.label), lastIndex + 1,
                       "Tapping the last thumb should navigate the deck onto it")

        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        Thread.sleep(forTimeInterval: 1.0)

        let deckCardAfter = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCardAfter.exists, "Deck should still show a card after swiping the last visible photo, not flip to the empty state")
        let numeratorAfter = numerator(fromPosition: position.label)
        let totalAfter = totalCount(fromPosition: position.label)
        XCTAssertGreaterThanOrEqual(numeratorAfter, 1, "Position numerator should be a valid 1-based index, not 0/negative from an out-of-range currentIndex")
        XCTAssertLessThanOrEqual(numeratorAfter, max(totalAfter, 1), "Position numerator should be within range of the remaining total")
    }

    /// Regression for D1's real symptom, which the accessibility-tree-only
    /// assertions in test27/28 can't catch: a blanked thumbnail (its
    /// `@State image` reset to nil by the .id(index) bug) still EXISTS as an
    /// element, it's just rendering an empty gray rect. Per this repo's
    /// convention (see check_filmstrip_overlap.py), that needs a real pixel
    /// check — captures a screenshot right after a swipe under hideSorted
    /// and hands it to a python checker (wired into visual-walk.yml the same
    /// way check_filmstrip_overlap.py is) that measures whether the
    /// filmstrip cells contain actual image content, not flat gray.
    func test30FilmstripThumbnailsRetainImageAfterSwipeUnderHideSorted() throws {
        // Needs a genuinely clean sort state, not just hideSorted reset:
        // this test asserts on the count of unsorted photos, which earlier
        // test methods in the same CI run legitimately change by marking
        // May's assets kept/deleted (SwiftData persists across relaunch()
        // within a run). See the --reset-sort-state comment in AppState.swift.
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-sort-state"])
        let deckCard = openMayDeck()

        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5))
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        tapOutside()

        // A second and third card need to exist so at least one shifts
        // index when the first is removed — that shift is exactly what
        // the .id(index) bug depended on to blank a thumbnail.
        let thumb1 = app.descendants(matching: .any)["filmstrip.thumb.1"].firstMatch
        XCTAssertTrue(thumb1.waitForExistence(timeout: 10), "Need at least 2 unsorted photos for the shift this test exercises")

        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        Thread.sleep(forTimeInterval: 1.0)

        capture("29-filmstrip-thumbs-after-hidesorted-swipe", delay: 0.5)
    }

    /// Reproduces the owner's real-device report on the CURRENT build
    /// (bf81536, confirmed installed via IPA download timestamp): with
    /// "Hide Sorted Pics" ON, swiping a photo does NOT make it disappear
    /// from the bottom filmstrip bar. Every existing hideSorted/filmstrip
    /// test (test27/28/30) runs against the May 2025 seed — only 5 photos,
    /// so every LazyHStack cell is realized and removal-diffing behaves
    /// nothing like it does once most cells are unrealized. This uses
    /// --seed-large-month (300 assets, see SeedLibrary.largeMonthCount) as
    /// the closest available stand-in for his real month, which holds
    /// hundreds.
    ///
    /// filmstripThumbCount() is unusable here — per its own doc comment it
    /// counts "filmstrip.thumb.<index>" elements until one is missing, and
    /// lazy realization at 300 assets caps that well below the true count.
    /// The position label's total, by contrast, comes straight from
    /// `visibleAssets.count` in the view model (DeckViewModel.refresh), not
    /// from anything the filmstrip itself renders, so it stays reliable at
    /// any scale — used below as ground truth for "how many unsorted photos
    /// remain."
    ///
    /// A strict per-swipe assertion (not just one before/after the whole
    /// run) is deliberate: a bug that only appears after the first removal,
    /// or once the LazyHStack's realized window first shifts, would be
    /// invisible to a single aggregate check.
    ///
    /// The position-label total is driven by the view model, not by the
    /// filmstrip's own rendering, so it can stay correct even if the
    /// filmstrip VIEW itself fails to visually update (exactly the bug
    /// being chased here — see D1's precedent in check_filmstrip_content.py,
    /// where an element existed in the accessibility tree yet rendered
    /// nothing). check_filmstrip_visually_updated.py closes that gap in CI
    /// by diffing the actual filmstrip pixels between the
    /// "30-filmstrip-before-scale-swipes" and "31-filmstrip-after-scale-swipes"
    /// screenshots this test captures — proving the strip's rendered content
    /// really changed, not just the count the label reports.
    func test31FilmstripDropsCountUnderHideSortedAtScale() throws {
        relaunch(withExtraArguments: ["--seed-large-month", "--reset-hide-sorted", "--reset-sort-state"])
        XCTAssertTrue(app.staticTexts["My life"].waitForExistence(timeout: 30), "My life header should appear")
        let largeMonth = app.descendants(matching: .any)["monthCard.2026-06"].firstMatch
        XCTAssertTrue(waitForElementByScrolling(largeMonth, initialTimeout: 120),
                      "The large seeded month (2026-06) should appear in the grid")
        largeMonth.tap()
        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 60), "Deck should open on the large month")

        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Position label should appear")
        XCTAssertEqual(totalCount(fromPosition: position.label), Self.largeMonthCount,
                       "Opened deck should hold every seeded asset — got '\(position.label)'")

        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should offer the 'Sorted pics' toggle")
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        // A silently-missed toggle tap already wasted four CI runs earlier
        // this session (see test29's doc comment) — retry once, then assert
        // the toggle really reads "on" before trusting any assertion below,
        // which would otherwise measure the wrong mode without ever failing
        // loudly at the point the mistake actually happened.
        if sortedPicsToggle.exists, sortedPicsToggle.value as? String != "on" {
            sortedPicsToggle.tap()
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertEqual(sortedPicsToggle.value as? String, "on",
                       "Hide-sorted toggle did not turn on — every assertion below would measure the wrong mode")
        tapOutside()
        // check_filmstrip_visually_updated.py diffs this screenshot's
        // filmstrip band against "31-filmstrip-after-scale-swipes" pixel for
        // pixel — a baseline captured while the popover still overlaps the
        // strip would bake the popover's own chrome into the "before" band,
        // which can never match the "after" shot either way and makes the
        // diff meaningless regardless of whether the filmstrip itself is
        // broken. `tapOutside()` above is trusted to have dismissed it, but
        // this is what actually PROVES that before the screenshot most
        // responsible for the whole check gets taken, rather than assuming
        // the dismiss tap landed.
        XCTAssertFalse(sortedPicsToggle.exists,
                       "Hide-sorted popover should be fully dismissed before capturing the pixel-diff baseline")

        var total = totalCount(fromPosition: position.label)
        XCTAssertEqual(total, Self.largeMonthCount,
                       "Nothing has been marked yet, so turning hideSorted on shouldn't have dropped any photos")

        capture("30-filmstrip-before-scale-swipes", delay: 0.5)

        // Alternate directions like test28, but 5 swipes deep instead of 2 —
        // a bug that only appears once the LazyHStack's realized window has
        // shifted more than once would be invisible to a shallower run.
        for i in 0..<5 {
            let goingLeft = i % 2 == 0
            // Explicit CGFloat: a bare `let` bound to a ternary of float
            // literals infers Double, which CGVector's CGFloat parameters
            // don't accept implicitly.
            let fromX: CGFloat = goingLeft ? 0.8 : 0.2
            let toX: CGFloat = goingLeft ? 0.05 : 0.95
            deckCard.coordinate(withNormalizedOffset: CGVector(dx: fromX, dy: 0.5))
                .press(forDuration: 0.1,
                       thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: toX, dy: 0.5)),
                       withVelocity: .default,
                       thenHoldForDuration: 0.1)
            Thread.sleep(forTimeInterval: 1.0)

            let newTotal = totalCount(fromPosition: position.label)
            XCTAssertEqual(newTotal, total - 1,
                           "Swipe #\(i + 1) (\(goingLeft ? "left" : "right")) should drop the visible total by exactly one (was \(total), now '\(position.label)')")
            total = newTotal
        }

        capture("31-filmstrip-after-scale-swipes", delay: 0.5)
    }

    /// Regression test for the owner's real-device report: "when I unhide
    /// sorted pics it currently has the bar at the beginning, but it should
    /// actually keep the bar where it was." Root cause (see FilmstripView's
    /// `scrollAnchor` / `.onChange(of: scrollAnchor)` doc comments): toggling
    /// hideSorted OFF deliberately keeps the deck on the SAME photo
    /// (DeckViewModel.reanchorCurrentIndex), so the OLD onChange — keyed on
    /// the current asset's identity alone — never fired even though every
    /// previously-hidden sorted photo was re-inserted around the current
    /// one, most of them BEFORE it. The stale scroll offset survived that
    /// re-composition, so the strip visibly snapped toward its leading edge
    /// instead of staying on the current photo.
    ///
    /// Same "assert on real pixels, not the accessibility tree" rule as every
    /// other filmstrip test here (see check_filmstrip_overlap.py's doc
    /// comment for why) —
    /// check_filmstrip_current_cell_recentered.py locates the current cell
    /// by its white `strokeBorder` (FilmstripThumbnail's `.overlay`) and
    /// measures its rendered x-position against the filmstrip viewport's
    /// horizontal center in both screenshots below.
    ///
    /// hideSorted is turned ON before swiping (matching the owner's actual
    /// workflow — turn it on, then keep sorting), which means every
    /// predecessor of the current photo in the FILTERED list is, by
    /// construction, exactly what was just swiped away — advance() never
    /// fires while hideSorted is on (see markKept()/markForDelete()'s own
    /// comments), so the current photo is always whatever slides into the
    /// filtered list's leading slot. That makes the "before" shot
    /// ("46-...") legitimately show the current cell pinned at the filtered
    /// strip's leading edge no matter how correct the scroll-follow code
    /// is — confirmed empirically against a real screenshot of this exact
    /// shape (30-filmstrip-before-scale-swipes, CI run 31822841184: 5
    /// sequential hideSorted-on swipes from a fresh month land the current
    /// cell at the image's very first segment). Asserting "centered" there
    /// would fail even on genuinely-fixed code, so the checker only gates on
    /// the "after" shot ("47-...") — the real regression, and the only place
    /// "did the strip actually re-center" is a meaningful question: once
    /// hideSorted is off, both the swiped-away predecessors and the
    /// never-touched successors are back in the strip, giving the current
    /// photo real room on both sides.
    func test40FilmstripRecentersOnCurrentPhotoAfterUnhideAtScale() throws {
        relaunch(withExtraArguments: ["--seed-large-month", "--reset-hide-sorted", "--reset-sort-state"])
        XCTAssertTrue(app.staticTexts["My life"].waitForExistence(timeout: 30), "My life header should appear")
        let largeMonth = app.descendants(matching: .any)["monthCard.2026-06"].firstMatch
        XCTAssertTrue(waitForElementByScrolling(largeMonth, initialTimeout: 120),
                      "The large seeded month (2026-06) should appear in the grid")
        largeMonth.tap()
        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 60), "Deck should open on the large month")

        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Position label should appear")
        XCTAssertEqual(totalCount(fromPosition: position.label), Self.largeMonthCount,
                       "Opened deck should hold every seeded asset — got '\(position.label)'")

        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should offer the 'Sorted pics' toggle")
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        // A silently-missed toggle tap already wasted CI runs elsewhere in
        // this file (see test31's doc comment) — retry once, then assert the
        // toggle really reads "on" before trusting anything below.
        if sortedPicsToggle.exists, sortedPicsToggle.value as? String != "on" {
            sortedPicsToggle.tap()
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertEqual(sortedPicsToggle.value as? String, "on",
                       "Hide-sorted toggle did not turn on — every assertion below would measure the wrong mode")
        tapOutside()

        // 12 swipes: enough that once hideSorted is toggled back off, the
        // current photo has real room on BOTH sides (12 swiped-away
        // predecessors, ~276 untouched successors) — that's what makes
        // "does the strip re-center" a meaningful question on the
        // after-unhide shot below, rather than a trivially-clamped one.
        let swipeCount = 12
        for i in 0..<swipeCount {
            let goingLeft = i % 2 == 0
            let fromX: CGFloat = goingLeft ? 0.8 : 0.2
            let toX: CGFloat = goingLeft ? 0.05 : 0.95
            deckCard.coordinate(withNormalizedOffset: CGVector(dx: fromX, dy: 0.5))
                .press(forDuration: 0.1,
                       thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: toX, dy: 0.5)),
                       withVelocity: .default,
                       thenHoldForDuration: 0.1)
            Thread.sleep(forTimeInterval: 0.6)
        }

        let hiddenTotal = totalCount(fromPosition: position.label)
        XCTAssertEqual(hiddenTotal, Self.largeMonthCount - swipeCount,
                       "hideSorted should have hidden exactly the \(swipeCount) just-swiped photos (got '\(position.label)')")

        capture("46-filmstrip-hidden-before-unhide", delay: 0.5)

        // Toggle back off — same reopen-with-retry pattern as test24's
        // unhide step: re-tapping deck.filter in the same instant
        // tapOutside's dismiss animation is still resolving showHidePopover
        // back to false has been seen in CI to occasionally race the
        // popover binding and never reopen it.
        Thread.sleep(forTimeInterval: 0.5)
        app.buttons["deck.filter"].tap()
        if !sortedPicsToggle.waitForExistence(timeout: 3) {
            app.buttons["deck.filter"].tap()
        }
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should reopen with the same toggle")
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        if sortedPicsToggle.exists, sortedPicsToggle.value as? String != "off" {
            sortedPicsToggle.tap()
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertEqual(sortedPicsToggle.value as? String, "off",
                       "Hide-sorted toggle did not turn off — the strip below would still be measuring the filtered (hidden) state")
        tapOutside()

        let restoredTotal = totalCount(fromPosition: position.label)
        XCTAssertEqual(restoredTotal, Self.largeMonthCount,
                       "Toggling hideSorted off should restore the full count (expected \(Self.largeMonthCount), got '\(position.label)')")

        capture("47-filmstrip-recentered-after-unhide", delay: 0.5)
    }

    /// Regression for "the filmstrip snaps back to the current photo while I
    /// browse it": a count-only change of the strip (here the hideSorted
    /// toggle going off, the same shape as a remote album's loaded-only list
    /// growing as downloads finish) used to re-center on the current photo
    /// even after the user had scrolled the strip by hand. Hides 12 sorted
    /// photos, flicks the strip far from the current photo, un-hides (count
    /// grows, current photo unchanged) and checks by pixels that no
    /// white-bordered current cell has been pulled back to the strip's center.
    func test48FilmstripStaysWhereUserScrolledOnCountOnlyChange() throws {
        relaunch(withExtraArguments: ["--seed-large-month", "--reset-hide-sorted", "--reset-sort-state"])
        XCTAssertTrue(app.staticTexts["My life"].waitForExistence(timeout: 30), "My life header should appear")
        let largeMonth = app.descendants(matching: .any)["monthCard.2026-06"].firstMatch
        XCTAssertTrue(waitForElementByScrolling(largeMonth, initialTimeout: 120),
                      "The large seeded month (2026-06) should appear in the grid")
        largeMonth.tap()
        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 60), "Deck should open on the large month")
        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Position label should appear")

        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should offer the 'Sorted pics' toggle")
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        if sortedPicsToggle.exists, sortedPicsToggle.value as? String != "on" {
            sortedPicsToggle.tap()
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertEqual(sortedPicsToggle.value as? String, "on", "Hide-sorted toggle did not turn on")
        tapOutside()

        let swipeCount = 12
        for i in 0..<swipeCount {
            let goingLeft = i % 2 == 0
            let fromX: CGFloat = goingLeft ? 0.8 : 0.2
            let toX: CGFloat = goingLeft ? 0.05 : 0.95
            deckCard.coordinate(withNormalizedOffset: CGVector(dx: fromX, dy: 0.5))
                .press(forDuration: 0.1,
                       thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: toX, dy: 0.5)),
                       withVelocity: .default,
                       thenHoldForDuration: 0.1)
            Thread.sleep(forTimeInterval: 0.6)
        }
        XCTAssertEqual(totalCount(fromPosition: position.label), Self.largeMonthCount - swipeCount,
                       "hideSorted should have hidden the \(swipeCount) swiped photos (got '\(position.label)')")

        // Flick the strip by hand, far past the current photo. y comes from a
        // thumbnail's frame (vertical position is reliable; x frames are not).
        let thumb0 = app.descendants(matching: .any)["filmstrip.thumb.0"].firstMatch
        XCTAssertTrue(thumb0.waitForExistence(timeout: 10), "Filmstrip should be showing")
        let stripY = thumb0.frame.midY / app.frame.height
        for _ in 0..<6 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: stripY))
                .press(forDuration: 0.05,
                       thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: stripY)),
                       withVelocity: .fast,
                       thenHoldForDuration: 0)
            Thread.sleep(forTimeInterval: 0.8)
        }
        capture("97-filmstrip-browsed-before-count-change", delay: 0.5)

        // Count-only change: the current photo stays, the strip grows around it.
        app.buttons["deck.filter"].tap()
        if !sortedPicsToggle.waitForExistence(timeout: 3) {
            app.buttons["deck.filter"].tap()
        }
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should reopen")
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        if sortedPicsToggle.exists, sortedPicsToggle.value as? String != "off" {
            sortedPicsToggle.tap()
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertEqual(sortedPicsToggle.value as? String, "off", "Hide-sorted toggle did not turn off")
        tapOutside()
        XCTAssertEqual(totalCount(fromPosition: position.label), Self.largeMonthCount,
                       "Un-hiding should restore the full count (got '\(position.label)')")

        capture("98-filmstrip-browsed-after-count-change", delay: 1.0)
    }

    /// Reads the deck's pending-delete badge, treating its absence as 0 — the
    /// badge view is only rendered `if viewModel.pendingDeleteIDs.count > 0`
    /// (DeckView.swift), so "not present" and "present showing 0" are the
    /// same state and a bare `.label` read would crash on the former.
    private func pendingCount() -> Int {
        let badge = app.staticTexts["deck.pendingCount"]
        guard badge.exists else { return 0 }
        return Int(badge.label) ?? 0
    }

    /// Proves CompareViewModel's accept/reject marks are INDEPENDENT
    /// per-photo toggles, not a mutually-exclusive whole-group verdict
    /// (CompareViewModel.swift accept(_:)/reject(_:)/confirmResolution()).
    /// The old code kept a single `acceptedAssetID` that any reject wiped —
    /// so accepting photo 1 then rejecting photo 2 used to erase the accept
    /// entirely and cue the WHOLE group (all 4) for delete, keeping nothing.
    ///
    /// This test accepts photo 1, then rejects photo 2, then confirms. On
    /// the current per-photo semantics that must cue exactly the ONE
    /// rejected photo (not 4, not 0) and leave the accepted photo kept —
    /// the opposite of what the old exclusivity bug would have produced.
    func test32CompareAcceptThenRejectAreIndependentPerPhotoMarks() throws {
        // Clean sort/hideSorted state: without this, an earlier test method
        // in the same CI run could leave May's cluster A already resolved
        // (test06 does exactly that) or the pendingCount baseline nonzero,
        // making the +1 delta below unverifiable.
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-sort-state"])
        openMayDeck()
        let baseline = pendingCount()

        openCompare()
        acceptFirstComparePhoto()

        // Deterministic page-jump via the bottom thumbnail strip (see
        // CompareView.swift's compare.thumb.N identifier) rather than a
        // coordinate swipe on the TabView(.page) card — a swipe's landing
        // page depends on gesture-threshold timing, and whether the
        // not-yet-current page is even realized in the AX tree during the
        // transition is undefined; tapping compare.thumb.1 sets pageIndex
        // synchronously and unambiguously to the group's second photo.
        let secondThumb = app.descendants(matching: .any)["compare.thumb.1"].firstMatch
        XCTAssertTrue(secondThumb.waitForExistence(timeout: 5), "Second group member's thumbnail should exist in the bottom strip")
        secondThumb.tap()
        Thread.sleep(forTimeInterval: 0.5)

        let reject = app.buttons["compare.reject"].firstMatch
        XCTAssertTrue(reject.waitForExistence(timeout: 5), "Reject button should exist on the second card")
        reject.tap()
        Thread.sleep(forTimeInterval: 0.5)
        capture("32-compare-accept-then-reject", delay: 0.3)

        let confirmButton = app.buttons["compare.confirm"]
        XCTAssertTrue(confirmButton.isEnabled, "Confirm should be enabled — canConfirm is true whenever rejectedAssetIDs is non-empty")
        confirmButton.tap()

        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 10), "Confirming should return to the deck")
        XCTAssertFalse(app.staticTexts["Compare"].exists, "Compare header should be gone after confirming")

        let afterConfirm = pendingCount()
        capture("33-deck-after-accept-then-reject", delay: 0.3)
        XCTAssertEqual(afterConfirm, baseline + 1,
                       "Only the rejected photo (2) should be cued for delete — the accept on photo 1 must survive the later reject, not be wiped by it (baseline \(baseline), observed \(afterConfirm))")

        // Direct proof the accept survived: photo 1 (filmstrip index 0)
        // should read "kept", not "pending" or "unsorted".
        let thumb0 = app.descendants(matching: .any)["filmstrip.thumb.0"].firstMatch
        XCTAssertTrue(thumb0.waitForExistence(timeout: 5))
        XCTAssertEqual(thumb0.value as? String, "kept", "Photo 1's earlier accept must survive photo 2's later reject")
    }

    /// Companion to test32, opposite tap order, on a DIFFERENT burst group
    /// (September's 3-photo cluster B) — confirmResolution() marks a group
    /// resolved, so re-testing May's cluster A here would find it already
    /// gone.
    ///
    /// Rejects photo 1, then accepts photo 2, then confirms. Under the old
    /// mutually-exclusive code, accepting photo 2 would have wiped the
    /// reject on photo 1 too (the single acceptedAssetID/rejectedAssetIDs
    /// pair could only hold one verdict), leaving nothing cued. Under the
    /// current per-photo semantics both marks must survive independently:
    /// photo 1 cued for delete, photo 2 kept, and photo 3 — never touched —
    /// left unsorted rather than swept into either bucket.
    func test33CompareRejectThenAcceptAreIndependentPerPhotoMarks() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-sort-state"])
        openSeptemberDeck()
        let baseline = pendingCount()

        openCompare()
        let reject = app.buttons["compare.reject"].firstMatch
        XCTAssertTrue(reject.waitForExistence(timeout: 5), "Reject button should exist on the first card")
        reject.tap()
        Thread.sleep(forTimeInterval: 0.5)

        let secondThumb = app.descendants(matching: .any)["compare.thumb.1"].firstMatch
        XCTAssertTrue(secondThumb.waitForExistence(timeout: 5), "Second group member's thumbnail should exist in the bottom strip")
        secondThumb.tap()
        Thread.sleep(forTimeInterval: 0.5)

        let accept = app.buttons["compare.accept"].firstMatch
        XCTAssertTrue(accept.waitForExistence(timeout: 5), "Accept button should exist on the second card")
        accept.tap()
        Thread.sleep(forTimeInterval: 0.5)
        capture("34-compare-reject-then-accept", delay: 0.3)

        let confirmButton = app.buttons["compare.confirm"]
        XCTAssertTrue(confirmButton.isEnabled, "Confirm should be enabled — canConfirm is true whenever acceptedAssetIDs or rejectedAssetIDs is non-empty")
        confirmButton.tap()

        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 10), "Confirming should return to the deck")
        XCTAssertFalse(app.staticTexts["Compare"].exists, "Compare header should be gone after confirming")

        let afterConfirm = pendingCount()
        capture("35-deck-after-reject-then-accept", delay: 0.3)
        XCTAssertEqual(afterConfirm, baseline + 1,
                       "Only the rejected photo (1) should be cued for delete — the later accept on photo 2 must not wipe it (baseline \(baseline), observed \(afterConfirm))")

        // Direct proof both marks survived independently: photo 2 kept,
        // photo 3 (never touched in Compare) left unsorted rather than
        // being swept into either bucket.
        let thumb1 = app.descendants(matching: .any)["filmstrip.thumb.1"].firstMatch
        XCTAssertTrue(thumb1.waitForExistence(timeout: 5))
        XCTAssertEqual(thumb1.value as? String, "kept", "Photo 2's accept must survive photo 1's earlier reject")
        let thumb2 = app.descendants(matching: .any)["filmstrip.thumb.2"].firstMatch
        XCTAssertTrue(thumb2.waitForExistence(timeout: 5))
        XCTAssertEqual(thumb2.value as? String, "unsorted", "Photo 3 was never marked in Compare — it must stay unsorted, not be inferred into either bucket")
    }

    /// Regression test for the bug this session fixes: Compare's confirm
    /// used to cue rejected photos for delete (and mark any accepted photo
    /// kept) with NO undo entry recorded at all — `markPendingDelete`'s old
    /// doc comment said so explicitly ("deliberately skips the undo stack").
    /// That made Compare's confirm the ONE action in the app with zero undo
    /// support. This proves a single undo tap now reverses the whole
    /// resolution batch (the cued photo restored), clears its filmstrip X
    /// badge (not just the numeric pending count), and un-resolves the
    /// group so Compare offers it again. (This test only marks ONE of
    /// cluster A's 4 photos — see test42 for the batch-of-several case;
    /// rejecting one no longer cues the other 3, unlike the old
    /// whole-group-verdict code this session replaced.)
    func test34UndoReversesWholeCompareConfirmInOneTap() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-sort-state"])
        openMayDeck()
        let baseline = pendingCount()

        // MARK: Reject one photo -> exactly that one photo (cluster A's
        // first member) is cued for delete; the other 3 members are left
        // untouched (per-photo marks, not a whole-group verdict).
        openCompare()
        let reject = app.buttons["compare.reject"].firstMatch
        XCTAssertTrue(reject.waitForExistence(timeout: 5), "Reject button should exist")
        reject.tap()
        Thread.sleep(forTimeInterval: 0.5)
        let confirmButton = app.buttons["compare.confirm"]
        XCTAssertTrue(confirmButton.isEnabled, "Confirm should be enabled once a photo is rejected")
        confirmButton.tap()

        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 10), "Confirming should return to the deck")
        let afterConfirm = pendingCount()
        XCTAssertGreaterThan(afterConfirm, baseline,
                             "Confirming Compare should cue group members for delete, raising pendingCount above baseline \(baseline)")

        // Badge check, not just the count: thumb.0 is cluster A's first
        // member, unconditionally cued by this reject-only resolution. Its
        // accessibilityValue (not its frame — this repo's filmstrip AX
        // frames don't track real geometry, see check_filmstrip_overlap.py)
        // is what FilmstripThumbnail reports its badge state through.
        let thumb0 = app.descendants(matching: .any)["filmstrip.thumb.0"].firstMatch
        XCTAssertTrue(thumb0.waitForExistence(timeout: 5), "Cluster A's first photo should still be in the strip (hideSorted is off)")
        XCTAssertEqual(thumb0.value as? String, "pending",
                       "Cluster A's first photo should show the pending (red X) badge right after Compare confirm")
        capture("36-undo-compare-confirm-pending", delay: 0.3)

        // MARK: One undo tap -> the WHOLE resolution reverses.
        let undoButton = app.buttons["deck.undo"]
        XCTAssertTrue(undoButton.waitForExistence(timeout: 5))
        XCTAssertTrue(undoButton.isEnabled,
                      "Undo should be enabled right after a Compare confirm — this is exactly the bug: Compare confirm used to push no undo entry at all, so this button stayed permanently disabled whenever it was the only pending action")
        undoButton.tap()
        Thread.sleep(forTimeInterval: 1.0)

        let afterUndo = pendingCount()
        XCTAssertEqual(afterUndo, baseline,
                       "One undo tap should reverse the ENTIRE Compare confirm batch, returning pendingCount to baseline \(baseline), got \(afterUndo)")
        XCTAssertEqual(thumb0.value as? String, "unsorted",
                       "Cluster A's first photo's X badge should be gone after undo, not just the numeric count")
        capture("37-undo-compare-confirm-restored", delay: 0.3)

        // MARK: Compare re-offers the group after undo — un-resolving is
        // part of a correct undo, otherwise the user can restore the photos
        // but can never re-run the comparison that cued them.
        let comparePillAfterUndo = app.buttons["deck.comparePill"]
        XCTAssertTrue(comparePillAfterUndo.waitForExistence(timeout: 10),
                      "Compare pill should reappear on the burst-cluster card after undoing its confirm — the group must be un-resolved, not just the photos restored")
    }

    /// Coverage hole found this session: every earlier Compare-confirm test
    /// (test06/32/33/34) only ever asserted the numeric `deck.pendingCount`
    /// badge, never the filmstrip's own per-photo badges. Checks both
    /// hideSorted states after the SAME confirm: with it OFF, cued photos
    /// stay in the strip and must show the pending (X) badge; with it ON,
    /// the "any marked" filter (see DeckViewModel.refresh's doc comment)
    /// must drop them from the strip ENTIRELY — not just hide their badge,
    /// remove the cell.
    ///
    /// Marks are now per-photo (see CompareViewModel.reject), so getting all
    /// 4 cluster-A members cued for this test's badge sweep requires
    /// explicitly rejecting each one in turn — a single reject tap no longer
    /// cues the whole group the way the pre-fix code did.
    func test35FilmstripBadgesAfterCompareConfirmBothToggleStates() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-sort-state"])
        openMayDeck()

        // MARK: Reject each of cluster A's 4 members in turn -> thumb.0-3
        // all cued; May's 5th photo (5/18, standalone — not part of the
        // burst) lands at thumb.4, untouched by this confirm. Paging via
        // compare.thumb.N (not a card swipe) sets pageIndex synchronously —
        // same reasoning as test32/33 above.
        openCompare()
        for index in 0...3 {
            if index > 0 {
                let thumb = app.descendants(matching: .any)["compare.thumb.\(index)"].firstMatch
                XCTAssertTrue(thumb.waitForExistence(timeout: 5), "Compare thumbnail \(index) should exist in the bottom strip")
                thumb.tap()
                Thread.sleep(forTimeInterval: 0.3)
            }
            let reject = app.buttons["compare.reject"].firstMatch
            XCTAssertTrue(reject.waitForExistence(timeout: 5), "Reject button should exist for member \(index)")
            reject.tap()
            Thread.sleep(forTimeInterval: 0.3)
        }
        let confirmButton = app.buttons["compare.confirm"]
        XCTAssertTrue(confirmButton.isEnabled, "Confirm should be enabled once a photo is rejected")
        confirmButton.tap()
        XCTAssertTrue(app.descendants(matching: .any)["deck.card"].firstMatch.waitForExistence(timeout: 10),
                      "Confirming should return to the deck")

        // MARK: hideSorted OFF (the --reset-hide-sorted default) -> cued
        // photos stay VISIBLE in the strip, each showing the pending badge.
        for index in 0...3 {
            let thumb = app.descendants(matching: .any)["filmstrip.thumb.\(index)"].firstMatch
            XCTAssertTrue(thumb.waitForExistence(timeout: 5), "Cluster A member \(index) should be visible in the strip with hideSorted off")
            XCTAssertEqual(thumb.value as? String, "pending", "Cluster A member \(index) should show the pending badge with hideSorted off")
        }
        let thumb4 = app.descendants(matching: .any)["filmstrip.thumb.4"].firstMatch
        XCTAssertTrue(thumb4.waitForExistence(timeout: 5), "May's 5th (non-cluster) photo should also be visible")
        XCTAssertEqual(thumb4.value as? String, "unsorted", "May's 5th photo was never touched by this Compare confirm")
        capture("38-filmstrip-badges-hidesorted-off", delay: 0.3)

        // MARK: hideSorted ON -> visibleAssets (what the strip is built
        // over — see DeckView.positionAndFilmstrip) drops every cued/kept
        // photo, so cluster A disappears from the strip entirely and only
        // the untouched 5th photo remains, now at thumb.0.
        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should offer the 'Sorted pics' toggle")
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        tapOutside()

        let thumb0AfterFilter = app.descendants(matching: .any)["filmstrip.thumb.0"].firstMatch
        XCTAssertTrue(thumb0AfterFilter.waitForExistence(timeout: 5), "The one still-unsorted photo should remain in the strip")
        XCTAssertEqual(thumb0AfterFilter.value as? String, "unsorted", "The remaining strip entry should be May's untouched 5th photo, not a cued one")
        let thumb1AfterFilter = app.descendants(matching: .any)["filmstrip.thumb.1"].firstMatch
        XCTAssertFalse(thumb1AfterFilter.exists, "Every cued cluster A member should be ABSENT from the strip with hideSorted on — not just badge-less, gone entirely")
        capture("39-filmstrip-badges-hidesorted-on", delay: 0.3)
    }

    /// Reproduces the owner's real-device report DIRECTLY, not just via the
    /// filmstrip's side effects (test27/28/30/31 above): with "Hide Sorted
    /// Pics" ON, swiping should never leave the BIG CARD showing the
    /// just-swiped photo, even for one frame, while a fresh fetch is still
    /// in flight. A simulator's local PhotoKit library answers
    /// `PHImageManager.requestImage` in the same run-loop tick, so no CI run
    /// could ever land inside the async gap this bug lives in — that's
    /// exactly what `--slow-image-loads` (DEBUG-only, see
    /// `ThumbnailLoader.slowImageLoadsEnabled`) exists to stand in for.
    ///
    /// Seeded photos are flat, numbered colour cards (SeedLibrary.swift) —
    /// May's burst cluster assigns a distinct systemColor per asset — so
    /// "is the card still showing the swiped photo" is a real question a
    /// pixel comparison can answer and an accessibility read cannot (this
    /// repo's AX frames don't track rendered geometry — see
    /// check_filmstrip_overlap.py's precedent). check_deck_card_not_frozen.py
    /// does that comparison between this test's "before" and "immediately
    /// after" screenshots.
    ///
    /// This is the test the brief that produced this fix asked to be proven
    /// red-then-green: it must FAIL against DeckView.loadCurrentImage before
    /// the A1 promotion step exists, and PASS after.
    func test36DeckCardUpdatesImmediatelyUnderHideSortedWithSlowLoad() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-sort-state", "--slow-image-loads"])
        let deckCard = openMayDeck()

        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5), "Hide-sorted popover should offer the 'Sorted pics' toggle")
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        // A silently-missed toggle tap has already wasted several CI runs
        // this session (see test31's doc comment) — retry once, then assert
        // the toggle genuinely reads "on" before trusting anything below.
        if sortedPicsToggle.exists, sortedPicsToggle.value as? String != "on" {
            sortedPicsToggle.tap()
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertEqual(sortedPicsToggle.value as? String, "on",
                       "Hide-sorted toggle did not turn on — this test would otherwise measure the wrong mode")
        tapOutside()
        XCTAssertFalse(sortedPicsToggle.exists,
                       "Hide-sorted popover should be fully dismissed before capturing the pixel baseline below")

        // --slow-image-loads delays EVERY full-image fetch by
        // ThumbnailLoader.slowImageLoadDelay, and loadCurrentImage() awaits
        // two of them sequentially per card (currentImage, then the
        // nextImage prefetch) — so the very first card needs roughly double
        // that delay to fully settle, including its own nextImage prefetch,
        // before this test swipes. Without waiting this long, nextImage
        // might still be nil when the swipe happens, which would exercise a
        // different (also-correct) code path — the black-background case in
        // A1's doc comment — rather than the promotion this test exists to
        // prove.
        Thread.sleep(forTimeInterval: 6.0)

        capture("40-deck-card-before-swipe", delay: 0.2)

        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)

        // Deliberately far shorter than slowImageLoadDelay (2.5s) — this
        // captures the exact window where, pre-fix, currentImage still held
        // the swiped-away photo. `capture`'s own settle delay is the only
        // wait here; anything longer would let the artificial delay elapse
        // and hide the bug this test exists to catch.
        capture("41-deck-card-immediately-after-swipe", delay: 0.15)
    }

    /// Opens a month's deck, starts the frame monitor, performs several
    /// sustained drags, and returns the monitor's summary line.
    ///
    /// Self-proving: a prior version of this test could PASS while the
    /// gesture never reached the card at all (byte-identical perf stats
    /// across idle/drag, and the wrong month's deck open the whole time —
    /// see the commit that introduced these asserts). So before trusting any
    /// perf numbers, this now asserts (1) the deck that actually opened is
    /// the one asked for, by reading its "N OF M" position label and title,
    /// and (2) the card's on-screen frame visibly displaces during the drag
    /// phase, by sampling `deckCard.frame` immediately after each gesture
    /// returns (XCUITest can't sample mid-gesture — a single press/drag/hold
    /// call is synchronous — but the touch-up and the spring-back animation
    /// are not simultaneous, so a same-instant read after the call returns
    /// still catches the displaced position, same idea as it working for the
    /// video-frame evidence).
    private func measureDrags(onMonth identifier: String, label: String, expectedCount: Int) -> (idle: String, drag: String) {
        let monthCard = app.descendants(matching: .any)[identifier].firstMatch
        // Scrolling search, not a plain waitForExistence. The grid is lazy, so
        // a month that has never been scrolled into view is not realized and
        // does not exist for XCUITest — waiting on it for three minutes finds
        // nothing, which is exactly how runs 31147198399 and 31148040886
        // failed. A brief attempt at removing the scroll was justified by the
        // repeated-snapshot timeouts in run 31145901185, but those came from
        // the main thread being blocked by inline seeding (fixed in 54155d5),
        // not from scrolling.
        //
        // The stale-match risk that motivated dropping it is covered instead
        // by the deck.position assertion below, which proves after the fact
        // that the deck actually opened is the one asked for.
        XCTAssertTrue(waitForElementByScrolling(monthCard, initialTimeout: 180),
                      "\(label): month \(identifier) should appear in the grid")
        // Coordinate tap rather than .tap(): the card can report as not
        // hittable while perfectly visible (a floating overlay overlapping its
        // reported frame is enough), and that aborted the previous run.
        monthCard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()

        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 60), "\(label): deck should open")
        let title = app.descendants(matching: .any)["deck.title"].firstMatch
        let stats = app.descendants(matching: .any)["perf.stats"].firstMatch
        let position = app.descendants(matching: .any)["deck.position"].firstMatch

        // Positive proof the RIGHT deck opened — the failure mode this is
        // guarding against is silent: the wrong (already-open) deck stays on
        // screen and every later measurement is quietly meaningless.
        XCTAssertTrue(position.waitForExistence(timeout: 10), "\(label): position label should appear")
        let openedCount = totalCount(fromPosition: position.label)
        XCTAssertEqual(openedCount, expectedCount,
                       "\(label): opened deck holds \(openedCount) photos (position label '\(position.label)'), expected \(expectedCount) — wrong month's deck is open")
        let axDump = XCTAttachment(string: "title='\(title.label)' position='\(position.label)' identifier=\(identifier)")
        axDump.name = "\(label)-deck-identity"
        axDump.lifetime = .keepAlways
        add(axDump)

        // Phase 1 — idle baseline. Nothing is touched; this is what the deck
        // costs while doing nothing. Without it a bad drag number can't be
        // told apart from a bad baseline.
        title.press(forDuration: 1.0)
        Thread.sleep(forTimeInterval: 4.0)
        let idleSummary = stats.waitForExistence(timeout: 10) ? stats.label : "probe missing"
        title.press(forDuration: 1.0)   // stop

        // Phase 2 — dragging. Deliberately SHORT drags: the swipe threshold is
        // 110pt, and these travel well under it, so the card springs back and
        // nothing is marked for deletion. Previously five full swipes marked
        // every photo, and exiting via X then attempted a real PhotoKit
        // delete and hung the test.
        //
        // Coordinates are computed from the card's real on-screen frame
        // (`app.coordinate` + a point offset) rather than
        // `deckCard.coordinate(withNormalizedOffset:)` — element-relative
        // normalized coordinates on this element previously correlated with
        // the synthesized touch getting swallowed by a system gesture
        // instead of the app's DragGesture (the recording showed the
        // simulator dropping to the app switcher mid-drag). Velocity is
        // `.default` rather than `.slow`: a slow multi-second synthetic touch
        // is exactly the shape XCUITest's gesture synthesis is known to
        // desynchronize on.
        let cardFrame = deckCard.frame
        let dragY = cardFrame.midY
        let leftX = cardFrame.minX + cardFrame.width * 0.28
        let rightX = cardFrame.minX + cardFrame.width * 0.72
        let restFrame = deckCard.frame
        var maxDisplacement: CGFloat = 0

        title.press(forDuration: 1.0)   // start (resets counters)
        Thread.sleep(forTimeInterval: 0.5)
        for i in 0..<6 {
            let goingLeft = i % 2 == 0
            let fromX = goingLeft ? rightX : leftX
            let toX = goingLeft ? leftX : rightX
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: fromX, dy: dragY))
            let end = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: toX, dy: dragY))
            start.press(forDuration: 0.1,
                        thenDragTo: end,
                        withVelocity: .default,
                        thenHoldForDuration: 0.1)

            // Sample immediately — the touch just lifted; the spring-back
            // animation hasn't had time to complete.
            let displaced = abs(deckCard.frame.midX - restFrame.midX)
            maxDisplacement = max(maxDisplacement, displaced)
            if i == 0 { capture("22a-\(label)-drag-left-tint", delay: 0) }
            if i == 1 { capture("22b-\(label)-drag-right-tint", delay: 0) }
            Thread.sleep(forTimeInterval: 0.2)
        }
        let dragSummary = stats.waitForExistence(timeout: 10) ? stats.label : "probe missing"
        title.press(forDuration: 1.0)   // stop

        XCTAssertGreaterThan(maxDisplacement, 20,
                             "\(label): deck card frame never visibly displaced during the drag phase (max observed \(maxDisplacement)pt) — the gesture is not reaching the card")

        // Nothing pending, so the X is a plain dismiss.
        app.buttons["deck.commit"].tap()
        _ = app.staticTexts["My life"].waitForExistence(timeout: 20)
        return (idleSummary, dragSummary)
    }

    /// One tap on the hanger logs the photo and swipes it right: the deck
    /// moves to the next (unlogged) photo, the first photo reads "kept", and
    /// the "Logged to Outfits" toast is up. After relaunch the deck reopens on
    /// the first photo with its hanger lilac (logged state persisted).
    /// Asserted on screenshot pixels by .github/scripts/check_outfit_button.py
    /// (before / after / relaunched), never on element frames.
    func test52DeckLogOutfitFillsButtonAndPersists() throws {
        relaunch(withExtraArguments: ["--reset-outfit-log"])
        openMayDeck()
        let button = app.buttons["deck.logOutfit"]
        XCTAssertTrue(button.waitForExistence(timeout: 10), "Log-as-outfit button should exist on a photo card")
        XCTAssertEqual(button.value as? String, "not logged")
        let thumb0 = app.descendants(matching: .any)["filmstrip.thumb.0"].firstMatch
        XCTAssertTrue(thumb0.waitForExistence(timeout: 5))
        XCTAssertEqual(thumb0.value as? String, "unsorted")
        capture("60-outfit-before-tap", delay: 0.5)

        button.tap()
        // Toast is up for ~4s; capture well inside that window, after the
        // fly-off has finished.
        capture("61-outfit-after-tap", delay: 0.8)
        XCTAssertTrue(app.buttons["deck.outfitToast.review"].exists, "Review now action should be on the toast")
        XCTAssertEqual(thumb0.value as? String, "kept", "Logging an outfit should swipe the photo right (keep)")
        XCTAssertEqual(button.value as? String, "not logged", "Deck should have advanced to the next, unlogged photo")

        relaunch(withExtraArguments: [])
        openMayDeck()
        XCTAssertTrue(app.buttons["deck.logOutfit"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["deck.logOutfit"].value as? String, "logged",
                       "Reopened deck starts on the logged photo, whose logged state should persist")
        // Past the toast's 4s lifetime, and no toast is ever shown on a plain reopen.
        capture("62-outfit-after-relaunch", delay: 1.0)
    }

    /// Tapping the lilac hanger removes the photo from Outfits: the hanger
    /// goes white at once, the card stays put, and the toast offers Undo,
    /// which makes it lilac again.
    func test53DeckRemoveOutfitWithUndo() throws {
        relaunch(withExtraArguments: ["--reset-outfit-log"])
        openMayDeck()
        let button = app.buttons["deck.logOutfit"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()
        // Logging swiped to the next photo; reopen the deck on the logged one.
        relaunch(withExtraArguments: [])
        openMayDeck()
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        XCTAssertEqual(button.value as? String, "logged")
        let thumb0 = app.descendants(matching: .any)["filmstrip.thumb.0"].firstMatch
        let sortBefore = thumb0.value as? String

        button.tap()
        let undo = app.buttons["deck.outfitToast.undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 2), "Removed toast should offer Undo")
        capture("63-outfit-removed", delay: 0.3)
        XCTAssertEqual(button.value as? String, "not logged", "Removal is immediate")
        XCTAssertEqual(thumb0.value as? String, sortBefore, "Removing must not swipe the card")

        undo.tap()
        XCTAssertEqual(button.value as? String, "logged", "Undo logs it again")
        XCTAssertFalse(undo.exists, "Undo dismisses the toast")
    }

    /// setUp already launched the app; relaunching is how a test opts into
    /// extra seeding without making every other test pay for it.
    private func relaunch(withExtraArguments extra: [String]) {
        app.terminate()
        app.launchArguments = Self.baseLaunchArguments + extra
        app.launch()
        dismissPhotoPermissionSheetIfPresent()
    }

    /// Every test starts from the My Life grid (openMyLifeGrid asserts the
    /// header on launch), so the app's launch-into-latest-deck behaviour is
    /// switched off here and covered on its own by
    /// test37LaunchOpensLatestMonthDeck, which launches without the flag.
    private static let baseLaunchArguments = ["--seed-library", "--skip-auto-open-deck"]

    /// A cold launch should land in the newest month's deck (March 2026 is
    /// the latest month SeedLibrary writes), not on the grid; closing that
    /// deck returns to the grid, and leaving/re-entering the My Life tab must
    /// not open it a second time. Launches WITHOUT --skip-auto-open-deck —
    /// this is the only test on the real launch path.
    func test37LaunchOpensLatestMonthDeck() throws {
        app.terminate()
        app.launchArguments = ["--seed-library"]
        app.launch()
        dismissPhotoPermissionSheetIfPresent()

        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 120),
                      "Launch should open a deck without any grid tap")
        XCTAssertTrue(app.staticTexts["March 2026"].waitForExistence(timeout: 5),
                      "Auto-opened deck should be the NEWEST seeded month (March 2026), not whichever bucket PhotoKit listed first")
        capture("37-launch-latest-deck")

        // Nothing pending, so X is a plain dismiss back to the grid.
        app.buttons["deck.commit"].tap()
        XCTAssertTrue(app.staticTexts["My life"].waitForExistence(timeout: 10),
                      "Closing the auto-opened deck should show the grid")

        // One-shot: coming back to the tab must not re-open the deck.
        app.buttons["tab.utilities"].tap()
        XCTAssertTrue(app.staticTexts["Utilities"].waitForExistence(timeout: 5))
        app.buttons["tab.myLife"].tap()
        XCTAssertTrue(app.staticTexts["My life"].waitForExistence(timeout: 5))
        XCTAssertFalse(deckCard.waitForExistence(timeout: 3),
                       "Returning to the My Life tab re-opened the deck — auto-open must fire once per launch")
    }

    /// A launch should reopen whichever month the user last swiped in, not
    /// always the calendar-latest one test37 above covers — so coming back
    /// to a half-sorted old month resumes it instead of dropping the user
    /// on the newest month every time. `--reset-sort-state` clears both the
    /// SwiftData sort marks and the UserDefaults "last swiped month"
    /// pointer (see AppState's `--reset-sort-state` block), so this test
    /// controls that pointer itself rather than inheriting whatever an
    /// earlier test in this run left behind. Launches WITHOUT
    /// --skip-auto-open-deck, same as test37 — this is the real launch path.
    func test41LaunchReopensLastSwipedMonth() throws {
        app.terminate()
        app.launchArguments = ["--seed-library", "--reset-sort-state"]
        app.launch()
        dismissPhotoPermissionSheetIfPresent()

        // No swipe history yet, so this should fall back to latest, same as
        // test37 — dismiss it to get back to the grid.
        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 120), "Launch should open a deck without any grid tap")
        XCTAssertTrue(app.staticTexts["March 2026"].waitForExistence(timeout: 5),
                      "With no swipe history yet, launch should fall back to the newest month")
        app.buttons["deck.commit"].tap()
        XCTAssertTrue(app.staticTexts["My life"].waitForExistence(timeout: 10))

        // Navigate to a much older month and swipe on its first card.
        let mayMonth = app.descendants(matching: .any)["monthCard.2025-05"].firstMatch
        XCTAssertTrue(waitForElementByScrolling(mayMonth, initialTimeout: 30),
                      "Seeded month 2025-05 should appear in the grid")
        mayMonth.tap()
        let mayCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(mayCard.waitForExistence(timeout: 20), "May's deck should open")
        XCTAssertTrue(app.staticTexts["May 2025"].waitForExistence(timeout: 5))

        mayCard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: mayCard.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        // Swiping calls SortStore.setState, which stamps May's month key as
        // "last swiped" — give the write a beat to land before killing the
        // process.
        Thread.sleep(forTimeInterval: 0.5)

        app.terminate()
        app.launchArguments = ["--seed-library"]
        app.launch()
        dismissPhotoPermissionSheetIfPresent()

        XCTAssertTrue(deckCard.waitForExistence(timeout: 120), "Relaunch should still auto-open a deck")
        XCTAssertTrue(app.staticTexts["May 2025"].waitForExistence(timeout: 5),
                      "Relaunch should reopen May 2025 — the month actually swiped in — not March 2026 (the calendar-latest month)")
    }

    /// Regression test for the bug this session fixes: ComparePhotoCardView
    /// drew its photo with `.aspectRatio(contentMode: .fill)`, which crops a
    /// source photo to fill the box instead of shrinking it to fit inside —
    /// so any photo whose aspect ratio didn't match Compare's (roughly
    /// portrait) card got zoomed in, cutting off its edges, even though the
    /// SAME photo shows uncropped in Deck (PicnicSwipeCard's imageView is
    /// `.scaleAspectFit`, see PicnicSwipeCard.swift:156). November's burst
    /// cluster C is landscape (800x600) specifically to reproduce the
    /// mismatch — see openNovemberDeck()'s doc comment for why this test
    /// can't reuse May's or September's cluster (both already confirmed and
    /// resolved by earlier alphabetically-sorted tests).
    ///
    /// XCUITest's accessibility-tree element frames don't track this repo's
    /// real rendered geometry (established precedent — see
    /// check_filmstrip_overlap.py's doc comment), so this is a pixel
    /// question, not an element-frame one:
    /// check_compare_letterbox.py measures the actual rendered band of the
    /// seeded flat colour in the "42-compare-landscape-not-cropped"
    /// screenshot this test captures, and asserts its aspect ratio matches
    /// `.fit` (~0.75 for an 800x600 source) with dark letterbox bars above
    /// and below it — either signal alone would catch `.fill`'s crop
    /// (`.fill` renders far taller than wide, no letterbox bars at all).
    func test38CompareLandscapePhotoIsNotCropped() throws {
        openNovemberDeck()
        openCompare()

        // The card's photo loads asynchronously (ComparePhotoCardView's
        // `.task` calls `ThumbnailLoader.fullImage`, see its `image = await
        // ThumbnailLoader.fullImage(...)` line) — waiting for the accept
        // button (present as soon as Compare's chrome renders, regardless of
        // photo load state) isn't sufficient on its own, so this also gives
        // the async image load itself a fixed settle window before
        // capturing, the same pattern test20/28 use for this same view.
        let accept = app.buttons["compare.accept"].firstMatch
        XCTAssertTrue(accept.waitForExistence(timeout: 10), "Accept button should exist on the Compare card")
        Thread.sleep(forTimeInterval: 1.5)
        capture("42-compare-landscape-not-cropped", delay: 0.3)
    }

    /// Regression test for this session's fix ("Open Compare on the photo it
    /// was tapped from"): DeckView used to pass only the CompareGroup to the
    /// Compare cover and CompareView hard-coded `pageIndex = 0`, so tapping
    /// the Compare pill from the SECOND (or later) member of a burst cluster
    /// still opened Compare on the group's FIRST photo — a silent switch to
    /// a different photo than the one the user was looking at. The fix
    /// (DeckPresentation.compare now carries the tapped card's asset id;
    /// CompareView seeds pageIndex from it) is proven here.
    ///
    /// November's burst cluster C (SeedLibrary.swift, 2025-11-01
    /// 09:00:00/03/06 = seed idx 19/20/21) is three flat, distinct colours —
    /// systemBrown, systemRed, systemOrange — and Deck opens on member 0
    /// (brown), the same cluster/entry point test38 uses (see
    /// openNovemberDeck()'s doc comment for why no other cluster survives to
    /// this point in a full-suite run). This test swipes right (keep) once
    /// to advance from member 0 (brown) to member 1 (red): a keep does NOT
    /// resolve the CompareGroup itself — only Compare's own confirm flow
    /// does (DeckView gates the pill on `isGroupResolved`) — so the pill
    /// still shows on member 1's card and still points at the same 3-member
    /// group. Pre-fix, tapping it from there still seeded pageIndex 0,
    /// landing back on member 0 (brown); post-fix it lands on member 1
    /// (red).
    ///
    /// hideSorted is explicitly reset before the swipe: DeckViewModel's
    /// hideSorted flag is a UserDefaults key that survives every earlier
    /// test method in the same CI run (see AppState.init's `#if DEBUG`
    /// block — there is no automatic per-launch reset, only the explicit
    /// `--reset-hide-sorted` argument), and if it were left ON from an
    /// earlier test, marking member 0 kept would drop it out of the
    /// filtered deck immediately, making member 1 the new numerator-1 card
    /// instead of numerator-2 — silently changing which photo this test
    /// thinks it swiped onto. `--reset-sort-state` likewise guards against
    /// leftover marks, matching test14/test21's "force a known starting
    /// state" convention.
    ///
    /// Colour identity, not an element-frame read — see
    /// check_compare_letterbox.py's doc comment for why XCUITest's
    /// accessibility frames aren't trustworthy geometry in this repo; here
    /// it's not even geometry, it's WHICH photo is on screen, further still
    /// from anything AX exposes. check_compare_start_index.py compares the
    /// deck card's dominant colour before/after the swipe (proving the swipe
    /// really advanced) against Compare's dominant photo colour once opened
    /// (proving it matches the tapped card, not the group's first).
    func test39CompareOpensOnTappedPhoto() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-sort-state"])
        let deckCard = openNovemberDeck()

        // Let the card's async image load settle before trusting the
        // member-0 colour baseline below — same window test38 gives the
        // Compare card's own async image load.
        Thread.sleep(forTimeInterval: 1.5)
        capture("43-deck-first-member", delay: 0.2)

        // Swipe right = keep, the exact sustained press-and-drag pattern
        // test14HideSortedActuallyFilters uses (WalkthroughUITests.swift
        // ~585-588) — a quick swipeRight() flick doesn't reliably clear this
        // repo's DragGesture threshold.
        // TWICE, to land on member 2 (orange, seed idx 21): member 1 (red,
        // idx 20) is also the group's BEST photo (largest file — see
        // CompareViewModel.bestAssetID), so a regression that opened Compare
        // on the BEST member instead of the tapped one would have produced a
        // byte-identical screenshot from member 1. Member 2 is neither the
        // group's first nor its BEST, so both wrong-start regressions differ
        // from it in colour.
        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        for expectedPosition in [2, 3] {
            deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
                .press(forDuration: 0.1,
                       thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)),
                       withVelocity: .default,
                       thenHoldForDuration: 0.1)
            XCTAssertTrue(position.waitForExistence(timeout: 10), "Position label should appear")
            Thread.sleep(forTimeInterval: 1.0)
            XCTAssertEqual(numerator(fromPosition: position.label), expectedPosition,
                           "Each keep-swipe should advance the deck by one — expected position \(expectedPosition)")
        }

        // Same settle window as above before trusting member 2's colour.
        Thread.sleep(forTimeInterval: 1.5)
        capture("44-deck-tapped-member", delay: 0.2)

        // The pill must still exist on member 2's card (same unresolved
        // group) — openCompare() itself asserts this.
        openCompare()
        let accept = app.buttons["compare.accept"].firstMatch
        XCTAssertTrue(accept.waitForExistence(timeout: 10), "Accept button should exist on the Compare card")
        Thread.sleep(forTimeInterval: 1.5)
        capture("45-compare-opened-on-tapped-member", delay: 0.3)
    }

    /// Regression test for bug report #1 this session fixes: multi-select.
    /// The old code kept a single `acceptedAssetID` and a single
    /// `rejectedAssetIDs` set that any opposing tap wiped, so rejecting one
    /// photo out of a burst cluster used to cue the WHOLE group for delete
    /// (or, if a photo had been accepted first, that accept would be
    /// silently erased). Marking three different photos three different
    /// ways in the SAME group — reject, reject, accept — must now cue
    /// EXACTLY the 2 rejected photos, keep the accepted one, and leave the
    /// 4th (never touched) member unsorted. On the old code this would have
    /// cued all 4 (if the last action were treated as resolving the group)
    /// or only 1 (if only the most recent mark survived) — either way not
    /// the 2 this test demands, which is the mutation this test must kill.
    func test42CompareMultiSelectCuesExactlyTheMarkedPhotos() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-sort-state"])
        openMayDeck()
        let baseline = pendingCount()
        openCompare()

        // Reject photo 0 (first card, no paging needed).
        let reject = app.buttons["compare.reject"].firstMatch
        XCTAssertTrue(reject.waitForExistence(timeout: 5), "Reject button should exist on the first card")
        reject.tap()
        Thread.sleep(forTimeInterval: 0.5)

        // Page to photo 1, reject it too.
        let thumb1 = app.descendants(matching: .any)["compare.thumb.1"].firstMatch
        XCTAssertTrue(thumb1.waitForExistence(timeout: 5), "Second member's thumbnail should exist in the bottom strip")
        thumb1.tap()
        Thread.sleep(forTimeInterval: 0.5)
        let reject2 = app.buttons["compare.reject"].firstMatch
        XCTAssertTrue(reject2.waitForExistence(timeout: 5), "Reject button should exist on the second card")
        reject2.tap()
        Thread.sleep(forTimeInterval: 0.5)

        // Page to photo 2, ACCEPT it — a different verdict on a third photo.
        let thumb2 = app.descendants(matching: .any)["compare.thumb.2"].firstMatch
        XCTAssertTrue(thumb2.waitForExistence(timeout: 5), "Third member's thumbnail should exist in the bottom strip")
        thumb2.tap()
        Thread.sleep(forTimeInterval: 0.5)
        let accept = app.buttons["compare.accept"].firstMatch
        XCTAssertTrue(accept.waitForExistence(timeout: 5), "Accept button should exist on the third card")
        accept.tap()
        Thread.sleep(forTimeInterval: 0.5)
        capture("46-compare-multiselect-mixed-marks", delay: 0.3)

        let confirmButton = app.buttons["compare.confirm"]
        XCTAssertTrue(confirmButton.isEnabled, "Confirm should be enabled with 3 photos marked")
        confirmButton.tap()

        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 10), "Confirming should return to the deck")
        XCTAssertFalse(app.staticTexts["Compare"].exists, "Compare header should be gone after confirming")

        let afterConfirm = pendingCount()
        capture("47-deck-after-multiselect-confirm", delay: 0.3)
        XCTAssertEqual(afterConfirm, baseline + 2,
                       "Exactly the 2 rejected photos (0 and 1) should be cued for delete — not all 4 and not just 1 (baseline \(baseline), observed \(afterConfirm))")

        let thumb2AfterConfirm = app.descendants(matching: .any)["filmstrip.thumb.2"].firstMatch
        XCTAssertTrue(thumb2AfterConfirm.waitForExistence(timeout: 5))
        XCTAssertEqual(thumb2AfterConfirm.value as? String, "kept", "Photo 2 was accepted, so it should be marked kept, not cued for delete")

        let thumb3AfterConfirm = app.descendants(matching: .any)["filmstrip.thumb.3"].firstMatch
        XCTAssertTrue(thumb3AfterConfirm.waitForExistence(timeout: 5))
        XCTAssertEqual(thumb3AfterConfirm.value as? String, "unsorted", "Photo 3 was never marked in Compare — it must stay unsorted, not be swept into either bucket by the batch confirm")
    }

    /// Regression test for bug report #2 this session fixes: the filmstrip
    /// dot at the bottom of Compare only ever consulted `acceptedAssetID`
    /// (CompareView.swift's bottomBar), so a rejected photo's dot rendered
    /// `.clear` with no accessibilityValue at all — identical to an
    /// untouched photo. There was no way to see, from inside Compare before
    /// confirming, which photos had been cued for deletion. This asserts
    /// the dot's accessibilityValue directly, while still inside Compare
    /// (never confirmed), for all three states: unsorted, pending (reject),
    /// and kept (accept) — and that marking one photo doesn't bleed onto an
    /// untouched sibling's dot.
    func test43CompareThumbBadgesReflectMarksBeforeConfirm() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-sort-state"])
        openMayDeck()
        openCompare()

        let thumb0 = app.descendants(matching: .any)["compare.thumb.0"].firstMatch
        let thumb1 = app.descendants(matching: .any)["compare.thumb.1"].firstMatch
        XCTAssertTrue(thumb0.waitForExistence(timeout: 5))
        XCTAssertTrue(thumb1.waitForExistence(timeout: 5))
        XCTAssertEqual(thumb0.value as? String, "unsorted", "Nothing has been marked yet")

        let reject = app.buttons["compare.reject"].firstMatch
        XCTAssertTrue(reject.waitForExistence(timeout: 5))
        reject.tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(thumb0.value as? String, "pending",
                       "Rejected photo's dot should read 'pending' (red) — old code had no accessibilityValue for this case at all")
        XCTAssertEqual(thumb1.value as? String, "unsorted", "An untouched sibling thumbnail must not be affected by another photo's reject")
        capture("48-compare-reject-dot-before-confirm", delay: 0.3)

        // MARK: The reject above ADDED a mark, so Compare auto-advanced the
        // pager to photo 1 (see CompareView.advancePastMarkedCard) — page
        // explicitly back to photo 0 so the accept below flips THIS photo's
        // dot rather than marking photo 1 instead.
        thumb0.tap()
        Thread.sleep(forTimeInterval: 0.5)
        let accept = app.buttons["compare.accept"].firstMatch
        XCTAssertTrue(accept.waitForExistence(timeout: 5))
        accept.tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(thumb0.value as? String, "kept", "Accepting should flip the same photo's dot from pending to kept")
        capture("49-compare-accept-dot-before-confirm", delay: 0.3)
    }

    /// Regression test for the toggle-off behavior `reject`/`accept` gained
    /// this session: tapping the same mark button twice on the same photo
    /// un-marks it, rather than being a no-op or an error. Also proves
    /// `canConfirm` (and therefore the confirm button's enabled state)
    /// tracks the mark being removed, not just added.
    func test44CompareRejectTwiceTogglesBackToUnsorted() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-sort-state"])
        openMayDeck()
        openCompare()

        let reject = app.buttons["compare.reject"].firstMatch
        let confirmButton = app.buttons["compare.confirm"]
        XCTAssertTrue(reject.waitForExistence(timeout: 5))
        XCTAssertFalse(confirmButton.isEnabled, "Confirm should start disabled with nothing marked")

        reject.tap()
        Thread.sleep(forTimeInterval: 0.5)
        let thumb0 = app.descendants(matching: .any)["compare.thumb.0"].firstMatch
        XCTAssertTrue(thumb0.waitForExistence(timeout: 5))
        XCTAssertEqual(thumb0.value as? String, "pending", "First reject tap should mark the photo pending")
        XCTAssertTrue(confirmButton.isEnabled, "Confirm should enable once a photo is rejected")

        // MARK: That first reject ADDED a mark, so Compare auto-advanced
        // the pager to photo 1 (see CompareView.advancePastMarkedCard) —
        // page explicitly back to photo 0 so the second reject tap toggles
        // THIS photo's mark off, instead of landing a fresh mark on photo 1.
        thumb0.tap()
        Thread.sleep(forTimeInterval: 0.5)
        reject.tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(thumb0.value as? String, "unsorted",
                       "A second reject tap on the same photo should toggle the mark back off, not re-apply or error")
        XCTAssertFalse(confirmButton.isEnabled, "Confirm should disable again once the only mark on the group was toggled off")
        capture("50-compare-reject-toggle-off", delay: 0.3)
    }

    /// Regression test for this session's fix: marking a photo in Compare
    /// (CompareView.advancePastMarkedCard) auto-advances the pager to the
    /// next card, so a burst can be worked through with one tap per photo
    /// instead of a tap-then-swipe each time.
    ///
    /// Never asserts on element frames (this repo's AX frames don't track
    /// real geometry — see check_filmstrip_overlap.py's precedent). Instead
    /// it proves "which card is the pager currently showing" the same way
    /// test32/33/42 prove per-photo mark independence: by reading each
    /// thumbnail's own `accessibilityValue` (unsorted/pending/kept) after a
    /// mark tap that deliberately does NOT re-page first. If the pager had
    /// NOT advanced, that tap would land on the same photo again — toggling
    /// its existing mark back OFF. If it HAD advanced, the tap lands on a
    /// fresh, still-unsorted photo — ADDING a new mark instead. Those two
    /// outcomes are distinguishable purely from thumbnail state, with no
    /// frame read anywhere.
    ///
    /// Runs on May's cluster A (4 members, thumb.0-3 — same group test35
    /// uses), entirely inside one Compare session so each step's starting
    /// thumbnail state is exactly what the previous step left behind.
    func test45CompareMarkAutoAdvancesToNextCard() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-sort-state"])
        openMayDeck()
        openCompare()

        let reject = app.buttons["compare.reject"].firstMatch
        let accept = app.buttons["compare.accept"].firstMatch
        let favorite = app.buttons["compare.favorite"].firstMatch
        let thumb0 = app.descendants(matching: .any)["compare.thumb.0"].firstMatch
        let thumb1 = app.descendants(matching: .any)["compare.thumb.1"].firstMatch
        let thumb2 = app.descendants(matching: .any)["compare.thumb.2"].firstMatch
        let thumb3 = app.descendants(matching: .any)["compare.thumb.3"].firstMatch
        XCTAssertTrue(reject.waitForExistence(timeout: 5))
        XCTAssertTrue(thumb0.waitForExistence(timeout: 5))
        XCTAssertTrue(thumb1.waitForExistence(timeout: 5))
        XCTAssertTrue(thumb2.waitForExistence(timeout: 5))
        XCTAssertTrue(thumb3.waitForExistence(timeout: 5))

        // MARK: Trash on the first card advances the pager to the second.
        // reject.tap() #1 marks photo 0 pending (a fresh ADD, since nothing
        // is marked yet) — if that also advanced the pager, a SECOND
        // reject.tap() with no paging in between lands on photo 1 (also a
        // fresh ADD, so it marks pending too) rather than re-hitting photo 0
        // (which would instead TOGGLE IT OFF, since a same-photo tap #2 is
        // always a remove). Both thumbnails reading "pending" afterward is
        // only possible if the second tap landed on a different photo than
        // the first — i.e. the pager moved.
        reject.tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(thumb0.value as? String, "pending", "First trash tap should mark photo 0 pending")
        reject.tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(thumb0.value as? String, "pending",
                       "Photo 0's mark must survive the second trash tap — if the pager had NOT advanced, that tap would have re-hit photo 0 and toggled it back to unsorted")
        XCTAssertEqual(thumb1.value as? String, "pending",
                       "The second trash tap (no re-paging) should have landed on photo 1, proving the first tap advanced the pager past photo 0")
        capture("51-compare-autoadvance-trash", delay: 0.3)

        // MARK: Thumbs-up also advances. Page explicitly to the still-
        // untouched photo 2, then repeat the same two-tap proof with accept:
        // photo 2's fresh accept.tap() should mark it kept AND advance to
        // photo 3, so a second accept.tap() (no re-paging) marks photo 3
        // kept too rather than un-marking photo 2.
        thumb2.tap()
        Thread.sleep(forTimeInterval: 0.5)
        accept.tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(thumb2.value as? String, "kept", "First thumbs-up tap should mark photo 2 kept")
        accept.tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(thumb2.value as? String, "kept",
                       "Photo 2's mark must survive the second thumbs-up tap — if the pager had NOT advanced, that tap would have re-hit photo 2 and toggled it back to unsorted")
        XCTAssertEqual(thumb3.value as? String, "kept",
                       "The second thumbs-up tap (no re-paging) should have landed on photo 3, proving thumbs-up advances the pager too, not just trash")
        capture("52-compare-autoadvance-thumbsup", delay: 0.3)

        // MARK: Un-marking does NOT advance. Page back to photo 1 (still
        // "pending" from the trash step above), toggle it off, then
        // immediately re-mark it with no paging in between. If un-marking
        // had (incorrectly) advanced the pager, this second tap would have
        // landed on photo 2 instead — flipping ITS mark from kept to
        // pending, since a reject tap on an already-accepted photo clears
        // the accept and inserts a fresh reject (see CompareViewModel.reject).
        // Seeing photo 1 correctly re-marked AND photo 2 still untouched
        // (still "kept") together prove the un-mark tap left the pager
        // exactly where it was.
        thumb1.tap()
        Thread.sleep(forTimeInterval: 0.5)
        reject.tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(thumb1.value as? String, "unsorted", "Second trash tap on the same photo should toggle its mark back off")
        reject.tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(thumb1.value as? String, "pending",
                       "This tap must have landed on photo 1 again — proving the un-mark tap just above did not advance the pager")
        XCTAssertEqual(thumb2.value as? String, "kept",
                       "Photo 2 must be untouched by any of this — if un-marking HAD advanced the pager, this tap would have landed there instead and flipped it to pending")
        capture("53-compare-autoadvance-unmark-stays", delay: 0.3)

        // MARK: The last card does not advance past itself or wrap. Page to
        // photo 3 (the group's final member, already "kept" from the
        // thumbs-up step) and mark it twice more, exactly like the
        // auto-advance proof above — except this time there is no next
        // card to land on. Photo 0's mark (still "pending", untouched since
        // the very first step) serves as a wraparound canary: if the pager
        // had incorrectly wrapped back to photo 0 instead of staying put,
        // one of these taps would have toggled IT instead, and Compare
        // dismissing entirely (a group resolving only happens via the
        // explicit confirm button, never a mark tap) would be an even
        // louder signal of the same bug.
        thumb3.tap()
        Thread.sleep(forTimeInterval: 0.5)
        accept.tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(thumb3.value as? String, "unsorted", "Toggling photo 3's existing mark off should still work on the last card")
        accept.tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(thumb3.value as? String, "kept", "Re-marking photo 3 should land on photo 3 again, not wrap to photo 0")
        XCTAssertEqual(thumb0.value as? String, "pending", "Photo 0's mark from the first step must be untouched — a wraparound bug would have toggled it here")
        XCTAssertTrue(app.staticTexts["Compare"].exists, "Compare must still be open — marking the last card must never dismiss it (only the confirm button resolves a group)")
        capture("54-compare-autoadvance-last-card-no-wrap", delay: 0.3)

        // MARK: The heart/favorite button does not advance. Page to photo 2
        // (still "kept" from the thumbs-up step), tap favorite, then prove
        // the pager is still on photo 2 by toggling ITS accept mark off —
        // if favorite had (incorrectly) advanced the pager, this tap would
        // instead land on photo 3 and ADD a mark there (photo 3 is already
        // "kept", so a real toggle-off is only observed if the tap truly
        // landed back on photo 2).
        thumb2.tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(favorite.waitForExistence(timeout: 5), "Favorite button should exist on the card")
        favorite.tap()
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertEqual(thumb2.value as? String, "kept", "Favoriting must not change the accept/reject mark")
        accept.tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(thumb2.value as? String, "unsorted",
                       "This tap must have toggled photo 2's OWN mark off — proving favorite did not advance the pager away from it")
        capture("55-compare-autoadvance-favorite-no-advance", delay: 0.3)
    }

    /// Regression test for the accept-only confirm: thumbs-up ONE photo,
    /// confirm, and every other (unmarked) member must be cued for delete.
    /// The 2026-09-04 multi-select rewrite (b88e7ab) made unmarked members
    /// always stay unsorted, so this core gesture silently deleted nothing
    /// and left the duplicates in the deck. Counterpart to test42, which
    /// proves unmarked members DO stay unsorted once any photo is trashed.
    func test46CompareAcceptOnlyConfirmCuesEveryUnmarkedPhoto() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-sort-state"])
        openMayDeck()
        let baseline = pendingCount()
        openCompare()

        let confirmButton = acceptFirstComparePhoto()
        capture("56-compare-accept-only", delay: 0.3)
        confirmButton.tap()

        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 10), "Confirming should return to the deck")
        capture("57-deck-after-accept-only-confirm", delay: 0.3)

        let afterConfirm = pendingCount()
        XCTAssertEqual(afterConfirm, baseline + 3,
                       "Accepting 1 of the 4-photo group and confirming should cue the other 3 for delete (baseline \(baseline), observed \(afterConfirm))")

        let thumb0 = app.descendants(matching: .any)["filmstrip.thumb.0"].firstMatch
        XCTAssertTrue(thumb0.waitForExistence(timeout: 5))
        XCTAssertEqual(thumb0.value as? String, "kept", "The accepted photo must be kept, not cued")
        for i in 1...3 {
            let thumb = app.descendants(matching: .any)["filmstrip.thumb.\(i)"].firstMatch
            XCTAssertTrue(thumb.waitForExistence(timeout: 5))
            XCTAssertEqual(thumb.value as? String, "pending", "Unmarked photo \(i) should be cued for delete after an accept-only confirm")
        }
    }

    /// The long-press "Mark as sorted / unsorted" items used to write the
    /// month flag to SwiftData without publishing anything, so the card kept
    /// whatever label it had — "Mark as unsorted" looked like a no-op. Drives
    /// the real menu both ways and asserts the card's label flips each time.
    func test47MonthContextMenuSortToggleRoundTrips() throws {
        let seededMonth = openMyLifeGrid()
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertTrue(waitForElementByScrolling(seededMonth, initialTimeout: 10),
                      "Month card should be reachable")
        XCTAssertTrue(seededMonth.label.contains("remaining"),
                      "Fresh seed month should start unsorted, got label: \(seededMonth.label)")

        func toggle(_ buttonID: String, expect fragment: String) {
            seededMonth.press(forDuration: 1.2)
            let button = app.buttons[buttonID]
            XCTAssertTrue(button.waitForExistence(timeout: 5), "\(buttonID) should appear in the context menu")
            button.tap()
            let flipped = NSPredicate(format: "label CONTAINS %@", fragment)
            let result = XCTWaiter.wait(for: [expectation(for: flipped, evaluatedWith: seededMonth)], timeout: 5)
            XCTAssertEqual(result, .completed,
                           "After \(buttonID) the card label should contain '\(fragment)', got: \(seededMonth.label)")
        }

        toggle("month.markSorted", expect: "Sorted")
        capture("47a-month-marked-sorted")
        toggle("month.markUnsorted", expect: "remaining")
        capture("47b-month-marked-unsorted")
    }

    /// Regression for the OTHER way a month reads "Sorted": once every
    /// individual asset has been swiped through (state != .unsorted),
    /// remainingCount hits 0 on its own and isSorted goes true regardless of
    /// the manual flag — so "Mark as unsorted" (which only cleared the flag)
    /// looked like a no-op. test47 never exercises this path because it
    /// marks sorted on a FRESH month, where remainingCount was already the
    /// true 0/N. This swipes every real asset in May's 5-photo month (burst
    /// cluster A's 4 + the 5/18 standalone) via the actual per-card gesture,
    /// confirms the card reads "Sorted" from that alone, then confirms
    /// "Mark as unsorted" actually reopens it.
    func test48MonthUnsortAfterFullSwipeReopensMonth() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-sort-state"])
        let deckCard = openMayDeck()

        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Position label should appear")
        let total = totalCount(fromPosition: position.label)
        XCTAssertEqual(total, 5, "May 2025 should seed 5 photos (burst cluster A's 4 + the 5/18 standalone)")

        // Swipe right (keep) through every card: keeping, not X-ing, means
        // nothing ends up pending-delete, so exiting the deck afterwards is
        // a plain dismiss with no PhotoKit commit/confirm dialog in the way.
        for _ in 0..<total {
            deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
                .press(forDuration: 0.1,
                       thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)),
                       withVelocity: .default,
                       thenHoldForDuration: 0.1)
            Thread.sleep(forTimeInterval: 1.0)
        }
        capture("48a-deck-all-kept")

        XCTAssertFalse(app.staticTexts["deck.pendingCount"].exists,
                       "Keeping every card should leave nothing pending-delete")
        app.buttons["deck.commit"].tap()

        let seededMonth = app.descendants(matching: .any)["monthCard.2025-05"].firstMatch
        XCTAssertTrue(waitForElementByScrolling(seededMonth, initialTimeout: 15),
                      "Should be back at the My Life grid with the seeded month visible")
        let sorted = NSPredicate(format: "label CONTAINS %@", "Sorted")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: sorted, evaluatedWith: seededMonth)], timeout: 5), .completed,
                       "Every asset addressed should read the card as Sorted even with no manual flag set, got: \(seededMonth.label)")
        capture("48b-month-sorted-via-full-swipe")

        // This is the actual bug: with remainingCount permanently 0, the old
        // setMonthManuallySorted(false, ...) only cleared a flag that was
        // never true, so the card stayed "Sorted" forever.
        seededMonth.press(forDuration: 1.2)
        let unsortButton = app.buttons["month.markUnsorted"]
        XCTAssertTrue(unsortButton.waitForExistence(timeout: 5), "month.markUnsorted should appear in the context menu")
        unsortButton.tap()
        let remaining = NSPredicate(format: "label CONTAINS %@", "remaining")
        let result = XCTWaiter.wait(for: [expectation(for: remaining, evaluatedWith: seededMonth)], timeout: 5)
        XCTAssertEqual(result, .completed,
                       "Mark as unsorted should reopen the month (label containing 'remaining'), got: \(seededMonth.label)")
        capture("48c-month-unsorted-after-full-swipe")
    }

    /// The "Clean up Google" review screen (Option A of the reconcile
    /// feature): long-presses a month card, taps "Clean up Google", and
    /// checks the unified keep/delete grid + the confirm counts. Launches with
    /// `--reconcile-seed` so the review screen renders canned candidates
    /// (3 matched, 2 Google-only, 1 phone-only) with no mirror server.
    func test49ReconcileReview() throws {
        relaunch(withExtraArguments: ["--reconcile-seed"])
        let seededMonth = openMyLifeGrid()
        Thread.sleep(forTimeInterval: 1.0)

        seededMonth.press(forDuration: 1.2)
        let cleanUpButton = app.buttons["month.cleanUpGoogle"]
        XCTAssertTrue(cleanUpButton.waitForExistence(timeout: 5),
                      "Clean up Google should appear in the month context menu")
        cleanUpButton.tap()

        // The seeded path skips both network calls, so the unified grid
        // (3 on phone + Google with 1 duplicate copy, 2 Google-only, 1
        // phone-only) appears promptly.
        let summary = app.descendants(matching: .any)["reconcile.summary"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 15), "Unified grid summary should appear")

        capture("reconcile-review")

        // Everything starts kept, so nothing is marked and confirm is disabled.
        let confirmButton = app.buttons["reconcile.confirmButton"]
        XCTAssertTrue(confirmButton.waitForExistence(timeout: 5), "Confirm button should appear")
        XCTAssertFalse(confirmButton.isEnabled, "Confirm must be disabled while everything is kept")
        XCTAssertTrue(confirmButton.label.contains("Nothing marked for deletion"),
                      "Got: \(confirmButton.label)")

        // Header counts phone photos, not Google copies: 3 matched phone
        // photos, one of which has a duplicate Google copy.
        XCTAssertTrue(summary.label.contains("3 on phone + Google"), "Got: \(summary.label)")
        XCTAssertTrue(summary.label.contains("1 duplicate in Google"), "Got: \(summary.label)")

        // Unselect only the duplicate Google copy of IMG_1: its phone photo is
        // still kept (by seed-both-1), so only the extra Google copy goes.
        // Live bug 2026-10-02: this read "Delete 0 from phone, 0 from Google".
        app.buttons["reconcile.item.seed-both-dup"].tap()
        XCTAssertTrue(confirmButton.label.contains("Delete 0 from phone, 1 from Google"),
                      "A duplicate Google copy must be deletable, got: \(confirmButton.label)")

        // Now unselect IMG_1's other copy too (so the phone photo goes) and one
        // Google-only photo.
        app.buttons["reconcile.item.seed-both-1"].tap()
        app.buttons["reconcile.item.seed-google-1"].tap()
        XCTAssertTrue(confirmButton.label.contains("Delete 1 from phone, 3 from Google"),
                      "Confirm should count 1 phone + 3 Google deletions, got: \(confirmButton.label)")
    }

    /// The "Uploaded" screen: library photos already uploaded to the desktop,
    /// all selected for deletion. Launches with `--superapp-seed` so records
    /// come from the seeded library (real matcher runs) with no server.
    func testSuperappUploadedScreen() throws {
        relaunch(withExtraArguments: ["--superapp-seed"])
        _ = openMyLifeGrid()
        goToUtilities()

        let row = app.descendants(matching: .any)["utilities.uploaded"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Utilities should list the Uploaded row")
        capture("superapp-utilities-row")
        row.tap()

        let delete = app.buttons["superapp.deleteButton"]
        XCTAssertTrue(delete.waitForExistence(timeout: 20), "Uploaded screen should show the delete button")
        XCTAssertTrue(delete.label.hasPrefix("Delete "), "Got: \(delete.label)")
        let all = delete.label
        capture("superapp-uploaded-all-selected")

        let first = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'superapp.item.'")).firstMatch
        XCTAssertTrue(first.exists, "at least one matched tile")
        first.tap()
        XCTAssertNotEqual(delete.label, all, "tapping a tile must change the delete count")
        capture("superapp-uploaded-one-kept")
    }

    /// Screenshots smart collection: "All" | "Uploaded N" segment. Seed mode
    /// treats every seeded asset as a screenshot so the Uploaded segment has tiles.
    func testScreenshotsUploadedSegment() throws {
        relaunch(withExtraArguments: ["--superapp-seed"])
        _ = openMyLifeGrid()
        goToUtilities()

        let tile = app.descendants(matching: .any)["smartCollection.tile.screenshots"].firstMatch
        XCTAssertTrue(tile.waitForExistence(timeout: 10), "Utilities should list the Screenshots tile")
        tile.tap()

        let segment = app.segmentedControls["smartCollection.segment"]
        XCTAssertTrue(segment.waitForExistence(timeout: 10), "Screenshots should show the All | Uploaded segment")
        let uploaded = segment.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Uploaded '")).firstMatch
        XCTAssertTrue(uploaded.waitForExistence(timeout: 20), "Uploaded segment should show a count")
        capture("screenshots-segment-all")
        uploaded.tap()

        let delete = app.buttons["superapp.deleteButton"]
        XCTAssertTrue(delete.waitForExistence(timeout: 20), "Uploaded segment should show the delete button")
        XCTAssertTrue(delete.label.hasPrefix("Delete "), "Got: \(delete.label)")
        capture("screenshots-segment-uploaded")
    }

    /// Screenshots "All" grid mode: every screenshot starts marked for
    /// deletion, tapping one keeps it, and the keep survives closing the view.
    func testScreenshotsAllGrid() throws {
        relaunch(withExtraArguments: ["--superapp-seed"])
        _ = openMyLifeGrid()
        goToUtilities()

        let tile = app.descendants(matching: .any)["smartCollection.tile.screenshots"].firstMatch
        XCTAssertTrue(tile.waitForExistence(timeout: 10), "Utilities should list the Screenshots tile")
        tile.tap()

        let toggle = app.buttons["smartCollection.gridToggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), "Screenshots should show the grid toggle")
        toggle.tap()

        let delete = app.buttons["superapp.deleteButton"]
        XCTAssertTrue(delete.waitForExistence(timeout: 20), "Grid mode should show the delete button")
        let items = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'superapp.item.'"))
        XCTAssertTrue(items.firstMatch.waitForExistence(timeout: 20), "Grid mode should list tiles")
        // Un-keep anything a previous run on this simulator left kept.
        let keptBefore = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'superapp.item.' AND label == 'keep'"))
        while keptBefore.count > 0 { keptBefore.firstMatch.tap() }
        let allLabel = delete.label
        capture("screenshots-grid-all-delete")

        items.element(boundBy: 1).tap()
        capture("screenshots-grid-one-kept")
        XCTAssertNotEqual(delete.label, allLabel, "Keeping a tile should lower the delete count")
        let oneKeptLabel = delete.label

        app.buttons["smartCollection.dismiss"].tap()
        XCTAssertTrue(tile.waitForExistence(timeout: 10))
        tile.tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        toggle.tap()
        XCTAssertTrue(delete.waitForExistence(timeout: 20))
        capture("screenshots-grid-reopened")
        XCTAssertEqual(delete.label, oneKeptLabel, "The kept tile should still be kept after reopening")
    }

    /// Screenshots grid bulk selection: Keep all zeroes the delete count,
    /// Delete all restores it.
    func testScreenshotsKeepAllDeleteAll() throws {
        relaunch(withExtraArguments: ["--superapp-seed"])
        _ = openMyLifeGrid()
        goToUtilities()
        let tile = app.descendants(matching: .any)["smartCollection.tile.screenshots"].firstMatch
        XCTAssertTrue(tile.waitForExistence(timeout: 10))
        tile.tap()
        let toggle = app.buttons["smartCollection.gridToggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        toggle.tap()
        let delete = app.buttons["superapp.deleteButton"]
        XCTAssertTrue(delete.waitForExistence(timeout: 20))
        app.buttons["superapp.keepAll"].tap()
        XCTAssertFalse(delete.isEnabled, "Keep all leaves nothing to delete")
        capture("screenshots-grid-keep-all")
        app.buttons["superapp.deleteAll"].tap()
        XCTAssertTrue(delete.isEnabled, "Delete all marks every tile for deletion")
        capture("screenshots-grid-delete-all")
    }

    /// Regression test for the March 2026 bug report: a scan still in
    /// progress (server status "scanning") must render the scanning state,
    /// never the empty/"everything matches" loaded state. Launches with
    /// `--reconcile-seed-scanning`, whose canned provider always reports
    /// "scanning" with 7 found-so-far and empty sections -- the exact shape
    /// the old load() would have misread as "0 candidates, done".
    func test50ReconcileScanning() throws {
        relaunch(withExtraArguments: ["--reconcile-seed-scanning"])
        let seededMonth = openMyLifeGrid()
        Thread.sleep(forTimeInterval: 1.0)

        seededMonth.press(forDuration: 1.2)
        let cleanUpButton = app.buttons["month.cleanUpGoogle"]
        XCTAssertTrue(cleanUpButton.waitForExistence(timeout: 5),
                      "Clean up Google should appear in the month context menu")
        cleanUpButton.tap()

        let scanningView = app.descendants(matching: .any)["reconcile.scanning"].firstMatch
        XCTAssertTrue(scanningView.waitForExistence(timeout: 15),
                      "Scanning state should appear while status is still \"scanning\"")

        capture("reconcile-scanning")

        // The bug: the old code rendered whatever the first response held
        // even while scanning, so the (still-empty) candidate grid appeared
        // as if the scan had finished with nothing to review.
        let summary = app.descendants(matching: .any)["reconcile.summary"].firstMatch
        XCTAssertFalse(summary.exists,
                       "Must not render the loaded candidate grid while status is still \"scanning\"")
        XCTAssertFalse(app.buttons["reconcile.confirmButton"].exists,
                       "Must not render the confirm bar while status is still \"scanning\"")
    }

    /// Parses the trim bar's "m:ss.t" kept-length label into seconds.
    private func trimLengthSeconds(_ label: String) -> Double {
        let parts = label.split(separator: ":")
        guard parts.count == 2, let minutes = Double(parts[0]), let seconds = Double(parts[1]) else {
            XCTFail("Unparseable trim length label: \(label)")
            return -1
        }
        return minutes * 60 + seconds
    }

    /// Video trim: shortening a 2.0s clip must be written to PhotoKit (a
    /// content edit on the asset) AND the deck's player must reload the
    /// edited version -- proven by re-opening trim mode afterwards and
    /// seeing the shorter clip length as the new "full" length.
    func test51DeckVideoTrimSavesShorterClip() throws {
        // Holds the background save 6s so "the bar closed at once" can't be
        // satisfied by a fast blocking save (the simulator's takes <1s).
        relaunch(withExtraArguments: ["--slow-trim-save"])
        openMyLifeGrid()
        let marchMonth = app.descendants(matching: .any)["monthCard.2026-03"].firstMatch
        XCTAssertTrue(waitForElementByScrolling(marchMonth, initialTimeout: 30),
                      "Seeded month 2026-03 (photo + two videos) should appear in the grid")
        marchMonth.tap()
        XCTAssertTrue(app.descendants(matching: .any)["deck.card"].firstMatch.waitForExistence(timeout: 20))

        // Jump to a video card via the filmstrip (no swiping: that persists
        // sort state across tests). Only video cards show the scissors.
        let trimButton = app.buttons["deck.trim"]
        var onVideo = false
        for index in 0..<3 {
            let thumb = app.descendants(matching: .any)["filmstrip.thumb.\(index)"].firstMatch
            guard thumb.waitForExistence(timeout: 10) else { continue }
            thumb.tap()
            if trimButton.waitForExistence(timeout: 4) { onVideo = true; break }
        }
        XCTAssertTrue(onVideo, "One of March's cards is a video and should show the trim button")

        trimButton.tap()
        let lengthLabel = app.staticTexts["trim.length"]
        XCTAssertTrue(lengthLabel.waitForExistence(timeout: 10), "Trim bar should open")
        // duration arrives asynchronously; wait for the full clip length.
        let fullPredicate = NSPredicate(format: "label == %@", "0:02.0")
        expectation(for: fullPredicate, evaluatedWith: lengthLabel)
        waitForExpectations(timeout: 15)
        capture("51-video-trim-open")

        let endHandle = app.descendants(matching: .any)["trim.endHandle"].firstMatch
        XCTAssertTrue(endHandle.exists)
        endHandle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.2,
                   thenDragTo: endHandle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                       .withOffset(CGVector(dx: -150, dy: 0)),
                   withVelocity: .slow,
                   thenHoldForDuration: 0.3)
        let swept = trimLengthSeconds(lengthLabel.label)
        XCTAssertLessThan(swept, 1.9, "Dragging the end handle left must shorten the kept length, got \(lengthLabel.label)")
        XCTAssertGreaterThan(swept, 0.4)
        capture("51-video-trim-dragged")

        // Resting on a handle zooms the strip (2s clip -> 1s window, 2x), so
        // the same finger travel moves the handle about half as far. 80pt on
        // the ~320pt track is ~0.5s unzoomed, ~0.25s zoomed. The 0.8s press
        // clears the 0.35s hold delay before the drag starts.
        endHandle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.8,
                   thenDragTo: endHandle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                       .withOffset(CGVector(dx: 80, dy: 0)),
                   withVelocity: .slow,
                   thenHoldForDuration: 0.3)
        let shortened = trimLengthSeconds(lengthLabel.label)
        let zoomedMove = shortened - swept
        XCTAssertGreaterThan(zoomedMove, 0.1, "held drag right must still lengthen the clip; \(swept) -> \(shortened)")
        XCTAssertLessThan(zoomedMove, 0.4, "held drag must move at the zoomed (finer) rate; \(swept) -> \(shortened)")
        capture("51-video-trim-zoomed-drag")

        // Tapping the strip between the handles seeks; it must not move a handle.
        let strip = app.descendants(matching: .any)["trim.strip"].firstMatch
        XCTAssertTrue(strip.exists, "Trim strip should be tappable")
        strip.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap()
        strip.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(trimLengthSeconds(lengthLabel.label), shortened, accuracy: 0.05,
                       "Tapping the strip must seek, not trim; got \(lengthLabel.label)")

        app.buttons["trim.save"].tap()

        // Optimistic save: the bar closes at once, BEFORE iOS's modify
        // prompt is even answered, onto the "Saving trim" row. The old
        // blocking save kept the bar open on a spinner until the edit
        // committed, so this fails against it.
        let pendingRow = app.descendants(matching: .any)["deck.trimPending"].firstMatch
        XCTAssertTrue(pendingRow.waitForExistence(timeout: 2),
                      "Save must close the trim bar immediately onto the saving row, before the Photos edit commits")
        XCTAssertFalse(lengthLabel.exists, "Trim bar must be closed while the save runs")
        capture("51-video-trim-closed-optimistically")

        // iOS asks "Allow Picnic to modify this video?"
        if let alert = firstSystemAlert(timeout: 20) {
            let names = alert.buttons.allElementsBoundByIndex.map { $0.label }
            let note = XCTAttachment(string: "Alert buttons: \(names)")
            note.lifetime = .keepAlways
            add(note)
            let modify = alert.buttons["Modify"]
            if modify.exists { modify.tap() } else {
                XCTFail("No Modify button in system alert; buttons: \(names)")
            }
        }

        // The saving row holds until the edited asset is reloaded into the
        // player, then the action row (scissors) comes back.
        expectation(for: NSPredicate(format: "exists == true AND isEnabled == true"), evaluatedWith: trimButton)
        waitForExpectations(timeout: 60)
        XCTAssertFalse(pendingRow.exists, "Saving row must go once the save finishes")

        trimButton.tap()
        XCTAssertTrue(lengthLabel.waitForExistence(timeout: 10))
        // Player reloads asynchronously; the label first shows 0:00.0 then the new duration.
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline && abs(trimLengthSeconds(lengthLabel.label) - shortened) > 0.1 {
            Thread.sleep(forTimeInterval: 0.5)
        }
        let reopened = trimLengthSeconds(lengthLabel.label)
        capture("51-video-trim-reopened")
        XCTAssertEqual(reopened, shortened, accuracy: 0.1,
                       "After saving, the edited (shorter) clip should be the new full length; got \(lengthLabel.label)")
    }
    /// Skip on the "Saving trim" row moves to the next card while the save
    /// keeps running; going back to the skipped video later shows it trimmed.
    func test56DeckTrimSkipMovesOnAndSaveFinishes() throws {
        relaunch(withExtraArguments: ["--slow-trim-save", "--reset-hide-sorted"])
        openMyLifeGrid()
        let marchMonth = app.descendants(matching: .any)["monthCard.2026-03"].firstMatch
        XCTAssertTrue(waitForElementByScrolling(marchMonth, initialTimeout: 30),
                      "Seeded month 2026-03 (photo + two videos) should appear in the grid")
        marchMonth.tap()
        XCTAssertTrue(app.descendants(matching: .any)["deck.card"].firstMatch.waitForExistence(timeout: 20))

        let trimButton = app.buttons["deck.trim"]
        var videoIndex: Int?
        for index in 0..<3 {
            let thumb = app.descendants(matching: .any)["filmstrip.thumb.\(index)"].firstMatch
            guard thumb.waitForExistence(timeout: 10) else { continue }
            thumb.tap()
            if trimButton.waitForExistence(timeout: 4) { videoIndex = index; break }
        }
        let index = try XCTUnwrap(videoIndex, "One of March's first cards is a video")
        let position = app.staticTexts["deck.position"]
        XCTAssertTrue(position.waitForExistence(timeout: 5))
        // Filmstrip thumb order is not deck position order, so read it.
        let parts = position.label.components(separatedBy: " OF ")
        let current = try XCTUnwrap(Int(parts.first ?? ""), "Unparseable position \(position.label)")
        let total = parts.last ?? ""

        trimButton.tap()
        let lengthLabel = app.staticTexts["trim.length"]
        XCTAssertTrue(lengthLabel.waitForExistence(timeout: 10), "Trim bar should open")
        expectation(for: NSPredicate(format: "label != %@", "0:00.0"), evaluatedWith: lengthLabel)
        waitForExpectations(timeout: 15)
        let full = trimLengthSeconds(lengthLabel.label)
        let endHandle = app.descendants(matching: .any)["trim.endHandle"].firstMatch
        endHandle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.2,
                   thenDragTo: endHandle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                       .withOffset(CGVector(dx: -150, dy: 0)),
                   withVelocity: .slow,
                   thenHoldForDuration: 0.3)
        let kept = trimLengthSeconds(lengthLabel.label)
        XCTAssertLessThan(kept, full - 0.2, "Dragging the end handle left must shorten the clip")
        app.buttons["trim.save"].tap()

        let pendingRow = app.descendants(matching: .any)["deck.trimPending"].firstMatch
        XCTAssertTrue(pendingRow.waitForExistence(timeout: 2), "Save must show the saving row")
        XCTAssertTrue(app.staticTexts["Saving trim…"].exists)
        capture("56-trim-saving-row")
        let skip = app.buttons["deck.trimSkip"]
        XCTAssertTrue(skip.exists, "Saving row must offer Skip")
        skip.tap()

        // Moved on without sorting: same deck size, next position, no saving row.
        expectation(for: NSPredicate(format: "label == %@", "\(current + 1) OF \(total)"), evaluatedWith: position)
        waitForExpectations(timeout: 5)
        XCTAssertFalse(pendingRow.exists, "The next card has no save running")
        XCTAssertTrue(app.buttons["deck.undo"].exists && !app.buttons["deck.undo"].isEnabled,
                      "Skip is not a decision, so there is nothing to undo")
        capture("56-trim-skipped")

        // The save keeps running after Skip: iOS still asks to modify.
        if let alert = firstSystemAlert(timeout: 20) {
            let modify = alert.buttons["Modify"]
            if modify.exists { modify.tap() } else {
                XCTFail("No Modify button in system alert; buttons: \(alert.buttons.allElementsBoundByIndex.map { $0.label })")
            }
        }

        // Back on the skipped video, once the save is done it plays the trimmed clip.
        app.descendants(matching: .any)["filmstrip.thumb.\(index)"].firstMatch.tap()
        expectation(for: NSPredicate(format: "exists == true AND isEnabled == true"), evaluatedWith: trimButton)
        waitForExpectations(timeout: 60)
        trimButton.tap()
        XCTAssertTrue(lengthLabel.waitForExistence(timeout: 10))
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline && abs(trimLengthSeconds(lengthLabel.label) - kept) > 0.1 {
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertEqual(trimLengthSeconds(lengthLabel.label), kept, accuracy: 0.1,
                       "The skipped video must come back trimmed; got \(lengthLabel.label)")
    }

    /// "600 × 800" → (600, 800).
    private func cropSize(_ label: String) -> (w: Int, h: Int) {
        let parts = label.components(separatedBy: " × ").compactMap { Int($0) }
        return parts.count == 2 ? (parts[0], parts[1]) : (-1, -1)
    }

    /// Opens March's deck, jumps via the filmstrip to the first photo
    /// (`video: false`, no scissors) or video (scissors shown) card, crops it
    /// by dragging the bottom-right handle up-left, saves, accepts iOS's
    /// modify prompt, then reopens the editor: its size readout comes from a
    /// fresh PHAsset fetch, so it only shows the cropped size if the edit
    /// really reached the Photos library (not merely the UI).
    private func runDeckCrop(video: Bool, prefix: String) {
        // Known hideSorted state (off): the kept card stays in the filmstrip,
        // so the test can navigate back to it.
        relaunch(withExtraArguments: ["--reset-hide-sorted"])
        openMyLifeGrid()
        let marchMonth = app.descendants(matching: .any)["monthCard.2026-03"].firstMatch
        XCTAssertTrue(waitForElementByScrolling(marchMonth, initialTimeout: 30),
                      "Seeded month 2026-03 (photo + two videos) should appear in the grid")
        marchMonth.tap()
        XCTAssertTrue(app.descendants(matching: .any)["deck.card"].firstMatch.waitForExistence(timeout: 20))

        let cropButton = app.buttons["deck.crop"]
        let trimButton = app.buttons["deck.trim"]
        var found = false
        for index in 0..<4 {
            let thumb = app.descendants(matching: .any)["filmstrip.thumb.\(index)"].firstMatch
            guard thumb.waitForExistence(timeout: 10) else { continue }
            thumb.tap()
            guard cropButton.waitForExistence(timeout: 4) else { continue }
            // The trim button only exists on video cards.
            if trimButton.waitForExistence(timeout: 2) == video { found = true; break }
        }
        XCTAssertTrue(found, "March should have a \(video ? "video" : "photo") card with the crop button")
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: cropButton)
        waitForExpectations(timeout: 20)
        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10))
        let startPosition = numerator(fromPosition: position.label)
        let total = totalCount(fromPosition: position.label)
        XCTAssertGreaterThan(startPosition, 0)

        cropButton.tap()
        let sizeLabel = app.staticTexts["crop.size"]
        XCTAssertTrue(sizeLabel.waitForExistence(timeout: 10), "Crop editor should open")
        let full = cropSize(sizeLabel.label)
        XCTAssertGreaterThan(full.w, 0, "Size readout should parse, got \(sizeLabel.label)")
        XCTAssertFalse(app.buttons["crop.preview"].isEnabled, "Preview must be disabled before any crop")
        capture("\(prefix)-crop-open")

        let handle = app.descendants(matching: .any)["crop.handle.bottomRight"].firstMatch
        XCTAssertTrue(handle.exists)
        let center = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.2, thenDragTo: center.withOffset(CGVector(dx: -100, dy: -120)),
                     withVelocity: .slow, thenHoldForDuration: 0.3)
        let cropped = cropSize(sizeLabel.label)
        XCTAssertLessThan(cropped.w, full.w, "Dragging the corner left must narrow the crop, got \(sizeLabel.label)")
        XCTAssertLessThan(cropped.h, full.h, "Dragging the corner up must shorten the crop, got \(sizeLabel.label)")
        XCTAssertGreaterThan(cropped.w, full.w / 4)
        capture("\(prefix)-crop-dragged")

        // Preview shows the cropped result alone; Back returns to the editor
        // with the box untouched.
        let croppedLabel = sizeLabel.label
        let previewButton = app.buttons["crop.preview"]
        XCTAssertTrue(previewButton.isEnabled, "Preview must be enabled once cropped")
        previewButton.tap()
        XCTAssertTrue(app.descendants(matching: .any)["crop.previewImage"].firstMatch.waitForExistence(timeout: 5),
                      "Preview should show the cropped image")
        XCTAssertEqual(sizeLabel.label, croppedLabel, "Preview must keep the crop size readout")
        XCTAssertFalse(handle.exists, "The editor handles must be gone while previewing")
        capture("\(prefix)-crop-preview")
        app.buttons["crop.back"].tap()
        XCTAssertTrue(handle.waitForExistence(timeout: 5), "Back must return to the editor")
        XCTAssertEqual(sizeLabel.label, croppedLabel, "Back must leave the crop box unchanged")
        XCTAssertTrue(previewButton.isEnabled)
        previewButton.tap()
        XCTAssertTrue(app.buttons["crop.save"].waitForExistence(timeout: 5))

        app.buttons["crop.save"].tap()
        // Optimistic: the editor closes before the Photos edit commits, and
        // the card is kept (swiped right) so the deck moves on.
        XCTAssertTrue(cropButton.waitForExistence(timeout: 3), "Save must close the crop editor immediately")
        XCTAssertFalse(sizeLabel.exists, "Save must close the crop editor")
        let advanceDeadline = Date().addingTimeInterval(5)
        while Date() < advanceDeadline && numerator(fromPosition: position.label) == startPosition {
            Thread.sleep(forTimeInterval: 0.25)
        }
        let expectedAfterKeep = startPosition < total ? startPosition + 1 : startPosition
        XCTAssertEqual(numerator(fromPosition: position.label), expectedAfterKeep,
                       "Save must auto-keep the card and advance the deck (was \(startPosition) of \(total))")
        capture("\(prefix)-crop-kept")

        func tapModifyAlert(_ what: String) {
            guard let alert = firstSystemAlert(timeout: 30) else { return }
            let names = alert.buttons.allElementsBoundByIndex.map { $0.label }
            let note = XCTAttachment(string: "\(what) alert buttons: \(names)")
            note.lifetime = .keepAlways
            add(note)
            if let yes = ["Modify", "Revert", "Allow", "OK"].map({ alert.buttons[$0] }).first(where: { $0.exists }) {
                yes.tap()
            } else {
                XCTFail("No affirmative button in \(what) system alert; buttons: \(names)")
            }
        }
        tapModifyAlert("crop")

        // Back to the cropped card. hideSorted is reset off above, so the
        // kept card is still in the filmstrip at its old index.
        // CI showed a filmstrip tap on thumb N selecting card N+1 (position
        // label one higher than the tapped index; the AX frames, which the
        // tap aims at, are known to drift from the drawn thumbs). Whichever
        // thumb lands on the cropped card is found by trying the neighbours
        // and checking the position label, the one thing that is reliable.
        for i in [startPosition - 1, startPosition - 2, startPosition, startPosition - 3] where i >= 0 && i < total {
            if numerator(fromPosition: position.label) == startPosition { break }
            app.descendants(matching: .any)["filmstrip.thumb.\(i)"].firstMatch.tap()
            Thread.sleep(forTimeInterval: 1.5)
            let note = XCTAttachment(string: "tapped filmstrip.thumb.\(i) -> \(position.label)")
            note.lifetime = .keepAlways
            add(note)
        }
        XCTAssertEqual(numerator(fromPosition: position.label), startPosition, "Filmstrip tap should select the cropped card")
        // Re-enabled once the background save finished (a video re-encode can take a while).
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: cropButton)
        waitForExpectations(timeout: 90)

        // The card itself must switch to the cropped picture. Compared by
        // aspect ratio: the card image is a screen-size rendition.
        let imageSize = app.staticTexts["deck.imageSize"]
        func cardAspect() -> Double {
            let parts = imageSize.label.split(separator: "x").compactMap { Double($0) }
            return parts.count == 2 && parts[1] > 0 ? parts[0] / parts[1] : -1
        }
        func waitForCardAspect(_ want: Double) {
            let deadline = Date().addingTimeInterval(15)
            while Date() < deadline && abs(cardAspect() - want) > want * 0.03 {
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        let wantAspect = Double(cropped.w) / Double(cropped.h)
        waitForCardAspect(wantAspect)
        capture("\(prefix)-crop-saved")
        XCTAssertEqual(cardAspect(), wantAspect, accuracy: wantAspect * 0.03,
                       "The deck card should show the cropped image; card image is \(imageSize.label), crop was \(cropped)")

        cropButton.tap()
        XCTAssertTrue(sizeLabel.waitForExistence(timeout: 10))
        let reopened = cropSize(sizeLabel.label)
        capture("\(prefix)-crop-reopened")
        // The readout comes from a fresh PHAsset fetch: the Photos library
        // really holds the cropped asset. +-2px: the readout rounds, the
        // encoder floors (and evens, for video).
        XCTAssertEqual(Double(reopened.w), Double(cropped.w), accuracy: 2,
                       "After saving, the cropped size should be the asset's new full size; got \(sizeLabel.label), expected ~\(cropped)")
        XCTAssertEqual(Double(reopened.h), Double(cropped.h), accuracy: 2,
                       "After saving, the cropped size should be the asset's new full size; got \(sizeLabel.label), expected ~\(cropped)")
        app.buttons["crop.cancel"].tap()

        // Undo: the keep is reversed AND the crop is reverted in Photos.
        app.buttons["deck.undo"].tap()
        tapModifyAlert("undo")
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: cropButton)
        waitForExpectations(timeout: 90)
        XCTAssertEqual(numerator(fromPosition: position.label), startPosition, "Undo must bring the card back")
        waitForCardAspect(Double(full.w) / Double(full.h))
        capture("\(prefix)-crop-undone")
        XCTAssertEqual(cardAspect(), Double(full.w) / Double(full.h), accuracy: Double(full.w) / Double(full.h) * 0.03,
                       "Undo must restore the uncropped picture on the card; card image is \(imageSize.label), original was \(full)")
        cropButton.tap()
        XCTAssertTrue(sizeLabel.waitForExistence(timeout: 10))
        let restored = cropSize(sizeLabel.label)
        XCTAssertEqual(Double(restored.w), Double(full.w), accuracy: 2,
                       "Undo must revert the crop in Photos; got \(sizeLabel.label), original was \(full)")
        XCTAssertEqual(Double(restored.h), Double(full.h), accuracy: 2,
                       "Undo must revert the crop in Photos; got \(sizeLabel.label), original was \(full)")
        app.buttons["crop.cancel"].tap()
    }

    func test54DeckPhotoCropSavesCroppedImage() throws {
        runDeckCrop(video: false, prefix: "54-photo")
    }

    func test55DeckVideoCropSavesCroppedVideo() throws {
        runDeckCrop(video: true, prefix: "55-video")
    }

    // MARK: - Remote album deck

    /// Drives the remote Google Photos deck against the DEBUG in-memory fixture
    /// (`--seed-remote-album`, ~12 generated cards, no server): open it from
    /// Utilities, swipe right (keep & download), swipe left (skip), screenshot
    /// after each. Asserts only on identifiers and labels, never frames, and
    /// on the server-sourced counter text so a swipe that never reached the
    /// (fixture) server fails here too.
    func testRemoteAlbumDeck() throws {
        relaunch(withExtraArguments: ["--seed-remote-album"])
        _ = openMyLifeGrid()
        goToUtilities()

        let row = app.descendants(matching: .any)["utilities.remoteAlbum"].firstMatch
        // The row sits below the smart-collection tiles; scroll until it is on screen.
        var scrolls = 0
        while !row.isHittable && scrolls < 5 {
            app.swipeUp()
            scrolls += 1
        }
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Utilities should list the remote album row")
        row.tap()

        let banner = app.descendants(matching: .any)["deck.remoteBanner"].firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 15), "remote deck must show its persistent album banner")
        XCTAssertEqual(banner.label, "ALBUM · Oliver!")
        let counter = app.descendants(matching: .any)["deck.remoteCounter"].firstMatch
        XCTAssertTrue(counter.waitForExistence(timeout: 15), "counter appears once the listing loads")
        XCTAssertEqual(counter.label, "0 kept · 12 left", "counter must reflect the server's counts")
        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 15), "remote deck should show a card")
        // The local deck's destructive affordances must be absent.
        XCTAssertFalse(app.staticTexts["deck.pendingCount"].exists, "remote deck must never show a pending-delete badge")
        capture("70-remote-deck-first-card")

        // Keep: drag right.
        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        let afterKeep = NSPredicate(format: "label == %@", "1 kept · 11 left")
        expectation(for: afterKeep, evaluatedWith: counter)
        waitForExpectations(timeout: 10)
        capture("71-remote-deck-after-keep")

        // Skip: drag left.
        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        let afterSkip = NSPredicate(format: "label == %@", "1 kept · 10 left")
        expectation(for: afterSkip, evaluatedWith: counter)
        waitForExpectations(timeout: 10)
        XCTAssertFalse(app.staticTexts["deck.pendingCount"].exists,
                       "a remote skip must not become a pending PhotoKit delete")
        capture("72-remote-deck-after-skip")
        // Filmstrip badges (accessibilityValue, no geometry): the kept photo
        // shows the check, the skipped one the red X. A remote skip is
        // .skipped, and the X used to read .markedForDelete only.
        XCTAssertEqual(app.descendants(matching: .any)["filmstrip.thumb.0"].firstMatch.value as? String, "kept",
                       "the kept remote photo must show the filmstrip check")
        XCTAssertEqual(app.descendants(matching: .any)["filmstrip.thumb.1"].firstMatch.value as? String, "pending",
                       "the skipped remote photo must show the filmstrip X")
    }

    // MARK: Remote album display resolution

    /// Standard deviation (0...255) of the grey levels in the same central
    /// region `centerMeanRGB` reads. A flat-colour thumb is low; the fixture
    /// display image is a black/white checkerboard, so it is near the maximum
    /// (~127). Pixels, not frames: this is "what is really drawn".
    private func centerLuminanceStdDev(_ screenshot: XCUIScreenshot) -> Double {
        guard let cg = screenshot.image.cgImage else {
            XCTFail("screenshot has no CGImage")
            return 0
        }
        let w = Double(cg.width), h = Double(cg.height)
        guard let crop = cg.cropping(to: CGRect(x: w * 0.35, y: h * 0.40, width: w * 0.30, height: h * 0.12)) else {
            XCTFail("crop failed")
            return 0
        }
        let cw = crop.width, ch = crop.height
        var px = [UInt8](repeating: 0, count: cw * ch)
        px.withUnsafeMutableBytes { raw in
            let ctx = CGContext(
                data: raw.baseAddress, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: cw,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            )!
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: cw, height: ch))
        }
        let mean = px.reduce(0.0) { $0 + Double($1) } / Double(px.count)
        let variance = px.reduce(0.0) { $0 + (Double($1) - mean) * (Double($1) - mean) } / Double(px.count)
        return variance.squareRoot()
    }

    /// The remote card must draw the server's card-size rendition, not the
    /// 512px thumb (the user's "photos are really low resolution"). Fixture
    /// item 0 has a 1800x2400 checkerboard display image behind a flat-colour
    /// thumb, so a card that is still the thumb has almost no pixel variance;
    /// one drawn from the display image has the checkerboard's. Fixture item 3
    /// has no display image yet and must keep showing its flat thumb.
    func testRemoteAlbumCardRendersAtDisplayResolution() throws {
        relaunch(withExtraArguments: ["--seed-remote-album", "--reset-sort-state"])
        let deckCard = openRemoteAlbumDeckFromUtilities()
        let counter = app.descendants(matching: .any)["deck.remoteCounter"].firstMatch
        XCTAssertTrue(counter.waitForExistence(timeout: 15))

        // The thumb paints first and the display image swaps in a moment later
        // (low-to-high resolution), so poll rather than read once.
        var sharp = 0.0
        for _ in 0..<30 {
            sharp = centerLuminanceStdDev(app.screenshot())
            if sharp > 100 { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        capture("83-remote-card-display-resolution")
        XCTAssertGreaterThan(sharp, 100, "card 1 must be drawn from the display image (checkerboard), got stddev \(sharp)")

        // Keep three cards to reach fixture item 3, which has no display image.
        for kept in 1...3 {
            deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
                .press(forDuration: 0.1,
                       thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)),
                       withVelocity: .default,
                       thenHoldForDuration: 0.1)
            let reached = NSPredicate(format: "label == %@", "\(kept) kept · \(12 - kept) left")
            expectation(for: reached, evaluatedWith: counter)
            waitForExpectations(timeout: 10)
        }
        Thread.sleep(forTimeInterval: 1.5)  // let any (wrongly) pending swap land before reading
        let flat = centerLuminanceStdDev(app.screenshot())
        capture("84-remote-card-no-display-keeps-thumb")
        XCTAssertLessThan(flat, 60, "a card with no display image must keep its flat thumb, got stddev \(flat)")
    }

    // MARK: Remote album video + resume

    /// Utilities tab -> "Oliver! album" row -> remote deck. Shared by the
    /// remote video and resume tests; testRemoteAlbumDeck keeps its own copy.
    @discardableResult
    private func openRemoteAlbumDeckFromUtilities() -> XCUIElement {
        _ = openMyLifeGrid()
        goToUtilities()
        let row = app.descendants(matching: .any)["utilities.remoteAlbum"].firstMatch
        var scrolls = 0
        while !row.isHittable && scrolls < 5 {
            app.swipeUp()
            scrolls += 1
        }
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Utilities should list the remote album row")
        row.tap()
        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 15), "remote deck should show a card")
        return deckCard
    }

    /// Mean RGB (0...255) of a fixed central region of the screenshot, where
    /// the deck card's picture sits. Pixels, not accessibility frames: this
    /// repo's rule (see check_filmstrip_overlap.py) is that AX frames stop
    /// tracking what is really drawn.
    private func centerMeanRGB(_ screenshot: XCUIScreenshot) -> (r: Double, g: Double, b: Double) {
        guard let cg = screenshot.image.cgImage else {
            XCTFail("screenshot has no CGImage")
            return (0, 0, 0)
        }
        let w = Double(cg.width), h = Double(cg.height)
        guard let crop = cg.cropping(to: CGRect(x: w * 0.35, y: h * 0.40, width: w * 0.30, height: h * 0.12)) else {
            XCTFail("crop failed")
            return (0, 0, 0)
        }
        var px = [UInt8](repeating: 0, count: 4)
        px.withUnsafeMutableBytes { raw in
            let ctx = CGContext(
                data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.interpolationQuality = .high
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return (Double(px[0]), Double(px[1]), Double(px[2]))
    }

    /// The remote deck's first card is a real mp4 (fixture, no server). It must
    /// autoplay: the card's pixels go from the dark still poster to a bright
    /// video frame, and keep changing a second later. The next card is a video
    /// the server has not cached: it must show its still with a visibly
    /// disabled control bar, not a silent no-op play button.
    func testRemoteAlbumVideoPlays() throws {
        relaunch(withExtraArguments: ["--seed-remote-album", "--seed-remote-album-video-first", "--reset-sort-state"])
        let deckCard = openRemoteAlbumDeckFromUtilities()
        XCTAssertTrue(app.descendants(matching: .any)["deck.videoControls"].firstMatch.waitForExistence(timeout: 15),
                      "a remote video card must show the video control bar")

        // Poll until the video frame replaces the poster: the poster is dark
        // (max channel ~140); fixture video frames are fully saturated and
        // bright (a channel at 255, another near 0).
        var frameA: XCUIScreenshot?
        var meanA = (r: 0.0, g: 0.0, b: 0.0)
        for _ in 0..<20 {
            let shot = app.screenshot()
            let m = centerMeanRGB(shot)
            if max(m.r, m.g, m.b) >= 220 && min(m.r, m.g, m.b) <= 60 { frameA = shot; meanA = m; break }
            Thread.sleep(forTimeInterval: 1.0)
        }
        XCTAssertNotNil(frameA, "the remote video never replaced its poster with a playing frame")
        capture("73-remote-video-playing-a", delay: 0)
        Thread.sleep(forTimeInterval: 1.0)
        let frameB = capture("74-remote-video-playing-b", delay: 0)
        let meanB = centerMeanRGB(frameB)
        let distance = ((meanA.r - meanB.r) * (meanA.r - meanB.r)
            + (meanA.g - meanB.g) * (meanA.g - meanB.g)
            + (meanA.b - meanB.b) * (meanA.b - meanB.b)).squareRoot()
        XCTAssertGreaterThan(distance, 60, "video must be advancing: frame A \(meanA) vs frame B \(meanB)")

        // Next card: a video with no cached file.
        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        XCTAssertTrue(app.descendants(matching: .any)["deck.videoControlsDisabled"].firstMatch.waitForExistence(timeout: 10),
                      "a video the server has not cached must show a disabled control bar")
        let still = capture("75-remote-video-unavailable", delay: 1.0)
        let stillMean = centerMeanRGB(still)
        XCTAssertLessThan(max(stillMean.r, stillMean.g, stillMean.b), 200,
                          "an uncached video must show its dark still, not a video frame: \(stillMean)")
    }

    /// The play/pause button must be easy to hit, and a stray tap on the bar
    /// must not seek. Reported on device: a tap just beside the small pause
    /// glyph fell through to the bar's seek gesture and jumped the video.
    /// Checks pixels, not AX frames: after pausing, the card's frame must
    /// stay put when the bar is tapped away from any button.
    func testVideoBarNearMissPausesWithoutSeeking() throws {
        relaunch(withExtraArguments: ["--seed-remote-album", "--seed-remote-album-video-first", "--reset-sort-state"])
        _ = openRemoteAlbumDeckFromUtilities()
        let bar = app.descendants(matching: .any)["deck.videoControls"].firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 15), "a remote video card must show the video control bar")
        XCTAssertTrue(waitFor(bar, value: "playing", timeout: 15), "video should autoplay")

        // 30pt right of centre: outside the 16pt glyph, inside its hit area.
        bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .withOffset(CGVector(dx: 30, dy: 0)).tap()
        XCTAssertTrue(waitFor(bar, value: "paused", timeout: 3),
                      "a tap just beside the pause glyph must pause, not seek")

        Thread.sleep(forTimeInterval: 0.5)
        let before = centerMeanRGB(app.screenshot())
        // 20% across the bar: no button there. A tap must not seek.
        bar.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap()
        Thread.sleep(forTimeInterval: 1.0)
        let after = centerMeanRGB(capture("76-video-bar-tap-no-seek", delay: 0))
        let distance = ((before.r - after.r) * (before.r - after.r)
            + (before.g - after.g) * (before.g - after.g)
            + (before.b - after.b) * (before.b - after.b)).squareRoot()
        XCTAssertLessThan(distance, 20, "a tap on the bar must not seek: \(before) vs \(after)")
        XCTAssertEqual(bar.value as? String, "paused")
    }

    private func waitFor(_ element: XCUIElement, value: String, timeout: TimeInterval) -> Bool {
        let exp = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: element)
        return XCTWaiter().wait(for: [exp], timeout: timeout) == .completed
    }

    /// The remote video must not start until its lead-in is buffered. With
    /// `--hold-remote-video-load` the gate is kept closed for 5s even though the
    /// fixture file is fully loaded at once, so the loading state is on screen
    /// long enough to inspect: the buffering overlay must show and the video
    /// must NOT be playing (the center stays dim, and does not change a second
    /// later). Then the overlay must go away and the clip must actually play
    /// (bright, changing frames).
    func testRemoteAlbumVideoShowsLoadingThenPlays() throws {
        relaunch(withExtraArguments: ["--seed-remote-album", "--seed-remote-album-video-first",
                                      "--hold-remote-video-load", "--reset-sort-state"])
        _ = openRemoteAlbumDeckFromUtilities()
        let buffering = app.descendants(matching: .any)["deck.videoBuffering"].firstMatch
        XCTAssertTrue(buffering.waitForExistence(timeout: 15), "a held remote video must show the loading overlay")
        let loadingA = capture("77-remote-video-loading", delay: 0.5)
        let meanA = centerMeanRGB(loadingA)
        Thread.sleep(forTimeInterval: 1.0)
        let meanB = centerMeanRGB(app.screenshot())
        // Playing frames are fully saturated and bright (a channel at 255);
        // the overlay's scrim dims the poster / first frame well below that.
        XCTAssertLessThan(max(meanA.r, meanA.g, meanA.b), 200,
                          "while loading the card must be dimmed behind the spinner, not playing: \(meanA)")
        let held = ((meanA.r - meanB.r) * (meanA.r - meanB.r) + (meanA.g - meanB.g) * (meanA.g - meanB.g)
            + (meanA.b - meanB.b) * (meanA.b - meanB.b)).squareRoot()
        XCTAssertLessThan(held, 25, "the video must not advance while the buffer gate is closed: \(meanA) vs \(meanB)")

        // Gate opens after the 5s hold: overlay gone, video playing.
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: buffering)
        waitForExpectations(timeout: 20)
        var playing = false
        var last = (r: 0.0, g: 0.0, b: 0.0)
        for _ in 0..<15 {
            last = centerMeanRGB(app.screenshot())
            if max(last.r, last.g, last.b) >= 220 && min(last.r, last.g, last.b) <= 60 { playing = true; break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        capture("78-remote-video-after-loading", delay: 0)
        XCTAssertTrue(playing, "after the gate opened the video must play (bright frame), last center \(last)")
    }

    /// Remote trim round trip through the same VideoTrimBar the local deck
    /// uses: shorten the 4s fixture clip, Save (POSTs to the fixture "server"),
    /// reopen the trim bar and see the saved length, then close the deck,
    /// reopen it (the snapshot is re-fetched, so the length now comes from the
    /// server listing's `trim`) and see it again.
    func testRemoteAlbumVideoTrimSavesAndReopens() throws {
        relaunch(withExtraArguments: ["--seed-remote-album", "--seed-remote-album-video-first", "--reset-sort-state"])
        _ = openRemoteAlbumDeckFromUtilities()
        let trimButton = app.buttons["deck.trim"]
        XCTAssertTrue(trimButton.waitForExistence(timeout: 20), "a playable remote video must offer the trim button")
        trimButton.tap()

        let lengthLabel = app.staticTexts["trim.length"]
        XCTAssertTrue(lengthLabel.waitForExistence(timeout: 10), "trim bar should open on a remote video")
        // Duration arrives asynchronously; wait for the full ~4s clip.
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline && trimLengthSeconds(lengthLabel.label) < 3.5 { Thread.sleep(forTimeInterval: 0.5) }
        XCTAssertGreaterThan(trimLengthSeconds(lengthLabel.label), 3.5, "full clip length, got \(lengthLabel.label)")
        capture("79-remote-trim-open")

        let endHandle = app.descendants(matching: .any)["trim.endHandle"].firstMatch
        XCTAssertTrue(endHandle.exists)
        endHandle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.2,
                   thenDragTo: endHandle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                       .withOffset(CGVector(dx: -150, dy: 0)),
                   withVelocity: .slow,
                   thenHoldForDuration: 0.3)
        let shortened = trimLengthSeconds(lengthLabel.label)
        XCTAssertLessThan(shortened, 3.3, "dragging the end handle left must shorten the kept length, got \(lengthLabel.label)")
        XCTAssertGreaterThan(shortened, 0.4)
        capture("80-remote-trim-dragged")

        app.buttons["trim.save"].tap()
        // No system prompt remotely: the bar just closes once the POST succeeds.
        XCTAssertTrue(trimButton.waitForExistence(timeout: 20), "trim bar should close after a successful remote save")

        trimButton.tap()
        XCTAssertTrue(lengthLabel.waitForExistence(timeout: 10))
        XCTAssertEqual(trimLengthSeconds(lengthLabel.label), shortened, accuracy: 0.15,
                       "reopening trim must show the saved range, got \(lengthLabel.label)")
        capture("81-remote-trim-reopened")
        app.buttons["trim.cancel"].tap()

        // Close the deck and reopen it: the item now comes back from the
        // fixture "server" listing with its saved trim.
        app.buttons["deck.commit"].tap()
        let row = app.descendants(matching: .any)["utilities.remoteAlbum"].firstMatch
        if !row.waitForExistence(timeout: 5) { goToUtilities() }
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(trimButton.waitForExistence(timeout: 20), "reopened remote deck should offer trim again")
        trimButton.tap()
        XCTAssertTrue(lengthLabel.waitForExistence(timeout: 10))
        let again = Date().addingTimeInterval(20)
        while Date() < again && abs(trimLengthSeconds(lengthLabel.label) - shortened) > 0.15 { Thread.sleep(forTimeInterval: 0.5) }
        capture("82-remote-trim-reopened-after-reopen-deck")
        XCTAssertEqual(trimLengthSeconds(lengthLabel.label), shortened, accuracy: 0.15,
                       "the trim must come back from the server listing after reopening the deck, got \(lengthLabel.label)")
    }

    /// Offline (`--force-offline`): swipes in the remote deck must stick and
    /// be counted, with the banner showing how many are waiting to be sent.
    func testRemoteAlbumDeckOfflineSwipesQueue() throws {
        relaunch(withExtraArguments: ["--seed-remote-album", "--reset-sort-state", "--force-offline"])
        let deckCard = openRemoteAlbumDeckFromUtilities()
        let counter = app.descendants(matching: .any)["deck.remoteCounter"].firstMatch
        XCTAssertTrue(counter.waitForExistence(timeout: 15))
        for _ in 0..<2 {
            deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
                .press(forDuration: 0.1,
                       thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)),
                       withVelocity: .default,
                       thenHoldForDuration: 0.1)
            sleep(1)
        }
        expectation(for: NSPredicate(format: "label == %@", "2 kept · 10 left · 2 unsent"), evaluatedWith: counter)
        waitForExpectations(timeout: 10)
        capture("95-remote-deck-offline-unsent")
    }

    /// Slow connection (every fetch after the first hangs): reopening the
    /// remote deck must show the saved listing's card and counter at once,
    /// with no loading spinner, instead of waiting out the fetch.
    func testRemoteAlbumDeckShowsSavedListingWhileFetchHangs() throws {
        relaunch(withExtraArguments: ["--seed-remote-album", "--reset-sort-state", "--hold-remote-fetch-after-first"])
        _ = openRemoteAlbumDeckFromUtilities()  // first fetch answers and saves the listing
        app.buttons["deck.commit"].tap()
        let row = app.descendants(matching: .any)["utilities.remoteAlbum"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 5), "saved listing must show a card while the fetch hangs")
        let counter = app.descendants(matching: .any)["deck.remoteCounter"].firstMatch
        XCTAssertTrue(counter.waitForExistence(timeout: 5))
        XCTAssertEqual(counter.label, "0 kept · 12 left")
        XCTAssertFalse(app.descendants(matching: .any)["deck.remoteLoading"].exists, "no spinner behind a saved listing")
        capture("96-remote-deck-cached-while-fetch-hangs")
    }

    /// Swipe in the remote deck, kill the app, cold-launch WITHOUT
    /// --skip-auto-open-deck: the app must reopen the remote deck (banner
    /// showing), not a local month.
    func testRemoteAlbumDeckResumesAfterRelaunch() throws {
        relaunch(withExtraArguments: ["--seed-remote-album", "--reset-sort-state"])
        let deckCard = openRemoteAlbumDeckFromUtilities()
        let counter = app.descendants(matching: .any)["deck.remoteCounter"].firstMatch
        XCTAssertTrue(counter.waitForExistence(timeout: 15))
        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
        expectation(for: NSPredicate(format: "label == %@", "1 kept · 11 left"), evaluatedWith: counter)
        waitForExpectations(timeout: 10)

        app.terminate()
        app.launchArguments = ["--seed-library", "--seed-remote-album"]
        app.launch()
        dismissPhotoPermissionSheetIfPresent()

        let banner = app.descendants(matching: .any)["deck.remoteBanner"].firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 120),
                      "cold launch after a remote swipe must reopen the remote deck")
        XCTAssertEqual(banner.label, "ALBUM · Oliver!")
        XCTAssertFalse(app.staticTexts["March 2026"].exists, "a local month deck must not be what opened")
        capture("76-remote-resume-after-relaunch")

        // Leave no remote resume key behind for any test that cold-launches later.
        relaunch(withExtraArguments: ["--reset-sort-state"])
    }

    // MARK: Offline video skipping

    /// Opens March 2026's deck (seeded P, V, P, V: see SeedLibrary) with the
    /// network forced offline and a clean sort/hideSorted state, so marks left
    /// by earlier tests can't change the card order or counts.
    private func openMarchDeckOffline() -> XCUIElement {
        relaunch(withExtraArguments: ["--force-offline", "--reset-sort-state", "--reset-hide-sorted"])
        _ = openMyLifeGrid()
        let marchMonth = app.descendants(matching: .any)["monthCard.2026-03"].firstMatch
        XCTAssertTrue(waitForElementByScrolling(marchMonth, initialTimeout: 30), "March should appear in the grid")
        marchMonth.tap()
        let deckCard = app.descendants(matching: .any)["deck.card"].firstMatch
        XCTAssertTrue(deckCard.waitForExistence(timeout: 20), "March deck should open")
        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10))
        XCTAssertEqual(position.label, "1 OF 4", "March should open on its first photo of 4 cards (P, V, P, V)")
        return deckCard
    }

    private func swipeKeep(_ deckCard: XCUIElement) {
        deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
            .press(forDuration: 0.1,
                   thenDragTo: deckCard.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)),
                   withVelocity: .default,
                   thenHoldForDuration: 0.1)
    }

    /// Offline, a natural advance passes over video cards (with a toast),
    /// refuses to advance into a tail of only videos, and a video that is the
    /// current card (reached without a swipe) swipes on normally.
    func testOfflineDeckSkipsVideos() throws {
        let deckCard = openMarchDeckOffline()
        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        let toast = app.staticTexts["deck.skipToast"]

        // P1 -> (skip V1) -> P2.
        swipeKeep(deckCard)
        XCTAssertTrue(toast.waitForExistence(timeout: 5), "Skipping a video should toast")
        XCTAssertEqual(toast.label, "Skipped video, saved for when you're online")
        let landedOnP2 = NSPredicate(format: "label == %@", "3 OF 4")
        expectation(for: landedOnP2, evaluatedWith: position)
        waitForExpectations(timeout: 10)
        XCTAssertFalse(app.buttons["deck.trim"].exists, "The deck must not be sitting on a video card")
        capture("80-offline-skipped-video")

        // P2 -> only V2 ahead: stay put.
        swipeKeep(deckCard)
        let onlyVideos = NSPredicate(format: "label == %@", "Only videos left, they'll wait until you're online")
        expectation(for: onlyVideos, evaluatedWith: toast)
        waitForExpectations(timeout: 5)
        XCTAssertEqual(position.label, "3 OF 4", "Must not advance into a tail of only videos")
        capture("81-offline-only-videos-left")

        // A video can still be the current card without a swipe advancing onto
        // it (a filmstrip tap does this; XCUITest can't tap the strip reliably).
        // Turning hideSorted on while on marked P2 does the same: the deck
        // re-anchors forward onto the remaining V2. Swiping it must behave
        // normally: V2 is marked and hidden, leaving only V1.
        app.buttons["deck.filter"].tap()
        let sortedPicsToggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(sortedPicsToggle.waitForExistence(timeout: 5))
        sortedPicsToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)
        tapOutside()
        XCTAssertTrue(app.buttons["deck.trim"].waitForExistence(timeout: 10), "Deck should now be sitting on a video")
        XCTAssertEqual(position.label, "2 OF 2")
        swipeKeep(deckCard)
        let afterVideo = NSPredicate(format: "label == %@", "1 OF 1")
        expectation(for: afterVideo, evaluatedWith: position)
        waitForExpectations(timeout: 10)
        capture("82-offline-swipe-on-video")
    }

    /// "Mark sorted till here" from the last card (a video) offline must keep
    /// the earlier photo but leave the earlier video unsorted.
    func testOfflineMarkSortedLeavesVideosUnsorted() throws {
        _ = openMarchDeckOffline()
        let position = app.descendants(matching: .any)["deck.position"].firstMatch

        let lastThumb = app.descendants(matching: .any)["filmstrip.thumb.3"].firstMatch
        XCTAssertTrue(lastThumb.waitForExistence(timeout: 10))
        lastThumb.tap()
        let onLast = NSPredicate(format: "label == %@", "4 OF 4")
        expectation(for: onLast, evaluatedWith: position)
        waitForExpectations(timeout: 10)

        app.buttons["deck.filter"].tap()
        let markButton = app.descendants(matching: .any)["deck.markSortedToHere"].firstMatch
        XCTAssertTrue(markButton.waitForExistence(timeout: 5))
        markButton.tap()
        Thread.sleep(forTimeInterval: 0.5)

        app.buttons["deck.filter"].tap()
        let toggle = app.descendants(matching: .any)["deck.hideSortedToggle"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.tap()
        tapOutside()

        // P1 and P2 were marked kept and are now hidden; both videos remain.
        XCTAssertEqual(totalCount(fromPosition: position.label), 2,
                       "Offline, only the two photos should be sorted; the first video must stay unsorted")
    }

    /// Offline-only mode filters the deck to what is downloaded.
    /// `--simulate-partially-downloaded` reports every odd-positioned item
    /// (month order) of every deck as not downloaded, so May 2025 (5 seeded
    /// assets) must shrink to the 3 even-positioned ones. Asserts labels and
    /// values only, never frames. `--reset-offline-only` / the closing toggle
    /// keep the persisted setting from leaking into later tests.
    func testOfflineOnlyFiltersDeckToDownloadedItems() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-offline-only", "--simulate-partially-downloaded"])
        openMayDeck()
        let position = app.descendants(matching: .any)["deck.position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 10), "Position label should appear")
        let before = totalCount(fromPosition: position.label)
        XCTAssertGreaterThan(before, 2, "Need a deck big enough for the filter to visibly shrink it")

        app.buttons["deck.filter"].tap()
        let toggle = app.descendants(matching: .any)["deck.offlineOnlyToggle"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), "Popover should offer the 'Offline only' toggle")
        XCTAssertEqual(toggle.value as? String, "off", "Offline-only must start off")
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "on", "Toggle should read on after the tap")

        // The probe is async, so poll for the settled count instead of sleeping.
        let expected = (before + 1) / 2
        let deadline = Date().addingTimeInterval(20)
        var after = -1
        while Date() < deadline {
            after = position.exists ? totalCount(fromPosition: position.label) : 0
            if after == expected { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        capture("offline-only-on")
        XCTAssertEqual(after, expected,
                       "Offline-only should leave just the downloaded items (was \(before), expected \(expected), got \(after))")

        let ready = app.descendants(matching: .any)["deck.offlineReadyCount"].firstMatch
        XCTAssertTrue(ready.waitForExistence(timeout: 5), "Popover should show how many swipes are ready offline")
        XCTAssertTrue(ready.label.hasSuffix("ready offline"), "Ready-count caption, got '\(ready.label)'")

        // Off again: full deck back, and the persisted setting is cleared.
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "off")
        tapOutside()
        XCTAssertEqual(totalCount(fromPosition: position.label), before, "Turning offline-only off should restore the whole deck")
    }
    /// Copy Picnic Link from the share sheet, then open that link: the linked
    /// photo must show, with real pixels, and close.
    func test53CopyPicnicLinkOpensPhotoFullScreen() throws {
        openMayDeck()
        let share = app.buttons["deck.share"]
        XCTAssertTrue(share.waitForExistence(timeout: 10), "Deck should show the share button")
        share.tap()

        let copy = app.descendants(matching: .any)["Copy Picnic Link"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 15), "Share sheet should offer Copy Picnic Link")
        capture("53-share-sheet")
        copy.tap()

        // Read the clipboard from the runner; iOS may gate it behind a paste
        // prompt. The copy happens a beat after the tap, so poll until a link
        // shows up (a read that never yields one still fails below).
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        final class Box: @unchecked Sendable { var value: String? }
        let box = Box()
        let deadline = Date().addingTimeInterval(40)
        while Date() < deadline, box.value?.hasPrefix("picnic://photo/") != true {
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                box.value = UIPasteboard.general.string
                done.signal()
            }
            while done.wait(timeout: .now() + 1) == .timedOut && Date() < deadline {
                for container in [springboard, app!] {
                    let allow = container.buttons["Allow Paste"]
                    if allow.exists { allow.tap() }
                }
            }
            if box.value?.hasPrefix("picnic://photo/") != true { Thread.sleep(forTimeInterval: 1.0) }
        }
        let url = try XCTUnwrap(box.value, "clipboard should hold the copied link")
        XCTAssertTrue(url.hasPrefix("picnic://photo/"), "got \(url)")

        // Dismiss the share sheet if it is still up.
        if app.buttons["Close"].exists { app.buttons["Close"].tap() }
        Thread.sleep(forTimeInterval: 1.0)

        app.open(try XCTUnwrap(URL(string: url)))
        let image = app.descendants(matching: .any)["linkedPhoto.image"].firstMatch
        XCTAssertTrue(image.waitForExistence(timeout: 20), "Opening the link should show the photo")
        let shot = capture("53-linked-photo", delay: 1.5)
        let mean = centerMeanRGB(shot)
        let sd = centerLuminanceStdDev(shot)
        add(XCTAttachment(string: "center mean \(mean) stddev \(sd)"))
        XCTAssertGreaterThan(mean.r + mean.g + mean.b, 30, "centre must not be black: \(mean)")

        app.buttons["linkedPhoto.close"].tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: image)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 10), .completed, "Close should dismiss the photo")
    }

    /// Offline mode with photos already on the phone and the Download screen
    /// never used (the phone bug: the grid said "Nothing downloaded" because it
    /// only counted Download-screen items). The seeded simulator photos are
    /// local, so the on-device scan must surface the seeded month.
    /// Done mid-run only closes the screen: the run keeps going (it lives in AppState),
    /// and failed fetches show their reason under "N failed · Retry".
    func test60OfflineDownloadContinuesAfterDoneAndShowsFailureReason() throws {
        relaunch(withExtraArguments: ["--reset-offline-download", "--reset-sort-state",
                                      "--simulate-offline-download", "--simulate-offline-download-failures"])
        openMyLifeGrid()
        app.buttons["myLife.downloadButton"].tap()
        let primary = app.buttons["download.primary"]
        XCTAssertTrue(primary.waitForExistence(timeout: 10), "Download screen should open")
        app.buttons["download.hours.1"].tap()
        primary.tap()
        let progress = app.staticTexts["download.progress"]
        XCTAssertTrue(progress.waitForExistence(timeout: 10), "Progress should show once the run starts")
        let doneBefore = Int(progress.label.replacingOccurrences(of: ",", with: "").components(separatedBy: " / ")[0]) ?? -1

        app.buttons["download.done"].tap()
        Thread.sleep(forTimeInterval: 4)
        app.buttons["myLife.downloadButton"].tap()
        XCTAssertTrue(progress.waitForExistence(timeout: 10), "Reopened screen should still show the run")
        let doneAfter = Int(progress.label.replacingOccurrences(of: ",", with: "").components(separatedBy: " / ")[0]) ?? -1
        XCTAssertGreaterThan(doneAfter, doneBefore, "Run should keep downloading while the screen is closed")

        let reason = app.staticTexts["download.failureReason"]
        XCTAssertTrue(reason.waitForExistence(timeout: 60), "Failure reason should show once an item fails")
        capture("download-failure-reason", delay: 0.3)
        XCTAssertTrue(reason.label.contains("CloudPhotoLibraryErrorDomain 1005"), "Got \(reason.label)")
    }

    /// Under 1 GB free the Download button starts nothing and the tray says why.
    func test62OfflineDownloadStopsWhenPhoneIsNearlyFull() throws {
        relaunch(withExtraArguments: ["--reset-offline-download", "--reset-sort-state",
                                      "--simulate-offline-download", "--simulate-low-space"])
        openMyLifeGrid()
        app.buttons["myLife.downloadButton"].tap()
        let primary = app.buttons["download.primary"]
        XCTAssertTrue(primary.waitForExistence(timeout: 10), "Download screen should open")
        app.buttons["download.hours.1"].tap()
        primary.tap()
        XCTAssertTrue(app.staticTexts["download.lowSpace"].waitForExistence(timeout: 10), "Low-space label should show")
        capture("download-low-space", delay: 0.3)
        XCTAssertTrue(app.staticTexts["download.progress"].label.hasPrefix("0 / "), "Nothing may download")
        XCTAssertEqual(primary.label, "Resume")
    }

    /// Finish mid-run closes the screen and ends the run with what it has.
    func test63OfflineDownloadFinishEarly() throws {
        relaunch(withExtraArguments: ["--reset-offline-download", "--reset-sort-state", "--simulate-offline-download"])
        openMyLifeGrid()
        app.buttons["myLife.downloadButton"].tap()
        let primary = app.buttons["download.primary"]
        XCTAssertTrue(primary.waitForExistence(timeout: 10), "Download screen should open")
        app.buttons["download.hours.1"].tap()
        primary.tap()
        let finish = app.buttons["download.finish"]
        XCTAssertTrue(finish.waitForExistence(timeout: 10), "Finish should show during a run")
        capture("download-finish-button", delay: 1)
        finish.tap()
        let open = app.buttons["myLife.downloadButton"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        XCTAssertTrue(primary.waitForNonExistence(timeout: 5), "Finish should close the screen")
        open.tap()
        XCTAssertTrue(primary.waitForExistence(timeout: 10))
        capture("download-after-finish", delay: 0.3)
        XCTAssertTrue(primary.label.hasPrefix("Download "), "Run is over with photos left, got \(primary.label)")
        XCTAssertFalse(finish.exists)
    }

    /// Mid-sweep storage line: `--simulate-slow-probe` keeps the gallery sweep
    /// open for seconds, so the `N ready · checking gallery P%` line (spinner +
    /// thin bar under it) can be captured, then it must settle to `N photos · size`.
    func test61OfflineSweepShowsProgressThenSettles() throws {
        relaunch(withExtraArguments: ["--reset-offline-download", "--reset-offline-only", "--reset-sort-state", "--simulate-slow-probe", "--clear-warm-copies"])
        openMyLifeGrid()
        let toggle = app.buttons["myLife.offlineMode"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), "My Life header should show the offline mode toggle")
        toggle.tap()
        let storage = app.descendants(matching: .any)["myLife.offlineStorage"].firstMatch
        let sweeping = expectation(for: NSPredicate(format: "label CONTAINS 'ready · checking gallery'"), evaluatedWith: storage)
        XCTAssertEqual(XCTWaiter().wait(for: [sweeping], timeout: 30), .completed, "Sweep line should show, got \(storage.label)")
        capture("offline-sweep-progress", delay: 0.2)
        let done = expectation(for: NSPredicate(format: "label MATCHES %@", "^\\d+ photos? · .*"), evaluatedWith: storage)
        XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: 120), .completed, "Line should settle to `N photos · size`, got \(storage.label)")
    }

    func test59OfflineModeCountsPhotosAlreadyOnPhone() throws {
        relaunch(withExtraArguments: ["--reset-offline-download", "--reset-offline-only", "--reset-sort-state"])
        openMyLifeGrid()
        let toggle = app.buttons["myLife.offlineMode"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), "My Life header should show the offline mode toggle")
        toggle.tap()
        let card = app.descendants(matching: .any)["monthCard.2025-05"].firstMatch
        let offline = expectation(for: NSPredicate(format: "label ENDSWITH 'offline'"), evaluatedWith: card)
        let ok = XCTWaiter().wait(for: [offline], timeout: 60)
        capture("offline-mode-on-device")
        // Storage line under the header: `<n> photos · <size>`, never a partial number.
        let storage = app.descendants(matching: .any)["myLife.offlineStorage"].firstMatch
        let sized = expectation(for: NSPredicate(format: "label MATCHES %@", "^\\d+ photos? · .*"), evaluatedWith: storage)
        XCTAssertEqual(XCTWaiter().wait(for: [sized], timeout: 60), .completed, "Storage line should read `N photos · size`, got \(storage.label)")
        capture("offline-storage")
        XCTAssertEqual(ok, .completed, "On-device photos should keep 2025-05 visible in offline mode")
        XCTAssertFalse(app.staticTexts["myLife.offlineEmpty"].exists, "Must not say Nothing downloaded")

        // Cold launch with offline mode already on (the phone's state): the
        // grid must say Checking until the scan answers, never "Nothing
        // downloaded" first (seen on the phone before the fix).
        relaunch(withExtraArguments: [])
        openMyLifeGrid()
        let deadline = Date().addingTimeInterval(30)
        var sawEmpty = false
        while Date() < deadline, !(card.exists && card.label.hasSuffix("offline")) {
            if app.staticTexts["myLife.offlineEmpty"].exists { sawEmpty = true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        capture("offline-mode-cold-launch")
        XCTAssertFalse(sawEmpty, "Cold launch showed Nothing downloaded before the scan finished")
        XCTAssertTrue(card.label.hasSuffix("offline"), "2025-05 should show after a cold launch, got \(card.label)")
    }

    /// Offline mode (My Life header toggle): with nothing downloaded the grid
    /// empties to "Nothing downloaded"; after a simulated download run the
    /// downloaded month is back, showing its offline count; toggling off
    /// restores the full grid. Presence and values only, no frames.
    func test58OfflineModeFiltersMyLife() throws {
        // --simulate-undownloaded-images: the on-device scan finds nothing, so
        // only the (simulated) Download run can make a month appear.
        relaunch(withExtraArguments: ["--reset-offline-download", "--reset-offline-only", "--reset-sort-state",
                                      "--simulate-offline-download", "--simulate-undownloaded-images"])
        openMyLifeGrid()
        let toggle = app.buttons["myLife.offlineMode"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), "My Life header should show the offline mode toggle")
        XCTAssertEqual(toggle.value as? String, "off")
        // The inert filter chip was removed (2026-11-29); guard it stays gone.
        XCTAssertFalse(app.images["myLife.filter"].exists, "My Life header should not show the removed filter chip")
        capture("my-life-header", delay: 0.5)

        toggle.tap()
        let empty = app.staticTexts["myLife.offlineEmpty"]
        XCTAssertTrue(empty.waitForExistence(timeout: 10), "Offline mode with nothing downloaded should say so")
        capture("offline-mode-empty", delay: 0.5)
        XCTAssertEqual(toggle.value as? String, "on")
        XCTAssertFalse(app.descendants(matching: .any)["monthCard.2025-05"].exists,
                       "Undownloaded month must be hidden in offline mode")

        // Download (simulated) the newest hour of unsorted items, which starts at 2025-05.
        app.buttons["myLife.downloadButton"].tap()
        let primary = app.buttons["download.primary"]
        XCTAssertTrue(primary.waitForExistence(timeout: 10), "Download screen should open")
        app.buttons["download.hours.1"].tap()
        primary.tap()
        let ready = expectation(for: NSPredicate(format: "label == 'Ready'"), evaluatedWith: primary)
        XCTAssertEqual(XCTWaiter().wait(for: [ready], timeout: 90), .completed, "Run should finish, got \(primary.label)")
        app.buttons["download.done"].tap()

        let card = app.descendants(matching: .any)["monthCard.2025-05"].firstMatch
        XCTAssertTrue(waitForElementByScrolling(card), "Downloaded month should show in offline mode")
        XCTAssertFalse(empty.exists, "Empty label should go once something is downloaded")
        capture("offline-mode-on")
        XCTAssertTrue(card.label.hasSuffix("offline"), "Card should show its offline count, got \(card.label)")
        let offlineCards = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'monthCard.'"))
        for i in 0..<offlineCards.count {
            let label = offlineCards.element(boundBy: i).label
            XCTAssertTrue(label.hasSuffix("offline"), "Every visible card in offline mode is a downloaded one, got \(label)")
        }

        toggle.tap()
        let remaining = expectation(for: NSPredicate(format: "label ENDSWITH 'remaining' OR label ENDSWITH 'Sorted'"), evaluatedWith: card)
        XCTAssertEqual(XCTWaiter().wait(for: [remaining], timeout: 10), .completed, "Off restores the normal count, got \(card.label)")
        XCTAssertEqual(toggle.value as? String, "off")
    }

    /// Download for offline end to end with the simulated fetch (no PhotoKit
    /// downloads): open the screen, pick a chip, run to completion, and see the
    /// downloaded state on the month card. Presence and values only, no frames.
    func test57OfflineDownloadFlow() throws {
        relaunch(withExtraArguments: ["--reset-offline-download", "--reset-sort-state", "--simulate-offline-download"])
        openMyLifeGrid()

        let open = app.buttons["myLife.downloadButton"]
        XCTAssertTrue(open.waitForExistence(timeout: 10), "My Life header should show the download button")
        open.tap()
        let primary = app.buttons["download.primary"]
        XCTAssertTrue(primary.waitForExistence(timeout: 10), "Download screen should show its primary button")
        // Original sizes load in the background while Screen is selected; on the
        // phone the label sat on "Original · …" forever because they only loaded
        // after switching. It must fill without touching the toggle.
        let original = app.buttons["download.quality.original"]
        let sized = expectation(for: NSPredicate(format: "label BEGINSWITH 'Original · ' AND NOT (label ENDSWITH '…')"), evaluatedWith: original)
        if XCTWaiter().wait(for: [sized], timeout: 20) != .completed {
            XCTFail("Original size never loaded: \(original.label)")
        }
        capture("download-setup")

        app.buttons["download.hours.1"].tap()
        primary.tap()
        let progress = app.staticTexts["download.progress"]
        XCTAssertTrue(progress.waitForExistence(timeout: 10), "Progress should show once the run starts")
        capture("download-progress", delay: 0.3)
        // The shot above must show a run in progress, not an already-finished one.
        XCTAssertEqual(primary.label, "Pause", "Primary button reads Pause mid-run")
        XCTAssertNotEqual(progress.label.components(separatedBy: " / ").first,
                          progress.label.components(separatedBy: " / ").last,
                          "Captured progress should be mid-run, got \(progress.label)")

        // "<done> / <total>": wait until both halves match.
        let deadline = Date().addingTimeInterval(60)
        var finished = false
        while Date() < deadline, !finished {
            let parts = progress.label.replacingOccurrences(of: ",", with: "").components(separatedBy: " / ")
            if parts.count == 2, let done = Int(parts[0]), let total = Int(parts[1]), total > 0, done == total {
                finished = true
            } else {
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        XCTAssertTrue(finished, "Run should complete, last progress: \(progress.label)")
        XCTAssertEqual(primary.label, "Ready", "Primary button reads Ready when everything is downloaded")

        app.buttons["download.done"].tap()
        let card = app.descendants(matching: .any)["monthCard.2025-05"].firstMatch
        XCTAssertTrue(waitForElementByScrolling(card), "Seeded month should be back on the grid")
        let valueDeadline = Date().addingTimeInterval(10)
        while Date() < valueDeadline, (card.value as? String) != "downloaded" { Thread.sleep(forTimeInterval: 0.3) }
        capture("mylife-downloaded")
        XCTAssertEqual(card.value as? String, "downloaded", "Month card should report the downloaded badge")

        // Per-month limit: long-press a selectable month card, halve it in the sheet.
        open.tap()
        let selectableCard = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'download.month.20' AND value != 'sorted'")).firstMatch
        XCTAssertTrue(selectableCard.waitForExistence(timeout: 10), "Download grid should show month cards")
        selectableCard.press(forDuration: 1.0)
        let sheet = app.descendants(matching: .any)["download.month.sheet"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "Long press should open the month sheet")
        let half = app.buttons["download.month.preset.50"]
        XCTAssertTrue(half.waitForExistence(timeout: 5), "Month sheet should show the 50% preset")
        half.tap()
        let halfDeadline = Date().addingTimeInterval(5)
        while Date() < halfDeadline, (half.value as? String) != "selected" { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertEqual(half.value as? String, "selected", "Tapping 50% should select that preset")
        XCTAssertTrue(app.sliders["download.month.slider"].exists, "Month sheet should show the slider")
        capture("download-month-sheet", delay: 0.5)
        // Tap the dimmed area above the medium-detent sheet: sheet.swipeDown() would start at the
        // element's centre (slider/thumbnails) and scroll content instead of dragging the sheet.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
        let sheetGone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: sheet)
        XCTAssertEqual(XCTWaiter().wait(for: [sheetGone], timeout: 10), .completed, "Tapping outside should dismiss the month sheet")
        capture("download-grid-limited", delay: 0.5)
    }

    /// The popover offers the loaded-only toggle ("Not loaded yet"), on by default.
    func testLoadedOnlyToggleInDeckPopover() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-offline-only", "--loaded-only"])
        openMayDeck()
        app.buttons["deck.filter"].tap()
        let toggle = app.descendants(matching: .any)["deck.loadedOnlyToggle"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), "Popover should offer the 'Not loaded yet' toggle")
        XCTAssertEqual(toggle.value as? String, "on", "Loaded-only defaults on")
        capture("loaded-only-popover")
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "off")
    }

    /// Loaded-only with nothing on the device shows the loading screen, not "All sorted".
    func testLoadedOnlyEmptyDeckShowsLoading() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-offline-only", "--reset-sort-state",
                                      "--loaded-only", "--simulate-undownloaded-images"])
        openMyLifeGrid().tap()
        let loading = app.descendants(matching: .any)["deck.loadingEmpty"].firstMatch
        XCTAssertTrue(loading.waitForExistence(timeout: 20), "Loaded-only with nothing loaded should show the loading state")
        capture("loaded-only-loading")
    }

    /// A card whose screen-width copy is already in WarmThumbCache counts as
    /// loaded (the loaded-only filter keeps it), so it must never show the
    /// "Downloading" badge, even while iCloud's full image is still in flight.
    func testWarmCopyCardNeverShowsDownloadingBadge() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-offline-only", "--reset-sort-state",
                                      "--prewarm-library", "--loaded-only", "--simulate-icloud-downloading"])
        let deckCard = openMayDeck()
        XCTAssertTrue(deckCard.exists)
        Thread.sleep(forTimeInterval: 2.0)
        capture("warm-copy-card-no-downloading-badge", delay: 0.2)
        let badge = app.descendants(matching: .any)["deck.downloadingBadge"].firstMatch
        XCTAssertFalse(badge.exists, "A card showing its warm screen-width copy must not show the Downloading badge")
    }

    /// The reported bug: "Offline only" on, and the card still said
    /// "Downloading". The badge must show first (or this proves nothing) and
    /// go when the filter is turned on.
    func testOfflineOnlyCardNeverShowsDownloadingBadge() throws {
        relaunch(withExtraArguments: ["--reset-hide-sorted", "--reset-offline-only", "--reset-sort-state",
                                      "--clear-warm-copies", "--simulate-icloud-downloading"])
        openMayDeck()
        let badge = app.descendants(matching: .any)["deck.downloadingBadge"].firstMatch
        XCTAssertTrue(badge.waitForExistence(timeout: 10), "The stuck download must show its badge while the filter is off")
        capture("offline-only-off-downloading")
        app.buttons["deck.filter"].tap()
        let toggle = app.descendants(matching: .any)["deck.offlineOnlyToggle"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "on")
        XCTAssertTrue(badge.waitForNonExistence(timeout: 5), "Offline only must never show Downloading")
        capture("offline-only-on-no-badge")
        toggle.tap()  // the setting persists; leave it off for later tests
    }

    /// Pinch on the deck card must zoom the photo. Asserted on pixels by the
    /// workflow/offline diff of 60-pinch-before vs 60-pinch-after, not on frames.
    func test60DeckPinchZoomsPhoto() throws {
        relaunch(withExtraArguments: ["--hold-pinch-zoom"])
        XCTAssertTrue(app.staticTexts["My life"].waitForExistence(timeout: 30))
        let deckCard = openMayDeck()
        capture("60-pinch-before")
        deckCard.pinch(withScale: 3, velocity: 1)
        capture("60-pinch-after")
    }
}
