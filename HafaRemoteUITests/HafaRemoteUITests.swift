import XCTest

/// End-to-end checks for the first-launch Hafa Remote experience.
final class HafaRemoteUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testDiscoveryRejectsReusedAddressAndFindsTheSelectedTVAgain() {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-discovery-address-reuse")
        app.launch()

        let addTV = app.buttons["addTVButton"]
        XCTAssertTrue(addTV.waitForExistence(timeout: 5))
        addTV.tap()
        let candidate = app.buttons["discoveredTVButton"]
        XCTAssertTrue(candidate.waitForExistence(timeout: 5))
        candidate.tap()

        let recovery = app.buttons["Find TVs Again"]
        for _ in 0..<4 where !recovery.isHittable { panSetupGutter(in: app, upward: true) }
        XCTAssertTrue(recovery.isHittable)
        let error = app.staticTexts["setupErrorMessage"]
        XCTAssertTrue(error.exists)
        XCTAssertTrue(error.label.contains("A different TV is using the remembered address"))
        XCTAssertFalse(app.buttons["myTVsButton"].exists)
        recovery.tap()

        XCTAssertTrue(error.waitForNonExistence(timeout: 5))
        for _ in 0..<4 where !candidate.isHittable { panSetupGutter(in: app, upward: false) }
        XCTAssertTrue(candidate.isHittable)
        candidate.tap()
        // The TV name in the remote's header is also the switcher.
        let remoteName = app.buttons["myTVsButton"]
        XCTAssertTrue(remoteName.waitForExistence(timeout: 5))
        XCTAssertEqual(remoteName.label, "Living Room TV")
    }

    /// Verifies that the primary empty-state action remains discoverable and opens setup.
    @MainActor
    func testEmptyStateOpensTVSetup() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-discovery-result")
        app.launch()

        XCTAssertTrue(app.navigationBars["Hafa Remote"].waitForExistence(timeout: 5))

        let addButton = app.buttons["addTVButton"]
        XCTAssertTrue(addButton.waitForExistence(timeout: 5))
        XCTAssertTrue(addButton.isHittable)
        addButton.tap()

        XCTAssertTrue(app.navigationBars["Add TV"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["tvIPAddressField"].exists)

        let discoveredTV = app.buttons["discoveredTVButton"]
        XCTAssertTrue(discoveredTV.waitForExistence(timeout: 5))
        XCTAssertTrue(discoveredTV.isHittable)
        XCTAssertTrue(discoveredTV.label.contains("Living Room TV"))

        let manualSetup = app.buttons["manualSetupButton"]
        XCTAssertTrue(manualSetup.waitForExistence(timeout: 5))
        manualSetup.tap()
        let addressField = app.textFields["tvIPAddressField"]
        for _ in 0..<3 where !addressField.exists {
            app.swipeUp()
        }
        XCTAssertTrue(addressField.waitForExistence(timeout: 5))

        let connectButton = app.buttons["connectToTVButton"]
        XCTAssertTrue(connectButton.waitForExistence(timeout: 5))
        XCTAssertFalse(connectButton.isEnabled)
    }

    /// Help is available before pairing and explains a wired TV on the home network.
    @MainActor
    func testFirstLaunchHelpExplainsLocalNetworkAndPairing() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-discovery-result")
        app.launch()

        let help = app.buttons["homeHelpButton"]
        XCTAssertTrue(help.waitForExistence(timeout: 5))
        XCTAssertTrue(help.isHittable)
        help.tap()
        let tvHelp = app.buttons["supportTVHelpButton"]
        XCTAssertTrue(tvHelp.waitForExistence(timeout: 5))
        tvHelp.tap()
        XCTAssertTrue(app.navigationBars["Help & About"].waitForExistence(timeout: 5))
        XCTAssertTrue(
            app.staticTexts[
                "Connect this iPhone to home Wi-Fi. Your TV can use Wi-Fi or Ethernet on the same network."
            ].exists
        )
        let sonyGuidance = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Enter the six-character code shown on the TV.")
        ).firstMatch
        for _ in 0..<4 where !sonyGuidance.exists {
            app.swipeUp()
        }
        XCTAssertTrue(sonyGuidance.waitForExistence(timeout: 5))
        app.navigationBars["Help & About"].buttons["Done"].tap()
        XCTAssertTrue(app.buttons["openOfflineDemoButton"].waitForExistence(timeout: 5))
        app.navigationBars["Help"].buttons["Done"].tap()
        XCTAssertTrue(app.buttons["addTVButton"].isHittable)
        app.buttons["addTVButton"].tap()
        let setupHelp = app.buttons["setupHelpButton"]
        XCTAssertTrue(setupHelp.waitForExistence(timeout: 5))
        setupHelp.tap()
        XCTAssertTrue(app.navigationBars["Help & About"].waitForExistence(timeout: 5))
    }

    /// The distinct playback controls dispatch independent commands without inferred playback state.
    @MainActor
    func testSeparatePlayAndPauseSendTheirOwnCommands() throws {
        let app = launchRemoteHarness()
        for command in ["play", "pause"] {
            let button = app.buttons["remote-\(command)"]
            XCTAssertTrue(button.waitForExistence(timeout: 5))
            for _ in 0..<6 where !button.isHittable {
                app.swipeUp()
            }
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
            button.tap()
            let sent = expectation(
                for: NSPredicate(format: "label == %@", command),
                evaluatedWith: app.staticTexts["lastRemoteCommand"]
            )
            wait(for: [sent], timeout: 5)
        }
    }

    /// No-result discovery remains understandable and preserves a manual recovery path.
    @MainActor
    func testDiscoveryNoResultsOffersRetryAndManualFallback() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-discovery-retry")
        app.launch()

        let addButton = app.buttons["addTVButton"]
        XCTAssertTrue(addButton.waitForExistence(timeout: 5))
        addButton.tap()

        XCTAssertTrue(app.staticTexts["No TVs ready to pair"].waitForExistence(timeout: 5))
        let scanAgain = app.buttons["scanAgainButton"]
        XCTAssertTrue(scanAgain.waitForExistence(timeout: 5))
        XCTAssertTrue(scanAgain.isHittable)
        scanAgain.tap()

        let discoveredTV = app.buttons["discoveredTVButton"]
        XCTAssertTrue(discoveredTV.waitForExistence(timeout: 5))
        XCTAssertTrue(discoveredTV.label.contains("Living Room TV"))

        let manualSetup = app.buttons["manualSetupButton"]
        XCTAssertTrue(manualSetup.waitForExistence(timeout: 5))
        manualSetup.tap()
        let addressField = app.textFields["tvIPAddressField"]
        for _ in 0..<3 where !addressField.exists {
            app.swipeUp()
        }
        XCTAssertTrue(addressField.waitForExistence(timeout: 5))
    }

    /// Failed resolution remains visible until a fresh scan recovers the candidate.
    @MainActor
    func testUnresolvedVizioExplainsFailureAndFreshScanRecovers() throws {
        assertVizioDiscoveryRecovery(
            launchArgument: "-ui-testing-discovery-issues",
            detailText: "connection details could not be read")
    }

    /// An advertisement without a completed resolution must not be described as no TV found.
    @MainActor
    func testAdvertisedVizioWithoutResolutionShowsRecoveryDetails() throws {
        assertVizioDiscoveryRecovery(
            launchArgument: "-ui-testing-discovery-advertised",
            detailText: "A TV announced itself, but setup did not finish")
    }

    @MainActor
    private func assertVizioDiscoveryRecovery(launchArgument: String, detailText: String) {
        let app = makeApplication()
        app.launchArguments.append(launchArgument)
        app.launch()
        app.buttons["addTVButton"].tap()
        XCTAssertTrue(app.staticTexts["tvBuildSupportDescription"].waitForExistence(timeout: 5))
        let detail = app.descendants(matching: .any)["discoveryDetail-vizio"].firstMatch
        for _ in 0..<5 where !detail.isHittable { panSetupGutter(in: app, upward: true) }
        XCTAssertTrue(detail.exists)
        XCTAssertTrue(detail.label.contains(detailText))
        XCTAssertTrue(
            app.staticTexts.matching(
                NSPredicate(format: "label BEGINSWITH %@", "Check the search details below.")
            ).firstMatch.exists)
        let scan = app.buttons["scanAgainButton"]
        for _ in 0..<5 where !scan.isHittable { panSetupGutter(in: app, upward: false) }
        XCTAssertTrue(scan.isHittable)
        scan.tap()
        XCTAssertTrue(app.buttons["discoveredTVButton"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["discoveredTVButton"].label.contains("Vizio"))
        XCTAssertTrue(detail.label.contains("TV found."))
    }

    /// Returning to Wi-Fi finds the TV without reentering its address or tapping Scan Again.
    @MainActor
    func testWiFiReturnAutomaticallyDiscoversVizio() throws {
        let app = makeApplication()
        app.launchArguments += ["-ui-testing-wifi-recovery", "-ui-testing-wifi-offline"]
        app.launch()
        app.buttons["addTVButton"].tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["setupWiFiRecovery"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["wifiFixtureScans"].label, "0")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Wi-Fi unavailable waits for automatic recovery"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        XCTAssertFalse(app.buttons["discoveredTVButton"].exists)
        app.buttons["wifiFixtureRestore"].tap()
        let tv = app.buttons["discoveredTVButton"]
        XCTAssertTrue(tv.waitForExistence(timeout: 5))
        XCTAssertTrue(tv.label.contains("Vizio"))
        XCTAssertEqual(app.staticTexts["wifiFixtureScans"].label, "1")
        app.buttons["wifiFixtureRestore"].tap()
        XCTAssertEqual(app.staticTexts["wifiFixtureScans"].label, "1")
        XCTAssertFalse(app.descendants(matching: .any)["setupWiFiRecovery"].firstMatch.exists)
    }

    /// Returning from Settings or another app rechecks discovery without a Wi-Fi status change.
    @MainActor
    func testSetupForegroundReturnAutomaticallyRescans() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-wifi-recovery")
        app.launch()
        app.buttons["addTVButton"].tap()
        XCTAssertTrue(app.buttons["discoveredTVButton"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["wifiFixtureScans"].label, "1")
        XCUIDevice.shared.press(.home)
        app.activate()
        let count = app.staticTexts["wifiFixtureScans"]
        expectation(for: NSPredicate(format: "label == %@", "2"), evaluatedWith: count)
        waitForExpectations(timeout: 5)
        XCTAssertTrue(app.buttons["discoveredTVButton"].exists)
    }

    /// A found Sony remains selectable while the bounded search continues for Vizio.
    @MainActor
    func testEarlySonyResultKeepsSearchProgressVisible() throws {
        let app = makeApplication()
        app.launchArguments += [
            "-ui-testing-wifi-recovery", "-ui-testing-wifi-partial", "-ui-testing-wifi-advertised",
            "-ui-testing-wifi-hold",
        ]
        app.launch()
        app.buttons["addTVButton"].tap()
        let tv = app.buttons["discoveredTVButton"]
        XCTAssertTrue(tv.waitForExistence(timeout: 5))
        XCTAssertTrue(tv.isEnabled)
        XCTAssertTrue(tv.label.contains("Sony"))
        XCTAssertTrue(app.descendants(matching: .any)["additionalTVSearchProgress"].firstMatch.exists)
        XCTAssertFalse(app.buttons["scanAgainButton"].exists)
        app.buttons["wifiFixtureFinish"].tap()
        XCTAssertTrue(app.buttons["scanAgainButton"].waitForExistence(timeout: 5))
        let detail = app.descendants(matching: .any)["discoveryDetail-vizio"].firstMatch
        for _ in 0..<4 where !detail.isHittable { panSetupGutter(in: app, upward: true) }
        XCTAssertTrue(detail.label.contains("A TV announced itself"))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Partial discovery preserves missing Vizio guidance"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    /// Missing Vizio guidance and explicit rescan remain available beside a healthy Sony.
    @MainActor
    func testPartialResultsCanRescanForMissingVizio() throws {
        for advertised in [false, true] {
            let app = makeApplication()
            app.launchArguments += ["-ui-testing-wifi-recovery", "-ui-testing-wifi-partial"]
            if advertised { app.launchArguments.append("-ui-testing-wifi-advertised") }
            app.launch()
            app.buttons["addTVButton"].tap()
            XCTAssertTrue(app.buttons["discoveredTVButton"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["discoveredTVButton"].label.contains("Sony"))
            let detail = app.descendants(matching: .any)["discoveryDetail-vizio"].firstMatch
            for _ in 0..<4 where !detail.isHittable { panSetupGutter(in: app, upward: true) }
            XCTAssertTrue(detail.exists)
            XCTAssertTrue(
                detail.label.contains(advertised ? "A TV announced itself" : "Not found during this search"))
            let scan = app.buttons["scanAgainButton"]
            for _ in 0..<4 where !scan.isHittable { panSetupGutter(in: app, upward: false) }
            scan.tap()
            let vizio = app.buttons.matching(
                NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "discoveredTVButton", "Vizio")
            ).firstMatch
            XCTAssertTrue(vizio.waitForExistence(timeout: 5))
            XCTAssertEqual(app.buttons.matching(identifier: "discoveredTVButton").count, 2)
            app.terminate()
        }
    }

    /// A path hint never clears entered PIN digits or starts a competing discovery scan.
    @MainActor
    func testWiFiHintsPreserveVizioPINEntry() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-wifi-recovery")
        app.launch()
        app.buttons["addTVButton"].tap()
        let tv = app.buttons["discoveredTVButton"]
        XCTAssertTrue(tv.waitForExistence(timeout: 5))
        tv.tap()
        let code = app.textFields["vizioPairingCodeField"]
        XCTAssertTrue(code.waitForExistence(timeout: 5))
        code.tap()
        code.typeText("12")
        app.buttons["wifiFixtureDisconnect"].tap()
        app.buttons["wifiFixtureRestore"].tap()
        XCTAssertEqual(code.value as? String, "12")
        XCTAssertEqual(app.staticTexts["wifiFixtureScans"].label, "1")
        XCTAssertFalse(app.descendants(matching: .any)["discoveryDetail-vizio"].firstMatch.exists)
        code.tap()
        code.typeText("34")
        let submit = app.buttons["submitVizioPairingCodeButton"]
        waitForPairingEntry(code, value: "1234", submit: submit)
        submit.tap()
        let connection = app.staticTexts["wifiFixtureConnection"]
        expectation(for: NSPredicate(format: "label == %@", "Connected"), evaluatedWith: connection)
        waitForExpectations(timeout: 5)
    }

    @MainActor
    func testInternalManualSetupOffersOlderVizioConnection() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-discovery-empty")
        app.launch()
        app.buttons["addTVButton"].tap()
        let manual = app.buttons["manualSetupButton"]
        for _ in 0..<6 where !manual.isHittable { panSetupGutter(in: app, upward: true) }
        XCTAssertTrue(manual.isHittable)
        manual.tap()
        let picker = app.buttons["manualTVBrandPicker"]
        for _ in 0..<5 where !picker.isHittable { panSetupGutter(in: app, upward: true) }
        picker.tap()
        app.buttons["Vizio"].tap()
        let legacy = app.switches["manualVizioLegacyConnection"]
        for _ in 0..<5 where !legacy.isHittable { panSetupGutter(in: app, upward: true) }
        XCTAssertTrue(legacy.isHittable)
        XCTAssertEqual(legacy.value as? String, "0")
        // Native Form toggles expose a full-row AX element; tap the switch thumb.
        legacy.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        expectation(for: NSPredicate(format: "value == %@", "1"), evaluatedWith: legacy)
        waitForExpectations(timeout: 5)
        XCTAssertEqual(legacy.value as? String, "1")
        XCTAssertTrue(app.textFields["tvIPAddressField"].exists)
    }

    /// Persisted discovery aliases must carry authenticated identity into deliberate saved-TV repair.
    @MainActor
    func testUniqueSavedSonyAliasRequiresScopedManagementAfterRejection() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-saved-sony-alias")
        app.launch()
        let candidate = app.buttons["discoveredTVButton"]
        XCTAssertTrue(candidate.waitForExistence(timeout: 5))
        candidate.tap()
        assertSavedSonyManagement(app, expectedIdentity: "synthetic-authenticated-sony-a")
        XCTAssertEqual(app.staticTexts["sonyAssociationConnectionAttempts"].label, "1")
    }

    /// A collision cannot select or pair implicitly; a deliberate choice retains that record's identity.
    @MainActor
    func testCollidingSavedSonyAliasesRequireExplicitChoiceAndCancelDoesNotPair() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-colliding-sony-alias")
        app.launch()
        let candidate = app.buttons["discoveredTVButton"]
        XCTAssertTrue(candidate.waitForExistence(timeout: 5))
        candidate.tap()
        let study = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "Synthetic Study TV")
        ).firstMatch
        let den = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "Synthetic Den TV")
        ).firstMatch
        XCTAssertTrue(study.waitForExistence(timeout: 5))
        XCTAssertTrue(den.exists)
        let sheetCancel = app.sheets.buttons["Cancel"].firstMatch
        if sheetCancel.exists && sheetCancel.isHittable {
            sheetCancel.tap()
        } else {
            // iOS 26 presents a popover with outside-tap dismissal instead of a Cancel row.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        }
        XCTAssertTrue(study.waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["sonyAssociationConnectionAttempts"].label, "0")
        XCTAssertEqual(app.staticTexts["sonyAssociationExpectedIdentity"].label, "none")
        XCTAssertFalse(app.staticTexts["savedTVManagementRecoveryMessage"].exists)

        candidate.tap()
        XCTAssertTrue(study.waitForExistence(timeout: 5))
        study.tap()
        assertSavedSonyManagement(app, expectedIdentity: "synthetic-authenticated-sony-b")
        XCTAssertEqual(app.staticTexts["sonyAssociationConnectionAttempts"].label, "1")
    }

    /// The same real Sony rejection error remains a fresh-pair denial without saved identity.
    @MainActor
    func testFreshSonyRejectionRetainsManualDiscoveryRecovery() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-fresh-sony-rejection")
        app.launch()
        let candidate = app.buttons["discoveredTVButton"]
        XCTAssertTrue(candidate.waitForExistence(timeout: 5))
        candidate.tap()
        let error = app.staticTexts["setupErrorMessage"]
        XCTAssertTrue(error.waitForExistence(timeout: 3))
        XCTAssertTrue(error.label.contains("Sony pairing code was not accepted"))
        let manual = app.buttons["manualSetupButton"]
        for _ in 0..<6 where !manual.isHittable { panSetupGutter(in: app, upward: true) }
        XCTAssertTrue(manual.isHittable)
        manual.tap()
        XCTAssertEqual(manual.value as? String, "Expanded")
        let picker = app.buttons["manualTVBrandPicker"]
        for _ in 0..<5 where !picker.isHittable { panSetupGutter(in: app, upward: true) }
        XCTAssertTrue(picker.isHittable)
        XCTAssertTrue(picker.isEnabled)
        picker.tap()
        app.buttons["Sony"].tap()
        let address = app.textFields["tvIPAddressField"]
        for _ in 0..<5 where !address.isHittable { panSetupGutter(in: app, upward: true) }
        XCTAssertTrue(address.isHittable)
        XCTAssertTrue(address.isEnabled)
        XCTAssertFalse(app.staticTexts["savedTVManagementRecoveryMessage"].exists)
        XCTAssertEqual(app.staticTexts["sonyAssociationExpectedIdentity"].label, "none")
        XCTAssertEqual(app.staticTexts["sonyAssociationConnectionAttempts"].label, "1")
        XCTAssertEqual(app.staticTexts["sonyAssociationAddressBasedAttempts"].label, "0")
        XCTAssertEqual(app.staticTexts["sonyAssociationForgetAttempts"].label, "0")
    }

    @MainActor
    private func assertSavedSonyManagement(_ app: XCUIApplication, expectedIdentity: String) {
        let instruction = app.staticTexts["savedTVManagementRecoveryMessage"]
        XCTAssertTrue(instruction.waitForExistence(timeout: 3))
        XCTAssertTrue(instruction.label.contains("open My TVs"))
        XCTAssertTrue(instruction.label.contains("forget only this TV"))
        XCTAssertTrue(app.buttons["closeSetupForSavedTVManagement"].exists)
        XCTAssertEqual(app.staticTexts["sonyAssociationExpectedIdentity"].label, expectedIdentity)
        XCTAssertEqual(app.staticTexts["sonyAssociationAddressBasedAttempts"].label, "0")
        XCTAssertEqual(app.staticTexts["sonyAssociationForgetAttempts"].label, "0")
        XCTAssertFalse(app.buttons["manualSetupButton"].exists)
        XCTAssertFalse(app.buttons["forgetPairingButton"].exists)
        XCTAssertFalse(app.textFields["tvIPAddressField"].exists)
    }

    /// Sony discovery stays address-free and uses the short code shown on the TV.
    @MainActor
    func testSonyPairingCodeFlow() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-sony-pairing")
        app.launch()

        let addButton = app.buttons["addTVButton"]
        XCTAssertTrue(addButton.waitForExistence(timeout: 5))
        addButton.tap()

        let discoveredTV = app.buttons["discoveredTVButton"]
        XCTAssertTrue(discoveredTV.waitForExistence(timeout: 5))
        XCTAssertTrue(discoveredTV.label.contains("Sony"))
        discoveredTV.tap()

        let codeField = app.textFields["sonyPairingCodeField"]
        XCTAssertTrue(codeField.waitForExistence(timeout: 5))
        let submit = app.buttons["submitSonyPairingCodeButton"]
        XCTAssertTrue(submit.waitForExistence(timeout: 5))
        XCTAssertFalse(submit.isEnabled)

        codeField.tap()
        codeField.typeText("A1B2C3")
        waitForPairingEntry(codeField, value: "A1B2C3", submit: submit)
        submit.tap()

        let connectionStatus = app.staticTexts["remoteConnectionStatus"]
        XCTAssertTrue(connectionStatus.waitForExistence(timeout: 5))
        XCTAssertEqual(connectionStatus.label, "Connected")
        XCTAssertFalse(app.buttons["remote-keyboard"].exists)
    }

    /// Vizio discovery stays address-free and uses the four-digit PIN shown on the TV.
    @MainActor
    func testVizioPairingPINFlow() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-vizio-pairing")
        app.launch()

        let addButton = app.buttons["addTVButton"]
        XCTAssertTrue(addButton.waitForExistence(timeout: 5))
        addButton.tap()

        let discoveredTV = app.buttons["discoveredTVButton"]
        XCTAssertTrue(discoveredTV.waitForExistence(timeout: 5))
        XCTAssertTrue(discoveredTV.label.contains("Vizio"))
        discoveredTV.tap()

        let codeField = app.textFields["vizioPairingCodeField"]
        XCTAssertTrue(codeField.waitForExistence(timeout: 5))
        let submit = app.buttons["submitVizioPairingCodeButton"]
        XCTAssertTrue(submit.waitForExistence(timeout: 5))
        XCTAssertFalse(submit.isEnabled)

        codeField.tap()
        codeField.typeText("1234")
        waitForPairingEntry(codeField, value: "1234", submit: submit)
        submit.tap()

        let connectionStatus = app.staticTexts["remoteConnectionStatus"]
        XCTAssertTrue(connectionStatus.waitForExistence(timeout: 5))
        XCTAssertEqual(connectionStatus.label, "Connected")
        XCTAssertFalse(app.buttons["remote-keyboard"].exists)
    }

    /// Repairing a rejected saved Vizio pairing preserves its brand-specific PIN flow.
    @MainActor
    func testVizioSavedPairingRepairPreservesPINFlow() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-vizio-pairing-repair")
        app.launch()

        let forget = app.buttons["forgetPairingButton"]
        for _ in 0..<6 where !forget.exists || !forget.isHittable {
            panSetupGutter(in: app, upward: true)
        }
        XCTAssertTrue(forget.waitForExistence(timeout: 5))
        XCTAssertTrue(forget.isHittable)
        XCTAssertGreaterThanOrEqual(forget.frame.height, 44)
        XCTAssertGreaterThanOrEqual(forget.frame.width, 44)
        forget.tap()
        XCTAssertTrue(forget.waitForNonExistence(timeout: 3))

        let codeField = app.textFields["vizioPairingCodeField"]
        for _ in 0..<6 where !codeField.isHittable {
            panSetupGutter(in: app, upward: false)
        }
        XCTAssertTrue(codeField.waitForExistence(timeout: 3))
        XCTAssertTrue(codeField.isHittable)
        codeField.tap()
        codeField.typeText("0000")

        let submit = app.buttons["submitVizioPairingCodeButton"]
        XCTAssertTrue(submit.waitForExistence(timeout: 5))
        waitForPairingEntry(codeField, value: "0000", submit: submit)
        submit.tap()

        let error = app.staticTexts["setupErrorMessage"]
        XCTAssertTrue(error.waitForExistence(timeout: 3))
        XCTAssertTrue(error.label.contains("Vizio PIN was not accepted"))
    }

    /// Saved televisions can be switched directly from My TVs without scanning again.
    @MainActor
    func testMyTVsSwitchesTheVisibleAndConnectedTarget() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-saved-tvs")
        app.launch()

        // The TV name in the header is also the switcher.
        let tvName = app.buttons["myTVsButton"]
        XCTAssertTrue(tvName.waitForExistence(timeout: 5))
        XCTAssertEqual(tvName.label, "Living Room TV")
        XCTAssertGreaterThanOrEqual(tvName.frame.width, 44)
        XCTAssertGreaterThanOrEqual(tvName.frame.height, 44)
        // Both the name line and the status line open the switcher.
        for line in [0.2, 0.85] {
            tvName.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: line)).tap()
            XCTAssertTrue(app.navigationBars["My TVs"].waitForExistence(timeout: 5))
            app.buttons["Done"].tap()
            XCTAssertTrue(app.navigationBars["My TVs"].waitForNonExistence(timeout: 5))
        }
        let status = app.staticTexts["remoteConnectionStatus"]
        expectation(
            for: NSPredicate(format: "label == 'Connected'"), evaluatedWith: status)
        waitForExpectations(timeout: 15)

        let myTVs = app.buttons["myTVsButton"]
        XCTAssertTrue(myTVs.waitForExistence(timeout: 5))
        myTVs.tap()
        XCTAssertTrue(app.navigationBars["My TVs"].waitForExistence(timeout: 5))

        let sideDoorTV = app.buttons["myTVRow-sony:fixture-sony"]
        XCTAssertTrue(sideDoorTV.waitForExistence(timeout: 5))
        sideDoorTV.tap()

        expectation(for: NSPredicate(format: "label == 'Connecting'"), evaluatedWith: status)
        waitForExpectations(timeout: 5)
        expectation(for: NSPredicate(format: "label == 'Side Door TV'"), evaluatedWith: tvName)
        waitForExpectations(timeout: 5)
        expectation(
            for: NSPredicate(format: "label == 'Connected'"), evaluatedWith: status)
        waitForExpectations(timeout: 15)
    }

    /// Returning from another app reconnects the saved TV without user intervention.
    @MainActor
    func testSavedTVReconnectsAfterBackgroundReturn() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-saved-tvs")
        app.launchArguments.append("-ui-testing-saved-tv-lifecycle")
        app.launch()

        let status = app.staticTexts["remoteConnectionStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        expectation(
            for: NSPredicate(format: "label == 'Connected'"), evaluatedWith: status)
        waitForExpectations(timeout: 15)
        let completedConnections = app.staticTexts["savedTVCompletedConnections"]
        XCTAssertTrue(completedConnections.waitForExistence(timeout: 5))
        XCTAssertEqual(completedConnections.label, "1")

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(
            app.wait(for: .runningBackground, timeout: 5)
                || app.wait(for: .runningBackgroundSuspended, timeout: 3),
            "Home must background the app, whether iOS has suspended it yet or not"
        )
        let activationStarted = Date()
        app.activate()
        let activationDuration = Date().timeIntervalSince(activationStarted)

        let recovery = app.descendants(matching: .any)["automaticReconnectStatus"]
        // This fixture's reconnect takes six seconds, longer than the three-second quiet window.
        // Returning must start a fresh window: no recovery card in the first moments back, even
        // though the session went offline in the background. Only measurable when activation
        // itself returned quickly.
        if activationDuration < 1 {
            let quietUntil = activationStarted.addingTimeInterval(2)
            while Date() < quietUntil {
                XCTAssertFalse(
                    app.buttons["retryConnectionButton"].exists, "Recovery appeared at once after returning")
                XCTAssertFalse(recovery.exists, "Recovery appeared at once after returning")
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            }
            // The window is real, not a hidden card: recovery shows once the reconnect is slow.
            XCTAssertTrue(
                recovery.waitForExistence(timeout: 4), "Recovery never appeared for a slow reconnect")
        } else {
            let skipped = XCTAttachment(
                string:
                    "Activation took \(activationDuration) s; quiet-window timing not measurable on this run")
            skipped.lifetime = .keepAlways
            add(skipped)
        }
        XCTAssertTrue(recovery.waitForNonExistence(timeout: 10))
        expectation(
            for: NSPredicate(format: "label == '2'"),
            evaluatedWith: completedConnections
        )
        waitForExpectations(timeout: 10)
        expectation(
            for: NSPredicate(format: "label == 'Connected'"), evaluatedWith: status)
        waitForExpectations(timeout: 5)
        let select = app.buttons["remote-select"]
        XCTAssertTrue(select.waitForExistence(timeout: 5))
        XCTAssertTrue(select.isEnabled)
    }

    /// TV names and rooms remain editable from the visible saved-TV library.
    @MainActor
    func testMyTVsEditsNameAndRoom() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-saved-tvs")
        app.launch()

        XCTAssertTrue(app.buttons["myTVsButton"].waitForExistence(timeout: 5))
        app.buttons["myTVsButton"].tap()
        let manage = app.buttons["manageMyTV-samsung:fixture-samsung"]
        XCTAssertTrue(manage.waitForExistence(timeout: 5))
        manage.tap()
        let edit = app.buttons["Edit Name & Room"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        edit.tap()

        let name = app.textFields["savedTVNameField"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        replaceText(in: name, with: "Den TV")
        let room = app.textFields["savedTVRoomField"]
        replaceText(in: room, with: "Den")
        app.buttons["saveTVEditsButton"].tap()

        XCTAssertTrue(app.staticTexts["Den TV"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Den · Samsung · Q70AA"].exists)
    }

    /// Forget is deliberate and removes the selected local library row.
    @MainActor
    func testMyTVsForgetsTVAfterConfirmation() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-saved-tvs")
        app.launch()

        XCTAssertTrue(app.buttons["myTVsButton"].waitForExistence(timeout: 5))
        app.buttons["myTVsButton"].tap()
        let manage = app.buttons["manageMyTV-sony:fixture-sony"]
        XCTAssertTrue(manage.waitForExistence(timeout: 5))
        manage.tap()
        app.buttons["Forget TV"].tap()
        XCTAssertTrue(app.staticTexts["Forget Side Door TV?"].waitForExistence(timeout: 5))
        app.buttons["Forget"].tap()

        let forgottenRow = app.buttons["myTVRow-sony:fixture-sony"]
        let removed = expectation(
            for: NSPredicate(format: "exists == false"),
            evaluatedWith: forgottenRow
        )
        wait(for: [removed], timeout: 5)
        XCTAssertTrue(app.buttons["myTVRow-samsung:fixture-samsung"].exists)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.staticTexts["Connected"].waitForExistence(timeout: 5))
    }

    /// Forgetting the active TV skips malformed records and connects a usable fallback.
    @MainActor
    func testMyTVsForgetSelectedSkipsMalformedFallback() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-saved-tvs")
        app.launch()

        XCTAssertTrue(app.buttons["myTVsButton"].waitForExistence(timeout: 5))
        app.buttons["myTVsButton"].tap()
        let manage = app.buttons["manageMyTV-samsung:fixture-samsung"]
        XCTAssertTrue(manage.waitForExistence(timeout: 5))
        manage.tap()
        app.buttons["Forget TV"].tap()
        app.buttons["Forget"].tap()

        let sonyRow = app.buttons["myTVRow-sony:fixture-sony"]
        XCTAssertTrue(sonyRow.waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        expectation(
            for: NSPredicate(format: "label == 'Side Door TV'"), evaluatedWith: app.buttons["myTVsButton"])
        waitForExpectations(timeout: 5)
        let status = app.staticTexts["remoteConnectionStatus"]
        expectation(
            for: NSPredicate(format: "label == 'Connected'"), evaluatedWith: status)
        waitForExpectations(timeout: 15)
    }

    /// Add TV remains a prominent action from the saved-TV library.
    @MainActor
    func testMyTVsOpensAddTV() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-saved-tvs")
        app.launch()

        XCTAssertTrue(app.buttons["myTVsButton"].waitForExistence(timeout: 5))
        app.buttons["myTVsButton"].tap()
        let addTV = app.buttons["addTVFromLibraryButton"]
        XCTAssertTrue(addTV.waitForExistence(timeout: 5))
        addTV.tap()

        XCTAssertTrue(app.navigationBars["Add TV"].waitForExistence(timeout: 3))
    }

    /// Control Center setup is discoverable and explains the privacy boundary.
    @MainActor
    func testMyTVsExplainsControlCenterAccess() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-saved-tvs")
        app.launch()

        XCTAssertTrue(app.buttons["myTVsButton"].waitForExistence(timeout: 5))
        app.buttons["myTVsButton"].tap()
        let help = app.buttons["controlCenterHelpButton"]
        for _ in 0..<3 where !help.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(help.waitForExistence(timeout: 5))
        help.tap()

        XCTAssertTrue(app.navigationBars["Help & About"].waitForExistence(timeout: 5))
        XCTAssertTrue(
            app.staticTexts["Step 1. Open Control Center, then touch and hold an empty area."].exists)
        let privacyBoundary = app.staticTexts["The control only opens Hafa Remote."]
        for _ in 0..<3 where !privacyBoundary.exists {
            app.swipeUp()
        }
        XCTAssertTrue(privacyBoundary.waitForExistence(timeout: 5))
        let noAccount = app.staticTexts["No account, cloud sync, ads, tracking, or subscription."]
        for _ in 0..<3 where !noAccount.exists {
            app.swipeUp()
        }
        XCTAssertTrue(noAccount.waitForExistence(timeout: 5))
    }

    /// A malformed saved endpoint remains visible and manageable instead of stranding the user.
    @MainActor
    func testMyTVsRemainsAvailableForMalformedSavedTV() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-malformed-saved-tv")
        app.launch()

        let myTVs = app.buttons["myTVsButton"]
        XCTAssertTrue(myTVs.waitForExistence(timeout: 5))
        XCTAssertTrue(myTVs.isHittable)
        myTVs.tap()

        XCTAssertTrue(app.staticTexts["Needs Setup"].waitForExistence(timeout: 5))
        let manage = app.buttons["manageMyTV-samsung:fixture-malformed"]
        XCTAssertTrue(manage.exists)
        manage.tap()
        app.buttons["Forget TV"].tap()
        app.buttons["Forget"].tap()

        let malformedRow = app.buttons["myTVRow-samsung:fixture-malformed"]
        let removed = expectation(
            for: NSPredicate(format: "exists == false"),
            evaluatedWith: malformedRow
        )
        wait(for: [removed], timeout: 5)
    }

    /// Runs separately from the deterministic gate against the powered-on household TV.
    @MainActor
    func testHardwareDiscoveryFindsSamsungTV() throws {
        #if targetEnvironment(simulator)
            throw XCTSkip("Requires an iPhone and a powered-on Samsung TV on the same Wi-Fi network.")
        #else
            let app = XCUIApplication()
            let permissionMonitor = addUIInterruptionMonitor(
                withDescription: "Local Network permission"
            ) { alert in
                let allowButton = alert.buttons["Allow"]
                guard allowButton.exists else { return false }
                allowButton.tap()
                return true
            }
            defer { removeUIInterruptionMonitor(permissionMonitor) }

            app.launch()

            let addButton = app.buttons["addTVButton"]
            if addButton.waitForExistence(timeout: 5) {
                addButton.tap()
            } else {
                let existingConnection = app.staticTexts["remoteConnectionStatus"]
                XCTAssertTrue(
                    existingConnection.waitForExistence(timeout: 10),
                    "Expected either first-run setup or an already paired Q70AA."
                )
                XCTAssertTrue(
                    existingConnection.label == "Connected",
                    "Expected a connected session; protocol power evidence may be unavailable."
                )
                let myTVs = app.buttons["myTVsButton"]
                XCTAssertTrue(myTVs.waitForExistence(timeout: 5))
                myTVs.tap()
                XCTAssertTrue(app.navigationBars["My TVs"].waitForExistence(timeout: 5))
                let addFromLibrary = app.buttons["addTVFromLibraryButton"]
                XCTAssertTrue(addFromLibrary.waitForExistence(timeout: 5))
                addFromLibrary.tap()
            }

            // XCTest invokes interruption monitors on the next interaction if iOS presents a prompt.
            app.navigationBars["Add TV"].tap()
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            let localNetworkAllow = springboard.buttons["Allow"].firstMatch
            if localNetworkAllow.waitForExistence(timeout: 3) {
                localNetworkAllow.tap()
            }

            let discoveredTV = app.buttons["discoveredTVButton"]
            XCTAssertTrue(
                discoveredTV.waitForExistence(timeout: 15),
                "Expected a verified Samsung TV advertised over the local network."
            )
            XCTAssertTrue(discoveredTV.isHittable)
            XCTAssertTrue(
                discoveredTV.label.localizedCaseInsensitiveContains("Q70AA"),
                "Expected the household Q70AA model to be recognizable in the discovery row."
            )

            discoveredTV.tap()

            let connectionStatus = app.staticTexts["remoteConnectionStatus"]
            XCTAssertTrue(
                connectionStatus.waitForExistence(timeout: 60),
                "Expected physical approval to open the connected remote."
            )
            XCTAssertTrue(
                connectionStatus.label == "Connected",
                "Expected a connected session; protocol power evidence may be unavailable."
            )

            let select = app.buttons["remote-select"]
            XCTAssertTrue(select.waitForExistence(timeout: 5))
            XCTAssertTrue(select.isHittable)
            XCTAssertTrue(select.isEnabled)
            select.tap()

            app.terminate()
            app.launch()

            let restoredStatus = app.staticTexts["remoteConnectionStatus"]
            XCTAssertTrue(
                restoredStatus.waitForExistence(timeout: 20),
                "Expected the saved pairing to restore after relaunch."
            )
            XCTAssertTrue(
                restoredStatus.label == "Connected",
                "Expected a restored connected session; protocol power evidence may be unavailable."
            )
            let restoredSelect = app.buttons["remote-select"]
            XCTAssertTrue(restoredSelect.waitForExistence(timeout: 5))
            XCTAssertTrue(restoredSelect.isEnabled)
        #endif
    }

    /// Verifies that every MVP control remains discoverable and dispatches through the shared action.
    @MainActor
    func testRemoteControlSurfaceAndSelectCommand() throws {
        let app = launchRemoteHarness()

        XCTAssertTrue(app.staticTexts["remoteConnectionStatus"].waitForExistence(timeout: 5))

        let requiredCommands = [
            "up", "down", "left", "right", "select", "back", "home", "volumeDown", "mute",
            "volumeUp", "rewind", "play", "pause", "fastForward",
        ]
        for command in requiredCommands {
            let button = app.buttons["remote-\(command)"]
            XCTAssertTrue(button.waitForExistence(timeout: 5), "Missing \(command) control")
            for _ in 0..<6 where !button.isHittable {
                app.swipeUp()
            }
            for _ in 0..<6 where !button.isHittable {
                app.swipeDown()
            }
            XCTAssertTrue(button.isHittable, "Unreachable \(command) control")
            XCTAssertTrue(button.isEnabled, "Disabled \(command) control")
            XCTAssertGreaterThanOrEqual(button.frame.width, 44, "Narrow \(command) target")
            XCTAssertGreaterThanOrEqual(button.frame.height, 44, "Short \(command) target")
        }

        let select = app.buttons["remote-select"]
        XCTAssertTrue(select.waitForExistence(timeout: 5))
        for _ in 0..<6 where !select.isHittable {
            app.swipeDown()
        }
        XCTAssertTrue(select.isHittable, "Unreachable select control")
        select.tap()

        let commandOutput = app.staticTexts["lastRemoteCommand"]
        XCTAssertTrue(commandOutput.waitForExistence(timeout: 5))
        XCTAssertEqual(commandOutput.label, "select")
    }

    /// At standard text sizes every everyday control is on screen at once, with no scrolling.
    @MainActor
    func testEverydayRemoteFitsWithoutScrolling() throws {
        let app = launchRemoteHarness()
        XCTAssertTrue(app.buttons["remote-select"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.scrollViews.count, 0, "The remote should only scroll as a fallback")
        // The connection state is drawn as text, not only as an icon (toolbars default to icons).
        XCTAssertGreaterThan(app.staticTexts["remoteConnectionStatus"].frame.width, 40)
        let barBottom = app.navigationBars.firstMatch.frame.maxY
        for identifier in [
            "remote-up", "remote-left", "remote-select", "remote-right", "remote-down", "remote-back",
            "remote-home", "remote-keyboard", "remote-rewind", "remote-play", "remote-pause",
            "remote-fastForward", "remote-volumeDown", "remote-volumeUp", "remote-mute", "remoteMoreControls",
        ] {
            let control = app.buttons[identifier]
            XCTAssertTrue(control.exists, identifier)
            XCTAssertTrue(control.isHittable, identifier)
            XCTAssertGreaterThanOrEqual(control.frame.minY, barBottom, identifier)
            XCTAssertLessThanOrEqual(control.frame.maxY, app.frame.maxY, identifier)
            XCTAssertGreaterThanOrEqual(control.frame.width, 44, identifier)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, identifier)
        }
        // Each half of the volume rocker takes the whole half, not a square in its middle.
        let volumeUp = app.buttons["remote-volumeUp"]
        XCTAssertGreaterThan(volumeUp.frame.width, 100)
        let commandOutput = app.staticTexts["lastRemoteCommand"]
        for (button, expected) in [(app.buttons["remote-volumeDown"], "volumeDown"), (volumeUp, "volumeUp")] {
            for edge in [0.08, 0.92] {
                app.buttons["remote-mute"].tap()
                button.coordinate(withNormalizedOffset: CGVector(dx: edge, dy: 0.5)).tap()
                let delivered = expectation(
                    for: NSPredicate(format: "label == %@", expected), evaluatedWith: commandOutput)
                wait(for: [delivered], timeout: 5)
            }
        }
    }

    /// Each quarter of the circular pad, including its diagonal edges, sends its own direction.
    @MainActor
    func testCircularPadWedgesSendTheirDirections() throws {
        let app = launchRemoteHarness()
        let pad = app.otherElements["remoteNavigationGroup"]
        XCTAssertTrue(pad.waitForExistence(timeout: 5))
        let commandOutput = app.staticTexts["lastRemoteCommand"]
        let taps: [(CGVector, String)] = [
            (CGVector(dx: 0.5, dy: 0.12), "up"),
            (CGVector(dx: 0.88, dy: 0.5), "right"),
            (CGVector(dx: 0.5, dy: 0.88), "down"),
            (CGVector(dx: 0.12, dy: 0.5), "left"),
            (CGVector(dx: 0.5, dy: 0.5), "select"),
            // Near the up/left boundary, closer to up.
            (CGVector(dx: 0.32, dy: 0.2), "up"),
            // Near the down/right boundary, closer to right.
            (CGVector(dx: 0.82, dy: 0.66), "right"),
        ]
        for (offset, expected) in taps {
            app.buttons["remote-mute"].tap()
            pad.coordinate(withNormalizedOffset: offset).tap()
            let delivered = expectation(
                for: NSPredicate(format: "label == %@", expected), evaluatedWith: commandOutput)
            wait(for: [delivered], timeout: 5)
        }
    }

    /// Power is destructive and must never send from an accidental tap.
    @MainActor
    func testPowerRequiresConfirmation() throws {
        let app = launchRemoteHarness()
        let power = app.buttons["remote-powerOff"]
        XCTAssertTrue(power.waitForExistence(timeout: 5))
        power.tap()

        XCTAssertTrue(app.staticTexts["Turn off Living Room TV?"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Turn Off"].exists)

        app.buttons["Cancel"].tap()
        let commandOutput = app.staticTexts["lastRemoteCommand"]
        XCTAssertTrue(commandOutput.waitForExistence(timeout: 5))
        XCTAssertEqual(commandOutput.label, "none")
    }

    /// Confirmed power-off waits for the dedicated action before reporting delivery.
    @MainActor
    func testConfirmedPowerOffUsesDedicatedAction() throws {
        let app = launchRemoteHarness()
        let power = app.buttons["remote-powerOff"]
        XCTAssertTrue(power.waitForExistence(timeout: 5))
        power.tap()
        app.buttons["Turn Off"].tap()

        let commandOutput = app.staticTexts["lastRemoteCommand"]
        let powerOffRecorded = expectation(
            for: NSPredicate(format: "label == %@", "powerOff"),
            evaluatedWith: commandOutput
        )
        wait(for: [powerOffRecorded], timeout: 5)
    }

    /// A rejected power command stays visible instead of silently pretending the TV turned off.
    @MainActor
    func testPowerOffFailureIsVisible() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-remote-power-off-failure")
        app.launch()

        let power = app.buttons["remote-powerOff"]
        XCTAssertTrue(power.waitForExistence(timeout: 5))
        power.tap()
        app.buttons["Turn Off"].tap()

        XCTAssertTrue(app.staticTexts["Couldn’t Send Power Off"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Hafa Remote could not deliver power off."].exists)
        XCTAssertEqual(app.staticTexts["lastRemoteCommand"].label, "none")
    }

    /// The scrollable remote must remain usable at the largest accessibility text size.
    @MainActor
    func testRemoteSupportsLargestDynamicType() throws {
        let app = makeApplication(contentSizeCategory: "UICTContentSizeCategoryAccessibilityXXXL")
        app.launchArguments.append("-ui-testing-remote")
        app.launch()

        let dynamicTypeProbe = app.staticTexts["currentDynamicTypeSize"]
        XCTAssertTrue(dynamicTypeProbe.waitForExistence(timeout: 5))
        XCTAssertEqual(dynamicTypeProbe.label, "accessibility5")
        XCTAssertTrue(app.buttons["remote-powerOff"].waitForExistence(timeout: 5))
        let keyboard = app.buttons["remote-keyboard"]
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        for _ in 0..<6 where !keyboard.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(keyboard.isHittable)
        XCTAssertTrue(keyboard.isEnabled)
    }

    /// At the largest text size the volume rocker and Mute stay reachable, in order, on screen,
    /// and keep their semantic dispatch.
    @MainActor
    func testLargestDynamicTypeVolumeActionsRemainAlignedAndReachable() throws {
        let app = makeApplication(contentSizeCategory: "UICTContentSizeCategoryAccessibilityXXXL")
        app.launchArguments.append("-ui-testing-remote")
        app.launch()
        XCTAssertTrue(app.staticTexts["currentDynamicTypeSize"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["currentDynamicTypeSize"].label, "accessibility5")
        var previousMidX: CGFloat?
        for command in ["volumeDown", "volumeUp", "mute"] {
            let button = app.buttons["remote-\(command)"]
            XCTAssertTrue(button.waitForExistence(timeout: 5))
            for _ in 0..<12 {
                let top = app.navigationBars.firstMatch.frame.maxY + 8
                let bottom = app.frame.maxY - 8
                if button.isHittable && button.frame.minY >= top && button.frame.maxY <= bottom {
                    break
                }
                // Short bidirectional pans avoid skipping a tall accessibility row.
                let desiredCenter = (top + bottom) / 2
                let movement = min(180, max(-180, button.frame.midY - desiredCenter))
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.6))
                let end = app.coordinate(
                    withNormalizedOffset: CGVector(
                        dx: 0.1, dy: 0.6 - movement / app.frame.height
                    ))
                start.press(
                    forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.25)
            }
            if !button.isHittable {
                let blocked = XCTAttachment(screenshot: app.screenshot())
                blocked.name = "Unreachable large-type \(command)"
                blocked.lifetime = .keepAlways
                add(blocked)
            }
            XCTAssertTrue(button.isHittable)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
            XCTAssertGreaterThanOrEqual(button.frame.minX, app.frame.minX)
            XCTAssertLessThanOrEqual(button.frame.maxX, app.frame.maxX)
            if let previousMidX {
                XCTAssertGreaterThan(button.frame.midX, previousMidX)
            }
            previousMidX = button.frame.midX
            button.tap()
            let dispatched = expectation(
                for: NSPredicate(format: "label == %@", command),
                evaluatedWith: app.staticTexts["lastRemoteCommand"]
            )
            wait(for: [dispatched], timeout: 5)
        }
        // Place the complete group below the native bar for inspectable visual evidence.
        let down = app.buttons["remote-volumeDown"]
        let up = app.buttons["remote-volumeUp"]
        // An offscreen heading can have a clipped frame; anchor on the actual action target.
        let desiredDownY = app.navigationBars.firstMatch.frame.maxY + down.frame.height + 24
        let delta = desiredDownY - down.frame.minY
        if abs(delta) > 1 {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5))
            let endY = min(0.9, max(0.1, 0.5 + delta / app.frame.height))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: endY))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.25)
        }
        for _ in 0..<4 where down.frame.minY < app.navigationBars.firstMatch.frame.maxY + 8 {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.45))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.52))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.25)
        }
        XCTAssertTrue(down.isHittable)
        XCTAssertTrue(up.isHittable)
        XCTAssertGreaterThanOrEqual(down.frame.minY, app.navigationBars.firstMatch.frame.maxY)
        XCTAssertLessThanOrEqual(up.frame.maxY, app.frame.maxY)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Largest Dynamic Type aligned volume rows"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    /// Text entry uses the native keyboard and never claims the TV inserted the text.
    @MainActor
    func testKeyboardSendsValidatedTextWithHonestResult() throws {
        let app = launchRemoteHarness()
        let keyboard = app.buttons["remote-keyboard"]
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        for _ in 0..<6 where !keyboard.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(keyboard.isHittable)
        keyboard.tap()

        let textField = app.textFields["remoteTextField"]
        XCTAssertTrue(textField.waitForExistence(timeout: 5))
        XCTAssertTrue(textField.isHittable)
        textField.tap()
        textField.typeText("Hafa")
        XCTAssertEqual(textField.value as? String, "Hafa")

        let send = app.buttons["sendRemoteTextButton"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertTrue(send.isEnabled)
        send.tap()

        let result = app.staticTexts["remoteTextResult"]
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        XCTAssertTrue(result.label.contains("If nothing appeared"))
        XCTAssertEqual(app.staticTexts["lastRemoteCommand"].label, "text:4")
    }

    /// Offline state disables commands while keeping wake and recovery obvious and functional.
    @MainActor
    func testOfflineRemoteOffersRecoveryWithoutSendingCommands() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-remote-offline")
        app.launch()

        let select = app.buttons["remote-select"]
        XCTAssertTrue(select.waitForExistence(timeout: 5))
        XCTAssertFalse(select.isEnabled)
        let powerOn = app.buttons["remote-powerOn"]
        XCTAssertTrue(powerOn.waitForExistence(timeout: 5))
        XCTAssertTrue(powerOn.isEnabled)
        powerOn.tap()

        let commandOutput = app.staticTexts["lastRemoteCommand"]
        let powerOnRecorded = expectation(
            for: NSPredicate(format: "label == %@", "powerOn"),
            evaluatedWith: commandOutput
        )
        wait(for: [powerOnRecorded], timeout: 5)

        let keyboard = app.buttons["remote-keyboard"]
        for _ in 0..<6 where !keyboard.exists {
            app.swipeUp()
        }
        XCTAssertTrue(keyboard.exists)
        XCTAssertFalse(keyboard.isEnabled)

        // Recovery appears after the quiet reconnect window.
        let retry = app.buttons["retryConnectionButton"]
        XCTAssertTrue(retry.waitForExistence(timeout: 8))
        retry.tap()
        let retryRecorded = expectation(
            for: NSPredicate(format: "label == %@", "retry"),
            evaluatedWith: commandOutput
        )
        wait(for: [retryRecorded], timeout: 5)

        let tvSetup = app.buttons["remoteTVSetupButton"]
        XCTAssertTrue(tvSetup.isHittable)
        tvSetup.tap()
        XCTAssertEqual(app.staticTexts["lastRemoteCommand"].label, "setup")
    }

    /// Pairing recovery tells the user to approve the connection on the TV.
    @MainActor
    func testPairingRemoteShowsTVApprovalInstructions() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-remote-pairing")
        app.launch()

        let approval = app.descendants(matching: .any)["pairingApprovalStatus"]
        XCTAssertTrue(approval.waitForExistence(timeout: 5))
        XCTAssertTrue(approval.label.contains("Approve Hafa Remote on your TV"))
        XCTAssertFalse(app.buttons["retryConnectionButton"].exists)
        let select = app.buttons["remote-select"]
        XCTAssertTrue(select.waitForExistence(timeout: 5))
        XCTAssertFalse(select.isEnabled)
    }

    @MainActor
    func testConnectedStandbyOffersPowerOn() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-remote-standby")
        app.launch()
        let power = app.buttons["remote-powerOn"]
        XCTAssertTrue(power.waitForExistence(timeout: 5))
        XCTAssertTrue(power.isEnabled)
        XCTAssertFalse(app.buttons["remote-powerOff"].exists)
        XCTAssertFalse(app.buttons["remote-select"].isEnabled)
        XCTAssertTrue(app.staticTexts["remoteConnectionStatus"].label.contains("standby"))
        power.tap()
        let delivered = expectation(
            for: NSPredicate(format: "label == %@", "powerOn"),
            evaluatedWith: app.staticTexts["lastRemoteCommand"])
        wait(for: [delivered], timeout: 5)
    }

    @MainActor
    func testAutomaticReconnectKeepsWakeAndManualRecoveryAvailable() throws {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-remote-reconnecting")
        app.launch()
        let power = app.buttons["remote-powerOn"]
        XCTAssertTrue(power.waitForExistence(timeout: 5))
        XCTAssertTrue(power.isEnabled)
        // A routine reconnect stays a header status at first, so the remote does not jump;
        // manual recovery appears once the reconnect is slow.
        let retry = app.buttons["retryConnectionButton"]
        XCTAssertTrue(retry.waitForExistence(timeout: 8))
        XCTAssertTrue(retry.isEnabled)
        XCTAssertTrue(app.buttons["remoteTVSetupButton"].isEnabled)
        power.tap()
        let delivered = expectation(
            for: NSPredicate(format: "label == %@", "powerOn"),
            evaluatedWith: app.staticTexts["lastRemoteCommand"])
        wait(for: [delivered], timeout: 5)
    }

    @MainActor
    func testOfflineDemoIsAvailableBeforePairing() throws {
        let app = makeApplication()
        app.launch()
        app.buttons["homeHelpButton"].tap()
        let demo = app.buttons["openOfflineDemoButton"]
        XCTAssertTrue(demo.waitForExistence(timeout: 5))
        demo.tap()
        XCTAssertTrue(app.staticTexts["offlineDemoLabel"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["submitSonyPairingCodeButton"].exists)
        XCTAssertFalse(app.buttons["submitVizioPairingCodeButton"].exists)
        let volume = app.staticTexts["demoVolumeState"]
        XCTAssertTrue(volume.label.contains("20"))
        let louder = app.buttons["remote-volumeUp"]
        let bar = app.navigationBars["Try the Remote"]
        for _ in 0..<12 {
            let top = bar.frame.maxY + 8
            let bottom = app.frame.maxY - 44
            if louder.isHittable, louder.frame.minY >= top, louder.frame.maxY <= bottom { break }
            let movesUp = louder.frame.maxY > bottom
            let height = bottom - top
            let from = app.coordinate(
                withNormalizedOffset: CGVector(
                    dx: 0.05, dy: (top + height * (movesUp ? 0.75 : 0.25)) / app.frame.height))
            let to = app.coordinate(
                withNormalizedOffset: CGVector(
                    dx: 0.05, dy: (top + height * (movesUp ? 0.35 : 0.65)) / app.frame.height))
            from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(louder.isHittable)
        XCTAssertGreaterThanOrEqual(louder.frame.minY, bar.frame.maxY + 8)
        XCTAssertLessThanOrEqual(louder.frame.maxY, app.frame.maxY - 44)
        louder.tap()
        let increased = expectation(
            for: NSPredicate(format: "label CONTAINS %@", "21"), evaluatedWith: volume)
        wait(for: [increased], timeout: 3)
    }

    @MainActor
    func testDiagnosticsAreOptInAndPreviewableBeforeSharing() throws {
        let app = makeApplication()
        app.launch()
        app.buttons["homeHelpButton"].tap()
        let diagnostics = app.buttons["openDiagnosticsButton"]
        XCTAssertTrue(diagnostics.waitForExistence(timeout: 5))
        diagnostics.tap()
        let toggle = app.switches["diagnosticsToggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
        app.buttons["previewDiagnosticsButton"].tap()
        let preview = app.staticTexts["diagnosticsReportPreview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        XCTAssertTrue(preview.label.contains("No events recorded"))
        XCTAssertTrue(app.buttons["shareDiagnosticsButton"].exists)
    }

    @MainActor
    private func launchRemoteHarness() -> XCUIApplication {
        let app = makeApplication()
        app.launchArguments.append("-ui-testing-remote")
        app.launch()
        return app
    }

    @MainActor
    private func makeApplication(contentSizeCategory: String = "UICTContentSizeCategoryL") -> XCUIApplication
    {
        let app = XCUIApplication()
        app.launchArguments = [
            "-ui-testing-in-memory-store", "-UIPreferredContentSizeCategoryName",
            contentSizeCategory,
        ]
        return app
    }

    /// Scroll from the form gutter, away from the brand menu and destructive actions.
    @MainActor
    private func panSetupGutter(in app: XCUIApplication, upward: Bool) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: upward ? 0.7 : 0.3))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: upward ? 0.4 : 0.6))
        from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    /// Waits for the validated text and its corresponding asynchronous accessibility state.
    @MainActor
    private func waitForPairingEntry(_ field: XCUIElement, value: String, submit: XCUIElement) {
        let enteredValue = expectation(
            for: NSPredicate(format: "value == %@", value), evaluatedWith: field)
        let enabledSubmit = expectation(
            for: NSPredicate(format: "enabled == true"), evaluatedWith: submit)
        wait(for: [enteredValue, enabledSubmit], timeout: 5)
        XCTAssertEqual(field.value as? String, value)
        XCTAssertTrue(submit.isEnabled)
    }

    /// Replaces a text field's full value through the same edit menu available to users.
    @MainActor
    private func replaceText(in field: XCUIElement, with value: String) {
        let app = XCUIApplication()
        field.tap()
        field.press(forDuration: 1)
        let selectAll = app.menuItems["Select All"]
        XCTAssertTrue(selectAll.waitForExistence(timeout: 5))
        selectAll.tap()
        // Typing through the field can refocus it and collapse the selection on
        // newer iOS runtimes. Send keys to the already-focused application.
        app.typeText(value)
        let replaced = expectation(
            for: NSPredicate(format: "value == %@", value),
            evaluatedWith: field
        )
        wait(for: [replaced], timeout: 5)
    }
}
