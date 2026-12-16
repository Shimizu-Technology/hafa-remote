import XCTest

final class HafaRemoteConvenienceUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    func testSamsungSourceChannelGuideDigitsAndSentFeedback() {
        let app = launch()
        openMore(app)
        for command in ["inputSource", "channelUp", "guide", "digit7"] {
            let button = app.buttons["convenience-\(command)"]
            reveal(button, in: app)
            XCTAssertTrue(button.isHittable)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
            button.tap()
            assertTrace("command:\(command)", in: app)
        }
        // Phone keypad order: 1-2-3 across the top, 0 centered under 8.
        let one = app.buttons["convenience-digit1"]
        let three = app.buttons["convenience-digit3"]
        let eight = app.buttons["convenience-digit8"]
        let zero = app.buttons["convenience-digit0"]
        reveal(zero, in: app)
        XCTAssertLessThan(one.frame.midX, three.frame.midX)
        XCTAssertEqual(one.frame.midY, three.frame.midY, accuracy: 2)
        XCTAssertGreaterThan(zero.frame.minY, eight.frame.maxY)
        XCTAssertEqual(zero.frame.midX, eight.frame.midX, accuracy: 2)
        let appButton = app.buttons["availableApp-Synthetic Video"]
        reveal(appButton, in: app)
        XCTAssertGreaterThanOrEqual(appButton.frame.height, 44)
        appButton.tap()
        assertTrace("request:launch:Synthetic Video", in: app)
        let result = app.staticTexts["convenienceResult"]
        reveal(result, in: app)
        XCTAssertEqual(result.label, "Request sent. Check the TV for the result.")
        XCTAssertFalse(app.staticTexts["App opened"].exists)
        attach(app, name: "Samsung-more-controls")
    }

    @MainActor
    func testPadAndVolumeHoldReleaseDropUnsentRepeats() throws {
        let app = launch(
            extra: [
                "-convenience-hold-trace", "-convenience-visible-trace", "-remoteUsesSwipeNavigation", "NO",
            ])
        let select = app.buttons["remote-select"]
        let finishWrite = app.buttons["finishFixtureWrite"]
        let up = app.buttons["remote-up"]
        reveal(up, in: app)
        up.press(forDuration: 1.2)
        // Select is a FIFO marker after every Up already admitted by the released press.
        reveal(select, in: app, direction: .down)
        select.tap()
        let trace = app.staticTexts["convenienceFixtureTrace"]
        let repeatObserved = expectation(
            for: NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH %@", "up,up", ",select"),
            evaluatedWith: trace)
        XCTAssertEqual(XCTWaiter.wait(for: [repeatObserved], timeout: 5), .completed)
        let committedUp = trace.label

        var expected = committedUp
        for key in ["down", "volumeUp"] {
            let button = app.buttons["remote-\(key)"]
            reveal(button, in: app)
            XCTAssertTrue(button.isHittable)
            button.press(forDuration: 1.2)
            expected += ",\(key)"
            assertTrace(expected, in: app)
            // The fixture freezes command age and records repeat admission while the first write is parked.
            let admitted = try XCTUnwrap(finishWrite.value as? String)
            XCTAssertTrue(
                admitted.split(separator: ",").contains(Substring(key)), "No \(key) repeat was admitted")
            finishWrite.tap()
            reveal(select, in: app, direction: .down)
            select.tap()
            expected += ",select"
            assertTrace(expected, in: app)
        }
        attach(app, name: "Samsung-pad-and-volume-hold-release")
    }

    /// A slow app list keeps its own section busy; remote keys still reach the TV at once and the
    /// session stays connected (the list outlasts an ordinary key's three-second limit).
    @MainActor
    func testKeysStayUsableWhileAppListLoadsSlowly() {
        let app = launch(extra: ["-convenience-slow-apps"])
        openMore(app)
        assertTrace("request:apps", in: app)
        let channelUp = app.buttons["convenience-channelUp"]
        reveal(channelUp, in: app)
        XCTAssertTrue(channelUp.isEnabled)
        // The fixture holds the list until it sees Channel Up, so the list is still loading here
        // (its row may be scrolled out of the lazy list). A key that waited behind the list would
        // never arrive, and this trace would time out.
        channelUp.tap()
        assertTrace("command:channelUp", in: app)
        // Channel Up, not the fixture's safety limit, released the list.
        XCTAssertEqual(app.staticTexts["convenienceCatalogSafety"].label, "held")
        // The list finishes later and the screen never shows the disconnected notice.
        let video = app.buttons["availableApp-Synthetic Video"]
        reveal(video, in: app)
        XCTAssertFalse(app.staticTexts["Reconnect to use these controls."].exists)
    }

    @MainActor
    func testSamsungFavoritesStayWithTheirTVAndStarDoesNotLaunch() {
        let app = launch()
        openMore(app)
        assertTrace("request:apps", in: app)
        let save = app.buttons["toggleFavorite-available-Synthetic Video"]
        reveal(save, in: app)
        save.tap()
        XCTAssertEqual(app.staticTexts["convenienceFixtureTrace"].label, "request:apps")
        // Favorites lead More Controls, above the full list the star was tapped in.
        reveal(app.buttons["favoriteApp-Synthetic Video"], in: app, direction: .down)
        backToRemote(app)
        app.buttons["switchConvenienceFixtureTV"].tap()
        XCTAssertTrue(app.staticTexts["Synthetic Samsung B"].waitForExistence(timeout: 3))
        openMore(app)
        reveal(app.buttons["availableApp-Synthetic Video"], in: app)
        XCTAssertFalse(app.buttons["favoriteApp-Synthetic Video"].exists)
        backToRemote(app)
        app.buttons["switchConvenienceFixtureTV"].tap()
        XCTAssertTrue(app.staticTexts["Synthetic Samsung A"].waitForExistence(timeout: 3))
        openMore(app)
        reveal(app.buttons["favoriteApp-Synthetic Video"], in: app)
        app.buttons["toggleFavorite-favorite-Synthetic Video"].tap()
        XCTAssertFalse(app.buttons["favoriteApp-Synthetic Video"].exists)
    }

    @MainActor
    func testVizioReturnedInputsCurrentAppAndUnsupportedControls() {
        let app = launch(brand: "vizio")
        XCTAssertFalse(app.buttons["remote-keyboard"].exists)
        openMore(app)
        assertTrace("request:inputs", in: app)
        app.buttons["convenienceInput-HDMI-1"].tap()
        assertTrace("request:input:HDMI-1", in: app)
        XCTAssertFalse(app.buttons["convenience-guide"].exists)
        XCTAssertFalse(app.buttons["convenience-digit1"].exists)
        XCTAssertFalse(app.switches["remoteKeyboardPreference"].exists)
        let currentApp = app.buttons["Save Current TV App"]
        reveal(currentApp, in: app)
        currentApp.tap()
        assertTrace("request:currentApp", in: app)
        let name = app.alerts["Name this favorite"].textFields["App name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Synthetic Family Video")
        app.alerts.buttons["Save"].tap()
        let favorite = app.buttons["favoriteApp-Synthetic Family Video"]
        reveal(favorite, in: app, direction: .down)
        favorite.tap()
        assertTrace("request:launch:Synthetic Family Video", in: app)
        let result = app.staticTexts["convenienceResult"]
        reveal(result, in: app)
        XCTAssertEqual(result.label, "Request sent. Check the TV for the result.")
        attach(app, name: "Vizio-inputs-and-saved-app")
    }

    @MainActor
    func testVizioSavedFavoriteWorksBeforeCurrentAppRead() {
        let app = launch(
            brand: "vizio",
            extra: [
                "-convenience-no-optional-features", "-convenience-restored-favorite",
            ])
        openMore(app)
        let favorite = app.buttons["favoriteApp-Synthetic Saved Video"]
        reveal(favorite, in: app)
        XCTAssertTrue(favorite.isEnabled)
        favorite.tap()
        assertTrace("request:launch:Synthetic Saved Video", in: app)
        XCTAssertFalse(app.staticTexts["App opened"].exists)
        backToRemote(app)
        let volume = app.buttons["remote-volumeUp"]
        reveal(volume, in: app, direction: .down)
        volume.tap()
        assertTrace("command:volumeUp", in: app)
    }

    @MainActor
    func testSonyConfiguredLinksKeyboardPreferenceAndFocusError() {
        let app = launch(brand: "sony")
        let keyboard = app.buttons["remote-keyboard"]
        reveal(keyboard, in: app)
        keyboard.tap()
        let input = app.textFields["remoteTextField"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("Synthetic search")
        app.buttons["sendRemoteTextButton"].tap()
        XCTAssertTrue(app.staticTexts["remoteTextResult"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["remoteTextResult"].label.contains("Focus a text field"))
        app.buttons["Done"].tap()
        openMore(app)
        let netflix = app.buttons["availableApp-Netflix"]
        reveal(netflix, in: app)
        netflix.tap()
        assertTrace("request:launch:Netflix", in: app)
        let toggle = app.switches["remoteKeyboardPreference"]
        revealGestureSurface(toggle, in: app)
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        assertTrace("request:keyboard:false", in: app)
        XCTAssertEqual(toggle.value as? String, "0")
        backToRemote(app)
        XCTAssertFalse(app.buttons["remote-keyboard"].exists)
        openMore(app)
        revealGestureSurface(toggle, in: app)
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        assertTrace("request:keyboard:true", in: app)
        backToRemote(app)
        XCTAssertTrue(app.buttons["remote-keyboard"].exists)
    }

    @MainActor
    func testSonyUnnegotiatedFeaturesStayAbsent() {
        let app = launch(brand: "sony", extra: ["-convenience-no-optional-features"])
        XCTAssertFalse(app.buttons["remote-keyboard"].exists)
        openMore(app)
        XCTAssertFalse(app.buttons["availableApp-Netflix"].exists)
        XCTAssertFalse(app.buttons["Refresh Apps"].exists)
        XCTAssertFalse(app.buttons["convenience-guide"].exists)
        XCTAssertFalse(app.buttons["convenience-digit0"].exists)
    }

    @MainActor
    func testButtonsSwipeFallbackAndLargeTextDarkControls() {
        let app = launch(
            contentSizeCategory: "UICTContentSizeCategoryAccessibilityXXXL",
            extra: ["-convenience-dark", "-convenience-visible-trace"])
        let toggle = app.buttons["navigationModeToggle"]
        reveal(toggle, in: app)
        XCTAssertEqual(toggle.label, "Use swipe pad")
        toggle.tap()
        let swipe = app.otherElements["remoteSwipeControl"]
        revealGestureSurface(swipe, in: app)
        XCTAssertTrue(swipe.isHittable)
        let trace = app.staticTexts["convenienceFixtureTrace"]
        XCTAssertTrue(trace.waitForExistence(timeout: 5), "A live dispatch observer is required before input")
        XCTAssertNotEqual(trace.label, "command:right", "The gesture must create a new dispatch result")
        let baseline = XCTAttachment(
            string: "Before drag: trace=\(trace.label), frame=\(trace.frame), pad=\(swipe.frame)")
        baseline.name = "Live trace and gesture frames before input"
        baseline.lifetime = .keepAlways
        add(baseline)
        attach(app, name: "Dark-largest-text-swipe-surface")
        let from = swipe.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5))
        let to = swipe.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: to)
        assertTrace("command:right", in: app)
        swipe.tap()
        assertTrace("command:select", in: app)
        reveal(toggle, in: app)
        XCTAssertEqual(toggle.label, "Use direction buttons")
        toggle.tap()
        let up = app.buttons["remote-up"]
        reveal(up, in: app, direction: .down)
        up.tap()
        assertTrace("command:up", in: app)
        XCTAssertGreaterThanOrEqual(up.frame.width, 44)
        XCTAssertGreaterThanOrEqual(up.frame.height, 44)
        attach(app, name: "Dark-large-text-buttons-fallback")
    }

    /// Hittability includes partially visible surfaces; a drag needs its full path below the bar.
    @MainActor private func revealGestureSurface(_ element: XCUIElement, in app: XCUIApplication) {
        let top = app.navigationBars.firstMatch.frame.maxY + 16
        // Keep the whole control above the home indicator without reserving unused Form footer space.
        let bottom = app.frame.maxY - 64
        for _ in 0..<12 {
            // Form rows below the viewport may not have an accessibility element yet.
            guard element.exists else {
                panGutter(in: app, upward: true)
                continue
            }
            let frame = element.frame
            if element.isHittable, frame.minY >= top, frame.maxY <= bottom { break }
            let upward = frame.maxY > bottom && frame.minY >= top
            panGutter(in: app, upward: upward)
        }
        XCTAssertTrue(element.isHittable)
        XCTAssertGreaterThanOrEqual(element.frame.minY, top)
        XCTAssertLessThanOrEqual(element.frame.maxY, bottom)
    }

    @MainActor private func panGutter(in app: XCUIApplication, upward: Bool) {
        // Stay inside the scroll view's 20pt content inset, outside interactive rows.
        // On a Pro Max, 10% of the screen lands on the navigation-mode picker.
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let from = origin.withOffset(CGVector(dx: 8, dy: app.frame.height * 0.7))
        let to = origin.withOffset(CGVector(dx: 8, dy: app.frame.height * (upward ? 0.45 : 0.9)))
        from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    private enum Direction { case up, down }
    /// Asks for hittability only once the element is fully between the bar and the screen bottom:
    /// XCTest throws ("activation point invalid") for an element scrolled under the bar.
    @MainActor private func isOnScreen(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        guard element.exists else { return false }
        let frame = element.frame
        guard !frame.isEmpty else { return false }
        let top =
            app.navigationBars.firstMatch.exists ? app.navigationBars.firstMatch.frame.maxY : app.frame.minY
        return frame.minY >= top && frame.maxY <= app.frame.maxY
    }
    @MainActor private func reveal(
        _ element: XCUIElement, in app: XCUIApplication, direction: Direction = .up
    ) {
        for _ in 0..<12 where !isOnScreen(element, in: app) {
            // Once the element exists, scroll toward it rather than in the starting direction.
            let upward = element.exists ? element.frame.midY > app.frame.midY : direction == .up
            panGutter(in: app, upward: upward)
        }
        XCTAssertTrue(element.waitForExistence(timeout: 5))
        // Scrolling settles asynchronously on loaded hosted runners. If the element is still not
        // on screen and hittable, nudge it toward the middle of the screen and wait again.
        for _ in 0..<3 {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if isOnScreen(element, in: app), element.isHittable { return }
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            }
            panGutter(in: app, upward: element.frame.midY > app.frame.midY)
        }
        XCTFail("\(element.identifier) never became hittable after scrolling settled")
    }
    @MainActor private func launch(
        brand: String = "samsung", contentSizeCategory: String = "UICTContentSizeCategoryL",
        extra: [String] = []
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments =
            [
                "-ui-testing-in-memory-store", "-ui-testing-conveniences", "-convenience-\(brand)",
                "-UIPreferredContentSizeCategoryName", contentSizeCategory,
            ] + extra
        app.launch()
        XCTAssertTrue(app.navigationBars["Remote"].waitForExistence(timeout: 5))
        return app
    }
    @MainActor private func openMore(_ app: XCUIApplication) {
        let more = app.buttons["remoteMoreControls"]
        reveal(more, in: app)
        more.tap()
        XCTAssertTrue(app.navigationBars["More Controls"].waitForExistence(timeout: 5))
    }
    @MainActor private func backToRemote(_ app: XCUIApplication) {
        app.navigationBars["More Controls"].buttons["Remote"].tap()
        XCTAssertTrue(app.navigationBars["Remote"].waitForExistence(timeout: 5))
    }
    @MainActor private func assertTrace(_ value: String, in app: XCUIApplication) {
        let predicate = NSPredicate(format: "label == %@", value)
        let trace = app.staticTexts["convenienceFixtureTrace"]
        let condition = expectation(for: predicate, evaluatedWith: trace)
        // Hosted runners can take several seconds to project a dispatch under load.
        let result = XCTWaiter.wait(for: [condition], timeout: 10)
        if result != .completed {
            let state = trace.exists ? "label=\(trace.label), frame=\(trace.frame)" : "observer missing"
            let diagnostic = XCTAttachment(string: "Expected \(value); \(state)\n\(app.debugDescription)")
            diagnostic.name = "Dispatch observer failure and application hierarchy"
            diagnostic.lifetime = .keepAlways
            add(diagnostic)
            attach(app, name: "Dispatch observer failure screenshot")
        }
        XCTAssertEqual(result, .completed, "Expected actual dispatch \(value)")
    }
    @MainActor private func attach(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
