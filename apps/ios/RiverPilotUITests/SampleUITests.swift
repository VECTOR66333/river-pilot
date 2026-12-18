import XCTest

/// The sample computer, which App Review uses in place of a paired one.
/// `testOpensTheSampleFromTheDemoLink` takes the steps the review notes give, in
/// their order: change both together. It needs no
/// fake host, only an app that is not paired.
final class SampleUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testOpensTheSampleFromTheDemoLink() throws {
        let link = "river-pilot://pair?demo"
        let app = XCUIApplication()
        app.launch()
        let start = app.buttons["pairing-start"].firstMatch
        if !start.waitForExistence(timeout: 60) {
            // A run on a simulator of its own has no pairing to blame.
            XCTAssertNil(ProcessInfo.processInfo.environment["RIVER_PILOT_SCREENSHOTS"], "the welcome opens")
            throw XCTSkip("this simulator's app is paired")
        }
        start.tap()
        tap(app.buttons["pairing-next"].firstMatch, "the computer's step leads on")
        // With no camera, as in the simulator, the place to paste is already open.
        let paste = app.buttons["pairing-use-link"].firstMatch
        if paste.waitForExistence(timeout: 3) { paste.tap() }
        type(link, into: "pairing-link", in: app)
        tap(app.buttons["pairing-connect"].firstMatch, "the link can be sent")

        open("Publish the eval report", in: app)
        tap(app.buttons["Allow"].firstMatch, "the sample approval waits")
        expect("Published.", in: app)
        back(in: app)

        open("Restart from the last good checkpoint", in: app)
        tap(app.buttons["option-Step 48,000"].firstMatch, "the sample question offers a checkpoint")
        tap(app.buttons["answer"].firstMatch, "the choice can be sent")
        expect("Restarting with your answer", in: app)
        back(in: app)

        open("Weekly run notes", in: app)
        type("What changed this week?", into: "composer", in: app)
        tap(app.buttons["send"].firstMatch, "the message can be sent")
        expect("This is a sample thread", in: app)
        back(in: app)

        tap(app.buttons["new-message"].firstMatch, "a new thread can be started")
        type("Plot the loss for the last run", into: "new-message-text", in: app)
        tap(app.buttons["new-message-send"].firstMatch, "the new thread can be sent")
        expect("This is a sample thread", in: app)
        back(in: app)

        for tab in ["docs", "pullRequests", "search", "threads"] { show(tab, in: app) }
        let leave = app.buttons["leave-sample"].firstMatch
        XCTAssertTrue(leave.waitForExistence(timeout: 5))
        leave.tap()
        XCTAssertTrue(app.buttons["pairing-start"].firstMatch.waitForExistence(timeout: 10), "leaving goes back to the welcome")
    }

    /// The thread's header: finding text in it, and what its menu does.
    @MainActor
    func testFindsTextAndUsesTheThreadMenu() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-app-store-screenshots"]
        app.launch()
        open("Weekly run notes", in: app)

        tap(app.buttons["find-in-thread"].firstMatch, "the thread can be searched")
        type("SHARD", into: "find-field", in: app)
        let count = app.staticTexts["find-count"].firstMatch
        XCTAssertTrue(count.waitForExistence(timeout: 10), "the matches are counted")
        XCTAssertEqual(count.label, "1 of 1")
        XCTAssertTrue(app.descendants(matching: .any)["find-match"].firstMatch.waitForExistence(timeout: 5), "the message found is marked")
        tap(app.buttons["find-done"].firstMatch, "the find bar closes")
        XCTAssertTrue(app.descendants(matching: .any)["find-field"].firstMatch.waitForNonExistence(timeout: 5))

        tap(app.buttons["thread-menu"].firstMatch, "the thread has a menu")
        for item in ["Notifications", "Mark as unread", "Retire…"] {
            XCTAssertTrue(app.buttons[item].firstMatch.waitForExistence(timeout: 5), "the menu offers \(item)")
        }
        tap(app.buttons["Rename…"].firstMatch, "the thread can be renamed")
        // An alert's field keeps no identifier of its own.
        let title = app.alerts.textFields.firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5), "the title can be typed")
        title.typeText(" for Friday")
        tap(app.alerts.buttons["Save"].firstMatch, "the title can be saved")

        tap(app.buttons["thread-menu"].firstMatch, "the thread has a menu")
        tap(app.buttons["Move to Backlog…"].firstMatch, "the thread can be moved")
        tap(app.alerts.buttons["Move to Backlog"].firstMatch, "the move asks first")
        XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 5))
        back(in: app)
        tap(app.buttons["sidebar-options"].firstMatch, "the list has a menu")
        tap(app.buttons["Backlog"].firstMatch, "the menu shows the backlog")
        XCTAssertTrue(row("Weekly run notes for Friday", in: app).waitForExistence(timeout: 10), "under its new title")
    }

    /// `scripts/ios-test.sh screenshots <folder>` runs this alone and keeps each `appstore-` picture.
    @MainActor
    func testTakesTheAppStoreScreenshots() throws {
        guard ProcessInfo.processInfo.environment["RIVER_PILOT_SCREENSHOTS"] != nil else {
            throw XCTSkip("run through scripts/ios-test.sh screenshots")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-app-store-screenshots"]
        app.launch()
        XCTAssertTrue(row("Find what caused the loss spike", in: app).waitForExistence(timeout: 15), "the sample threads load")
        capture("1-threads")
        for (title, name) in [
            ("Restart from the last good checkpoint", "2-question"), ("Find what caused the loss spike", "3-transcript"),
            ("Publish the eval report", "4-approval"),
        ] {
            open(title, in: app)
            capture(name)
            app.navigationBars.buttons.firstMatch.tap()
        }
        show("docs", in: app)
        capture("5-docs")
        show("pullRequests", in: app)
        capture("6-pull-requests")
    }

    @MainActor
    private func row(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
    }

    @MainActor
    private func open(_ title: String, in app: XCUIApplication) {
        let row = row(title, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 15), "\(title) is listed")
        row.tap()
        XCTAssertTrue(app.navigationBars.firstMatch.waitForExistence(timeout: 10), "\(title) opens")
    }

    @MainActor
    private func show(_ tab: String, in app: XCUIApplication) {
        let button = app.buttons["tab-\(tab)"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10), "the \(tab) tab")
        button.tap()
    }

    @MainActor
    private func tap(_ button: XCUIElement, _ why: String) {
        XCTAssertTrue(button.waitForExistence(timeout: 10), why)
        button.tap()
    }

    @MainActor
    private func type(_ text: String, into field: String, in app: XCUIApplication) {
        let field = app.descendants(matching: .any)[field].firstMatch
        tap(field, "a place to type")
        field.typeText(text)
    }

    /// Waits for the sample agent's reply.
    @MainActor
    private func expect(_ start: String, in app: XCUIApplication) {
        let reply = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", start)).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 15), "the sample agent answers “\(start)…”")
    }

    @MainActor
    private func back(in app: XCUIApplication) {
        app.navigationBars.buttons.firstMatch.tap()
    }

    /// The whole screen at the device's own size, once scrolling and fades have ended.
    @MainActor
    private func capture(_ name: String) {
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = "appstore-\(name)"
        picture.lifetime = .keepAlways
        add(picture)
    }
}
