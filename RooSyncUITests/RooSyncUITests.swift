import XCTest

final class RooSyncUITests: XCTestCase {
    @MainActor
    func testFirstRunShowsDeviceIdentityAndSyncAction() {
        let app = appWithTestGUIAddress()
        app.launch()

        XCTAssertTrue(app.collectionViews.firstMatch.waitForExistence(timeout: 30))
        let ownDeviceID = readDeviceID(in: app)
        XCTAssertEqual(ownDeviceID.count, 63)
        XCTAssertTrue(app.buttons["Sync now"].exists)
    }

    @MainActor
    func testDuoAdaptiveLayoutAndFormsInStartingPose() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["ROOSYNC_DUO_LAYOUT_TESTS"] == "1",
              environment["ROOSYNC_DUO_SIMULATOR_VERIFIED"] == "1" else {
            throw XCTSkip("The Duo layout smoke test requires the exact-profile Duo simulator preflight.")
        }

        let app = appWithTestGUIAddress()
        app.launch()

        _ = readDeviceID(in: app)
        let qrAction = app.buttons.matching(NSPredicate(format: "identifier IN %@", ["first-run-show-my-qr", "show-my-qr"])).firstMatch
        XCTAssertTrue(qrAction.waitForExistence(timeout: 15))
        qrAction.tap()
        let deviceID = app.staticTexts["device-id"]
        XCTAssertTrue(deviceID.waitForExistence(timeout: 30))
        XCTAssertTrue(deviceID.isHittable)
        let qrCode = app.buttons["device-qr-copy"]
        XCTAssertTrue(qrCode.waitForExistence(timeout: 15))
        XCTAssertTrue(qrCode.isHittable)
        XCTAssertGreaterThanOrEqual(qrCode.frame.width, 80)
        XCTAssertGreaterThanOrEqual(qrCode.frame.height, 80)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        for element in [deviceID, qrCode] {
            XCTAssertGreaterThanOrEqual(element.frame.minX, window.frame.minX)
            XCTAssertLessThanOrEqual(element.frame.maxX, window.frame.maxX)
            XCTAssertGreaterThanOrEqual(element.frame.minY, window.frame.minY)
            XCTAssertLessThanOrEqual(element.frame.maxY, window.frame.maxY)
        }

        app.buttons["first-run-qr-cancel"].tap()
        XCTAssertTrue(deviceID.waitForNonExistence(timeout: 10))
        let syncButton = app.buttons["Sync now"]
        let addButton = app.buttons["Add"]
        XCTAssertTrue(syncButton.waitForExistence(timeout: 15))
        XCTAssertTrue(syncButton.isHittable)
        XCTAssertTrue(addButton.waitForExistence(timeout: 15))
        XCTAssertTrue(addButton.isHittable)
        syncButton.tap()
        attachScreenshot(named: "Duo-starting-pose-folders")

        tapAddMenu(in: app)
        app.buttons["Add device"].tap()
        let deviceIDField = app.descendants(matching: .any)
            .matching(identifier: "device-id-entry")
            .firstMatch
        XCTAssertTrue(deviceIDField.waitForExistence(timeout: 15))
        XCTAssertTrue(app.textFields["Name"].exists)
        app.descendants(matching: .any).matching(identifier: "add-device-advanced").firstMatch.tap()
        XCTAssertTrue(app.textFields["Address (optional)"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Cancel"].isHittable)
        attachScreenshot(named: "Duo-add-device-form")
        app.buttons["Cancel"].tap()

        tapAddMenu(in: app)
        app.buttons["Add app folder"].tap()
        let folderName = app.textFields["Name"]
        XCTAssertTrue(folderName.waitForExistence(timeout: 15))
        XCTAssertTrue(app.textFields["Syncthing folder ID"].exists)
        XCTAssertTrue(app.buttons["Create in RooSync Documents"].exists)
        folderName.tap()
        folderName.typeText("Duo smoke draft")
        XCTAssertTrue(app.buttons["Cancel"].isHittable)
        attachScreenshot(named: "Duo-add-folder-form")
        app.buttons["Cancel"].tap()

        openE2EFolder(in: app)
        let folderAction = app.buttons.matching(
            NSPredicate(format: "label IN %@", ["Pause syncing", "Resume syncing"])
        ).firstMatch
        XCTAssertTrue(scrollToReveal(folderAction, in: app, timeout: 15))
        let sharingLink = app.descendants(matching: .any)
            .matching(identifier: "folder-share-devices-link")
            .firstMatch
        XCTAssertTrue(scrollToReveal(sharingLink, in: app, timeout: 15, fullyVisible: true))
        XCTAssertTrue(sharingLink.isHittable)
        attachScreenshot(named: "Duo-folder-detail")

        sharingLink.tap()
        XCTAssertTrue(app.navigationBars["Share folder"].waitForExistence(timeout: 15))
        attachScreenshot(named: "Duo-folder-sharing")

        verifyLogsExportCopyAction(in: app, attachmentPrefix: "Duo")
    }

    @MainActor
    func testPrivacyPolicyOpensFromSettings() {
        let app = appWithTestGUIAddress()
        app.launch()
        app.buttons.matching(identifier: "Settings").firstMatch.tap()
        let list = app.collectionViews.firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 15))
        let link = app.descendants(matching: .any).matching(identifier: "settings-privacy-policy").firstMatch
        for _ in 0..<10 where !link.isHittable { list.swipeUp() }
        guard link.isHittable else { return XCTFail("Privacy policy is missing from Settings.") }
        let logo = app.images["settings-logo"]
        XCTAssertTrue(logo.exists, "The RooSync logo is missing from About.")
        XCTAssertEqual(logo.label, "RooSync")
        attachScreenshot(named: "settings-about-logo")
        link.tap()
        let text = app.staticTexts["privacy-policy-text"]
        XCTAssertTrue(text.waitForExistence(timeout: 10))
        XCTAssertTrue(text.label.contains("Global discovery sends your device ID"))
        XCTAssertTrue(text.label.contains("serviroo@rooindustries.com"))
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "privacy-contact").firstMatch.exists)
        app.navigationBars["Privacy policy"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testLogsExportRendersCopyActionOnOrdinarySimulator() {
        let app = appWithTestGUIAddress()
        app.launch()

        verifyLogsExportCopyAction(in: app, attachmentPrefix: "Ordinary")
    }

    @MainActor
    private func verifyLogsExportCopyAction(in app: XCUIApplication, attachmentPrefix: String) {
        app.buttons.matching(identifier: "Settings").firstMatch.tap()
        let settingsList = app.collectionViews.firstMatch
        XCTAssertTrue(settingsList.waitForExistence(timeout: 15))
        let logsLink = app.descendants(matching: .any)
            .matching(identifier: "settings-syncthing-logs-link")
            .firstMatch
        for _ in 0..<12 {
            if logsLink.exists,
               logsLink.frame.minY >= settingsList.frame.minY,
               logsLink.frame.maxY <= settingsList.frame.maxY { break }
            settingsList.swipeUp()
        }
        XCTAssertTrue(logsLink.waitForExistence(timeout: 15))
        logsLink.tap()
        let exportLogs = app.buttons["Export logs"]
        XCTAssertTrue(exportLogs.waitForExistence(timeout: 15))
        XCTAssertTrue(exportLogs.isHittable)
        attachScreenshot(named: "\(attachmentPrefix)-logs-toolbar")
        exportLogs.tap()
        attachScreenshot(named: "\(attachmentPrefix)-logs-share-sheet-open")
        let copyLogs = app.cells["Copy"]
        guard waitForShareSheet(in: app, action: copyLogs) else {
            attachLogsShareSheetHierarchy(in: app, attachmentPrefix: attachmentPrefix)
            attachScreenshot(named: "\(attachmentPrefix)-logs-share-sheet-empty")
            return XCTFail("The logs share sheet did not load any activities.")
        }
        guard copyLogs.waitForExistence(timeout: 30) else {
            attachLogsShareSheetHierarchy(in: app, attachmentPrefix: attachmentPrefix)
            attachScreenshot(named: "\(attachmentPrefix)-logs-share-sheet-empty")
            XCTFail("Export logs did not render a Copy action within 30 seconds.")
            return
        }
        let copyHittable = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isHittable == true"),
            object: copyLogs
        )
        guard XCTWaiter.wait(for: [copyHittable], timeout: 30) == .completed,
              copyLogs.isHittable else {
            attachLogsShareSheetHierarchy(in: app, attachmentPrefix: attachmentPrefix)
            attachScreenshot(named: "\(attachmentPrefix)-logs-share-sheet-copy-not-hittable")
            XCTFail("The Copy action did not become hittable within 30 seconds.")
            return
        }
        attachLogsShareSheetHierarchy(in: app, attachmentPrefix: attachmentPrefix)
        attachScreenshot(named: "\(attachmentPrefix)-logs-share-sheet")
        copyLogs.tap()
    }

    @MainActor
    private func waitForShareSheet(in host: XCUIApplication, action: XCUIElement) -> Bool {
        let firstActivity = host.collectionViews["activityCollectionView"].cells.firstMatch
        return waitUntil(timeout: 60, poll: 0.25) { firstActivity.exists || action.exists }
    }

    @MainActor
    private func attachLogsShareSheetHierarchy(in app: XCUIApplication, attachmentPrefix: String) {
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "\(attachmentPrefix) logs share-sheet accessibility hierarchy"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
    }

    @MainActor
    private func attachPairedDeviceFailureDiagnostics(
        in app: XCUIApplication,
        folderList: XCUIElement,
        pairedDevice: XCUIElement
    ) {
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "Docker peer row failure accessibility hierarchy"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
        attachScreenshot(named: "Docker peer row failure")

        let state: String
        if pairedDevice.exists {
            state = """
            pairedDeviceExists=true
            pairedDeviceFrame=\(pairedDevice.frame)
            pairedDeviceHittable=\(pairedDevice.isHittable)
            folderListFrame=\(folderList.frame)
            """
        } else {
            state = """
            pairedDeviceExists=false
            pairedDeviceFrame=unavailable
            pairedDeviceHittable=unavailable
            folderListFrame=\(folderList.frame)
            """
        }
        let stateAttachment = XCTAttachment(string: state)
        stateAttachment.name = "Docker peer row failure state"
        stateAttachment.lifetime = .keepAlways
        add(stateAttachment)
    }

    @MainActor
    func testEmbeddedRESTRejectsRequestsWithoutAPIKey() async throws {
        let app = appWithTestGUIAddress()
        app.launch()
        XCTAssertTrue(waitForLoadedHome(in: app))

        guard let gui = ProcessInfo.processInfo.environment["ROOSYNC_TEST_GUI_ADDRESS"], !gui.isEmpty else {
            XCTFail("The isolated test GUI address was not provided.")
            return
        }
        let url = URL(string: "http://\(gui)/rest/system/status")!
        let (_, response) = try await URLSession.shared.data(for: URLRequest(url: url))
        guard let response = response as? HTTPURLResponse else {
            XCTFail("The local Syncthing API returned no HTTP response.")
            return
        }
        XCTAssertTrue([401, 403].contains(response.statusCode))
    }

    @MainActor
    func testFolderStatusHandlesPlusInFolderID() {
        let app = appWithTestGUIAddress()
        app.launch()

        let folderRow = visibleFolderRow("notes+work", in: app)
        XCTAssertTrue(
            folderRow.staticTexts["Idle"].waitForExistence(timeout: 30),
            "The embedded core did not resolve status for the exact plus-containing folder ID."
        )
    }

    @MainActor
    func testCannotAddLocalDeviceID() {
        let app = appWithTestGUIAddress()
        app.launch()

        let ownDeviceID = readDeviceID(in: app)
        tapAddMenu(in: app)
        app.buttons["Add device"].tap()

        let idField = app.descendants(matching: .any).matching(identifier: "device-id-entry").firstMatch
        XCTAssertTrue(idField.waitForExistence(timeout: 15))
        idField.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let keyboardAppeared = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        if !keyboardAppeared {
            attachKeyboardFocusFailureDiagnostics(in: app, field: idField)
        }
        XCTAssertTrue(keyboardAppeared, "The device ID field did not receive keyboard focus.")
        idField.typeText(ownDeviceID)

        XCTAssertTrue(app.staticTexts["This is this device’s own ID."].exists)
        let addButton = app.buttons["add-device-confirmation"]
        XCTAssertTrue(addButton.waitForExistence(timeout: 15))
        XCTAssertFalse(addButton.isEnabled)
        app.buttons["manual-device-cancel"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "device-id-entry").firstMatch.waitForNonExistence(timeout: 10))
    }

    @MainActor
    func testAcceptingOfferForExistingFolderSharesWithoutReplacingIt() {
        let app = appWithTestGUIAddress()
        app.launch()
        let accept = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "accept-folder-roosync-e2e-existing-offer-")).firstMatch
        tapOffer(accept, in: app, timeout: 60)
        XCTAssertTrue(accept.waitForNonExistence(timeout: 30))

        let folderList = app.collectionViews.firstMatch
        XCTAssertTrue(folderList.waitForExistence(timeout: 15))
        let foldersTab = app.buttons["Folders"]
        XCTAssertTrue(foldersTab.waitForExistence(timeout: 15))
        let pairedDevice = app.descendants(matching: .any)
            .matching(identifier: "paired-device-name-Docker Syncthing E2E")
            .firstMatch
        let isVisiblePeerFrame: (CGRect, CGRect, CGRect) -> Bool = { peerFrame, appFrame, folderListFrame in
            !peerFrame.isEmpty &&
                peerFrame.minX.isFinite &&
                peerFrame.minY.isFinite &&
                peerFrame.maxX.isFinite &&
                peerFrame.maxY.isFinite &&
                appFrame.width > 0 &&
                appFrame.height > 0 &&
                folderListFrame.width > 0 &&
                folderListFrame.height > 0 &&
                appFrame.contains(peerFrame) &&
                folderListFrame.contains(peerFrame)
        }
        let isInSafeViewport: (CGRect, CGRect, CGRect) -> Bool = { peerFrame, appFrame, folderListFrame in
            guard isVisiblePeerFrame(peerFrame, appFrame, folderListFrame) else { return false }
            let navBar = app.navigationBars.firstMatch
            let topLimit: CGFloat
            if navBar.exists {
                let navMaxY = navBar.frame.maxY
                topLimit = navMaxY.isFinite ? max(folderListFrame.minY, navMaxY + 4) : folderListFrame.minY + min(100, folderListFrame.height * 0.15)
            } else {
                topLimit = folderListFrame.minY + min(100, folderListFrame.height * 0.15)
            }
            let bottomLimit = folderListFrame.maxY - min(50, folderListFrame.height * 0.08)
            return peerFrame.minY >= topLimit && peerFrame.maxY <= bottomLimit
        }
        var pairedDeviceTapped = false
        let scrollStart = folderList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        let scrollEnd = folderList.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28))
        for attempt in 0..<24 {
            if attempt > 0 {
                scrollStart.press(forDuration: 0.05, thenDragTo: scrollEnd)
                RunLoop.current.run(until: Date().addingTimeInterval(0.35))
            }
            guard pairedDevice.exists else { continue }
            let peerFrame = pairedDevice.frame
            let appFrame = app.frame
            let folderListFrame = folderList.frame
            guard isInSafeViewport(peerFrame, appFrame, folderListFrame) else { continue }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            guard pairedDevice.exists else { continue }
            let tapFrame = pairedDevice.frame
            let tapAppFrame = app.frame
            let tapFolderListFrame = folderList.frame
            guard tapFrame == peerFrame,
                  tapAppFrame == appFrame,
                  isInSafeViewport(tapFrame, tapAppFrame, tapFolderListFrame),
                  pairedDevice.isHittable else { continue }
            let peerTapOffset = CGVector(
                dx: (tapFrame.midX - tapAppFrame.minX) / tapAppFrame.width,
                dy: (tapFrame.midY - tapAppFrame.minY) / tapAppFrame.height
            )
            app.coordinate(withNormalizedOffset: peerTapOffset).tap()
            pairedDeviceTapped = true
            break
        }
        guard pairedDeviceTapped else {
            attachPairedDeviceFailureDiagnostics(in: app, folderList: folderList, pairedDevice: pairedDevice)
            XCTFail("The Docker Syncthing device did not remain visible and hittable after scrolling the folder list.")
            return
        }
        XCTAssertFalse(
            app.staticTexts["Folder unavailable"].waitForExistence(timeout: 2),
            "Tapping a paired device must not select a folder detail."
        )
    }

    @MainActor
    func testCanonicalEquivalentFolderOfferDoesNotShareExistingFolder() {
        let app = appWithTestGUIAddress()
        app.launch()
        let decomposedID = "cafe\u{0301}-e2e"
        let accept = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "accept-folder-\(decomposedID)-")).firstMatch
        tapOffer(accept, in: app, timeout: 60)
        XCTAssertTrue(app.alerts.staticTexts["A folder ID differs only by Unicode normalization; RooSync stopped to avoid sharing the wrong folder."].waitForExistence(timeout: 10))
        app.alerts.buttons["OK"].tap()
        XCTAssertTrue(accept.waitForExistence(timeout: 15))
    }

    @MainActor
    func testCanonicalEquivalentPendingFolderIDsFailClosed() {
        let app = appWithTestGUIAddress()
        let normalArguments = app.launchArguments
        app.launchArguments += ["-syncHours", "scheduled"] + inactiveSyncWindowArguments()
        app.launch()
        XCTAssertTrue(app.staticTexts["pending-folder-warning"].waitForExistence(timeout: 30))
        let scheduledPause = app.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND label BEGINSWITH %@",
            "folder-detail-roosync-e2e-vault", "Paused until"
        )).firstMatch
        XCTAssertTrue(scrollToReveal(scheduledPause, in: app), "The schedule did not pause the configured vault.")
        app.terminate()
        app.launchArguments = normalArguments
        app.launch()
        let message = "The peer has folder IDs that differ only by Unicode normalization, so RooSync cannot safely display these offers."
        let warning = app.staticTexts["pending-folder-warning"]
        XCTAssertTrue(warning.waitForExistence(timeout: 30))
        XCTAssertEqual(warning.label, message)
        let pendingFolderAccepts = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "accept-folder-"))
        XCTAssertEqual(pendingFolderAccepts.count, 0)

        let configuredFolder = visibleFolderRow("roosync-e2e-vault", in: app)
        configuredFolder.tap()
        let states = ["Idle", "Syncing", "Scanning", "Cleaning", "Error", "Stopped", "Starting"].map { "State, \($0)" }
        let refreshedStatus = app.staticTexts.matching(NSPredicate(format: "label IN %@", states)).firstMatch
        XCTAssertTrue(refreshedStatus.waitForExistence(timeout: 30))
        let pauseAction = app.buttons["Pause syncing"]
        XCTAssertTrue(scrollToReveal(pauseAction, in: app, timeout: 15))
    }

    @MainActor
    func testAcceptingUnsafeFolderLabelsUsesSafePaths() {
        let app = appWithTestGUIAddress()
        app.launch()
        let slashOffer = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "accept-folder-roosync-e2e-slash-label-")).firstMatch
        tapOffer(slashOffer, in: app, timeout: 60)
        XCTAssertTrue(slashOffer.waitForNonExistence(timeout: 30))
        let emptyOffer = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "accept-folder-roosync-e2e-empty-label-")).firstMatch
        tapOffer(emptyOffer, in: app, timeout: 30)
        XCTAssertTrue(emptyOffer.waitForNonExistence(timeout: 30))
    }

    @MainActor
    func testPendingShareShowsSharingDeviceName() {
        let app = appWithTestGUIAddress()
        app.launch()
        let offer = pendingFolderRow("roosync-e2e-blank-label-offer", in: app)
        XCTAssertTrue(offer.waitForExistence(timeout: 60))
        attachScreenshot(named: "Pending shares")
        XCTAssertTrue(offer.staticTexts["Shared by Docker Syncthing E2E"].waitForExistence(timeout: 15))
    }

    @MainActor
    func testUnlabeledPendingShareShowsFolderIDAndAcceptsAsNamedFolder() {
        let app = appWithTestGUIAddress()
        app.launch()
        let blankLabelOffer = pendingFolderRow("roosync-e2e-blank-label-offer", in: app)
        XCTAssertTrue(blankLabelOffer.waitForExistence(timeout: 60))
        XCTAssertTrue(blankLabelOffer.staticTexts["roosync-e2e-blank-label-offer"].waitForExistence(timeout: 15))
        let unlabeledOffer = pendingFolderRow("roosync-e2e-unlabeled-offer", in: app)
        XCTAssertTrue(unlabeledOffer.staticTexts["roosync-e2e-unlabeled-offer"].waitForExistence(timeout: 15))

        let folderIDs = ["roosync-e2e-blank-label-offer", "roosync-e2e-unlabeled-offer"]
        for folderID in folderIDs {
            let accept = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "accept-folder-\(folderID)-")).firstMatch
            tapOffer(accept, in: app, timeout: 60)
            XCTAssertTrue(accept.waitForNonExistence(timeout: 30))
        }
        for folderID in folderIDs {
            let folderRow = visibleFolderRow(folderID, in: app)
            XCTAssertTrue(folderRow.staticTexts[folderID].waitForExistence(timeout: 15))
        }
        attachScreenshot(named: "Accepted unlabeled share")
    }

    @MainActor
    func testUnnamedPendingDeviceShowsIDPrefixAndLearnsItsNameAfterAccept() {
        guard let peerID = ProcessInfo.processInfo.environment["ROOSYNC_E2E_UNNAMED_PEER_ID"] else {
            XCTFail("The unnamed Docker peer was not provided.")
            return
        }
        let prefix = String(peerID.prefix(7))
        let app = appWithTestGUIAddress()
        app.launch()
        let pendingDevice = app.cells.containing(.button, identifier: "accept-device-\(peerID)").firstMatch
        XCTAssertTrue(pendingDevice.waitForExistence(timeout: 60))
        let details = pendingDevice.descendants(matching: .any).matching(identifier: "device-details-\(peerID)").firstMatch
        XCTAssertTrue(details.waitForExistence(timeout: 15))
        details.tap()
        let fullID = pendingDevice.descendants(matching: .any).matching(identifier: "pending-device-full-id-\(peerID)").firstMatch
        XCTAssertTrue(fullID.waitForExistence(timeout: 15))
        XCTAssertEqual(fullID.label, peerID)
        XCTAssertTrue(pendingDevice.staticTexts[prefix].waitForExistence(timeout: 15))
        let accept = app.buttons["accept-device-\(peerID)"]
        tapOffer(accept, in: app, timeout: 60)
        let pickerNotNow = app.buttons["folder-pick-not-now"]
        XCTAssertTrue(revealInFolderPicker(pickerNotNow, in: app), "Accepting a plain pending device must offer the folder picker.")
        pickerNotNow.tap()
        XCTAssertTrue(pickerNotNow.waitForNonExistence(timeout: 15))
        XCTAssertTrue(accept.waitForNonExistence(timeout: 30))
        assertPairedDeviceVisible(prefix, in: app)

        app.terminate()
        app.launch()
        XCTAssertTrue(waitForLoadedHome(in: app))
        shareUnnamedFolder(withUnnamedDevices: [peerID], in: app)
        XCTAssertTrue(scrollToReveal(app.switches["Renamed E2E Peer"], in: app, timeout: 120))
    }

    @MainActor
    func testUnlabeledFolderShowsItsIDAndUnnamedDeviceToggle() {
        let app = appWithTestGUIAddress()
        app.launch()
        XCTAssertTrue(waitForLoadedHome(in: app))
        let folderRow = visibleFolderRow("roosync-e2e-unnamed-folder", in: app)
        XCTAssertTrue(folderRow.staticTexts["roosync-e2e-unnamed-folder"].waitForExistence(timeout: 15))
        folderRow.tap()
        XCTAssertTrue(app.navigationBars["roosync-e2e-unnamed-folder"].waitForExistence(timeout: 15))
        openFolderSubScreen("Share with devices", titled: "Share folder", in: app)
        XCTAssertTrue(scrollToReveal(app.switches["RYRUFNS"], in: app, timeout: 15))
    }

    @MainActor
    func testUnnamedPairedDeviceShowsIDPrefix() {
        let app = appWithTestGUIAddress()
        app.launch()
        assertPairedDeviceVisible("RYRUFNS", in: app)
    }

    @MainActor
    func testAddingUnnamedDeviceShowsIDPrefixUntilItAnnouncesItsName() {
        guard let peerID = ProcessInfo.processInfo.environment["ROOSYNC_E2E_ANNOUNCED_PEER_ID"] else {
            XCTFail("The announcing Docker peer was not provided.")
            return
        }
        guard let spacedPeerID = ProcessInfo.processInfo.environment["ROOSYNC_E2E_SPACED_PEER_ID"] else {
            XCTFail("The Docker peer for the spaces-only name was not provided.")
            return
        }
        let prefix = String(peerID.prefix(7))
        let spacedPrefix = String(spacedPeerID.prefix(7))
        let app = appWithTestGUIAddress()
        app.launch()
        addDeviceThroughForm(id: peerID, name: "", in: app)
        assertPairedDeviceVisible(prefix, in: app)
        addDeviceThroughForm(id: spacedPeerID, name: "   ", in: app)
        assertPairedDeviceVisible(spacedPrefix, in: app)

        app.terminate()
        app.launch()
        XCTAssertTrue(waitForLoadedHome(in: app))
        shareUnnamedFolder(withUnnamedDevices: [peerID, spacedPeerID], in: app)
        XCTAssertTrue(scrollToReveal(app.switches["Announced E2E Peer"], in: app, timeout: 120))
        XCTAssertTrue(scrollToReveal(app.switches["Spaced Name E2E Peer"], in: app, timeout: 120))

        app.terminate()
        app.launch()
        assertPairedDeviceVisible("Announced E2E Peer", in: app)
        assertPairedDeviceVisible("Spaced Name E2E Peer", in: app)
    }

    @MainActor
    func testPassiveRefreshFailurePreservesFolderDraftAndRecovers() {
        let app = appWithTestGUIAddress()
        app.launchArguments.append("--roosync-e2e-core-controls")
        app.launch()
        XCTAssertTrue(waitForLoadedHome(in: app))

        tapAddMenu(in: app)
        app.buttons["Add app folder"].tap()
        let name = app.textFields["Name"]
        let folderID = app.textFields["Syncthing folder ID"]
        XCTAssertTrue(name.waitForExistence(timeout: 15))
        name.tap()
        name.typeText("Passive failure draft")
        let folderIDUpdated = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "passive-failure-draft"),
            object: folderID
        )
        _ = XCTWaiter.wait(for: [folderIDUpdated], timeout: 5)
        XCTAssertEqual(folderID.value as? String, "passive-failure-draft")

        let coreControl = app.buttons["e2e-core-control"]
        XCTAssertTrue(coreControl.waitForExistence(timeout: 15))
        coreControl.tap()
        let warning = app.staticTexts["passive-refresh-warning-form"]
        XCTAssertTrue(warning.waitForExistence(timeout: 30))
        XCTAssertTrue(warning.isHittable)
        XCTAssertFalse(app.alerts["RooSync"].exists)
        XCTAssertEqual(name.value as? String, "Passive failure draft")
        XCTAssertEqual(folderID.value as? String, "passive-failure-draft")

        let restartControl = app.buttons["Restart embedded core"]
        XCTAssertTrue(restartControl.waitForExistence(timeout: 15))
        XCTAssertTrue(restartControl.isHittable)
        restartControl.tap()
        XCTAssertTrue(warning.waitForNonExistence(timeout: 30))
        XCTAssertEqual(name.value as? String, "Passive failure draft")
        XCTAssertEqual(folderID.value as? String, "passive-failure-draft")
        app.buttons["Cancel"].tap()
    }

    @MainActor
    func testDuplicateExternalFolderIDIsRejected() {
        let app = appWithTestGUIAddress()
        app.launch()
        tapAddMenu(in: app)
        app.buttons["Add app folder"].tap()

        let folderID = app.textFields["Syncthing folder ID"]
        let name = app.textFields["Name"]
        XCTAssertTrue(name.waitForExistence(timeout: 15))
        folderID.tap()
        folderID.typeText("roosync-e2e-vault")
        name.tap()
        name.typeText("Duplicate external folder")
        app.buttons["Choose an existing folder…"].tap()

        let documentManager = XCUIApplication(bundleIdentifier: "com.apple.DocumentManagerUICore.Service")
        guard revealRooSyncContents(in: documentManager, host: app, item: "Vaults") else { return }

        let vaults = documentManager.cells
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Vaults"))
            .firstMatch
        guard vaults.waitForExistence(timeout: 15) else {
            attachDocumentPickerDiagnostics(in: app, picker: nil, service: documentManager, state: "Vaults-unavailable")
            XCTFail("The RooSync container did not expose Vaults.")
            return
        }
        attachDocumentPickerDiagnostics(in: app, picker: nil, service: documentManager, state: "RooSync")
        tapCenter(of: vaults, through: app)

        let candidate = documentManager.cells
            .matching(NSPredicate(format: "label BEGINSWITH %@", "RooSync E2E Vault"))
            .firstMatch
        guard candidate.waitForExistence(timeout: 15) else {
            attachDocumentPickerDiagnostics(in: app, picker: nil, service: documentManager, state: "Vault-candidate-unavailable")
            XCTFail("Vaults did not expose the RooSync E2E Vault folder.")
            return
        }
        attachDocumentPickerDiagnostics(in: app, picker: nil, service: documentManager, state: "Vaults")
        tapCenter(of: candidate, through: app)
        let open = documentManager.buttons["Open"]
        guard open.waitForExistence(timeout: 15) else {
            attachDocumentPickerDiagnostics(in: app, picker: nil, service: documentManager, state: "Open-unavailable")
            XCTFail("The selected vault did not expose Open.")
            return
        }
        XCTAssertTrue(waitUntil(timeout: 10) { open.isEnabled },
            "The picker Open button never enabled for the vault selection.")
        Thread.sleep(forTimeInterval: 2)
        tapCenter(of: open, through: app)

        XCTAssertTrue(app.alerts.staticTexts["A folder with this Syncthing ID already exists."].waitForExistence(timeout: 30))
    }

    @MainActor
    func testSetupE2ESyncFolder() {
        let app = appWithTestGUIAddress()
        app.launch()

        XCTAssertTrue(app.staticTexts["first-run-title"].waitForExistence(timeout: 30))
        let deviceID = readDeviceID(in: app)
        print("ROOSYNC_E2E_DEVICE_ID=\(deviceID)")
        XCTAssertTrue(app.staticTexts["first-run-title"].waitForExistence(timeout: 15))

        tapAddMenu(in: app)
        app.buttons["Add app folder"].tap()
        let name = app.textFields["Name"]
        XCTAssertTrue(name.waitForExistence(timeout: 15))
        name.tap()
        name.typeText("RooSync E2E Vault")
        app.buttons["Create in RooSync Documents"].tap()
        XCTAssertTrue(app.staticTexts["RooSync E2E Vault"].waitForExistence(timeout: 30))
    }

    @MainActor
    func testAddE2EDeviceAndShareVault() {
        let environment = ProcessInfo.processInfo.environment
        guard let peerID = environment["ROOSYNC_E2E_PEER_ID"],
              let peerAddress = environment["ROOSYNC_E2E_PEER_ADDRESS"] else {
            XCTFail("Docker peer setup was not provided.")
            return
        }

        let app = appWithTestGUIAddress()
        app.launch()
        tapAddMenu(in: app)
        app.buttons["Add device"].tap()

        let idField = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Device ID or QR code"))
            .firstMatch
        XCTAssertTrue(idField.waitForExistence(timeout: 15))
        idField.tap()
        idField.typeText(peerID)

        let nameField = app.textFields["Name"]
        nameField.tap()
        nameField.typeText("Docker Syncthing E2E")
        app.descendants(matching: .any).matching(identifier: "add-device-advanced").firstMatch.tap()
        let addressField = app.textFields["Address (optional)"]
        XCTAssertTrue(addressField.waitForExistence(timeout: 5))
        addressField.tap()
        addressField.typeText(peerAddress)
        let addButton = app.buttons["add-device-confirmation"]
        XCTAssertTrue(addButton.waitForExistence(timeout: 10))
        addButton.tap()
        let fullID = app.staticTexts["manual-device-full-id"]
        XCTAssertTrue(fullID.waitForExistence(timeout: 10))
        XCTAssertEqual(fullID.label, peerID)
        addButton.tap()
        let pickerNotNow = app.buttons["folder-pick-not-now"]
        XCTAssertTrue(app.navigationBars["Folders for Docker Syncthing E2E"].waitForExistence(timeout: 30))
        tapFolderPickerButton(pickerNotNow, in: app)
        XCTAssertTrue(pickerNotNow.waitForNonExistence(timeout: 15))

        let folder = app.staticTexts["RooSync E2E Vault"]
        XCTAssertTrue(folder.waitForExistence(timeout: 30))
        folder.tap()
        openFolderSubScreen("Share with devices", titled: "Share folder", in: app)
        let peerSwitch = app.switches["Docker Syncthing E2E"]
        XCTAssertTrue(scrollToReveal(peerSwitch, in: app, timeout: 15))
        XCTAssertEqual(app.switches.count, 1)
        XCTAssertTrue(waitUntil(timeout: 15) { peerSwitch.isEnabled && (peerSwitch.value as? String) != nil })
        if peerSwitch.value as? String == "0" {
            tapSwitch(peerSwitch)
        }
        XCTAssertTrue(waitUntil(timeout: 15) { peerSwitch.value as? String == "1" })
    }

    @MainActor
    func testPauseE2ESyncFolder() {
        let app = appWithTestGUIAddress()
        app.launch()
        XCTAssertTrue(waitForLoadedHome(in: app))
        let syncedDetail = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@",
            "folder-detail-", "Confirmed"
        )).firstMatch
        _ = scrollToReveal(syncedDetail, in: app, timeout: 10)
        attachScreenshot(named: "folder-list-synced-caption")
        openE2EFolder(in: app)
        changeSync(toPaused: true, in: app)
    }

    @MainActor
    func testResumeE2ESyncFolder() {
        let app = appWithTestGUIAddress()
        app.launch()
        openE2EFolder(in: app)
        changeSync(toPaused: false, in: app)
    }

    @MainActor
    func testLegacyConflictsCanKeepBoth() {
        let app = appWithTestGUIAddress()
        app.launch()
        openE2EFolder(in: app)

        let conflicts = app.staticTexts["Conflicts"]
        XCTAssertTrue(scrollToReveal(conflicts, in: app, timeout: 15))
        conflicts.tap()

        let empty = app.staticTexts["No conflicts"]
        for _ in 0..<6 {
            let keepCopy = app.buttons.matching(NSPredicate(format: "label == %@", "Keep both")).firstMatch
            guard waitUntil(timeout: 15, poll: 0.25, { empty.exists || keepCopy.exists }) else {
                XCTFail("Conflict scan did not finish")
                return
            }
            if empty.exists { break }
            XCTAssertTrue(scrollToReveal(keepCopy, in: app, timeout: 30))
            let identifier = keepCopy.identifier
            XCTAssertFalse(identifier.isEmpty)
            keepCopy.tap()
            XCTAssertTrue(waitUntil(timeout: 15) { !app.buttons[identifier].exists })
        }
        XCTAssertTrue(app.staticTexts["No conflicts"].waitForExistence(timeout: 15))
    }

    @MainActor
    func testConflictKeepOriginalRemovesCopy() {
        let app = appWithTestGUIAddress()
        app.launch()
        openE2EFolder(in: app)

        let conflicts = app.staticTexts["Conflicts"]
        guard scrollToReveal(conflicts, in: app, timeout: 15) else {
            XCTFail("The Conflicts control did not become visible.")
            return
        }
        conflicts.tap()

        let conflict = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Keep-original action fixture.sync-conflict-")
        ).firstMatch
        guard scrollToReveal(conflict, in: app, timeout: 15) else {
            XCTFail("The distinct keep-original conflict fixture did not become visible.")
            return
        }
        let deleteButtons = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "conflict-keep-current-Keep-original action fixture.sync-conflict-"))
        guard deleteButtons.count == 1 else {
            XCTFail("Expected one current-version action for the isolated conflict fixture.")
            return
        }
        let delete = deleteButtons.firstMatch
        guard scrollToReveal(delete, in: app, timeout: 20) else {
            XCTFail("The keep-original action for the isolated conflict fixture was not hittable.")
            return
        }
        delete.tap()
        XCTAssertTrue(conflict.waitForNonExistence(timeout: 15))
    }

    @MainActor
    func testFolderSubScreensReturnToFolder() {
        let app = appWithTestGUIAddress()
        app.launch()
        openE2EFolder(in: app)
        let folderLabel = "RooSync E2E Vault"
        assertFolderScreen(folderLabel, in: app)
        let folderListShown = app.navigationBars["RooSync"].exists

        for (link, title) in [
            ("Share with devices", "Share folder"),
            ("Ignore patterns", "Ignore patterns"),
            ("Conflicts", "Conflicts"),
        ] {
            openFolderSubScreen(link, titled: title, in: app)
            let back = backButton(in: app)
            XCTAssertTrue(back.waitForExistence(timeout: 15))
            if !back.label.isEmpty {
                XCTAssertEqual(back.label, folderLabel)
            }
            back.tap()
            assertFolderScreen(folderLabel, in: app)
            XCTAssertEqual(app.navigationBars["RooSync"].exists, folderListShown)

            guard !folderListShown else { continue }
            openFolderSubScreen(link, titled: title, in: app)
            let window = app.windows.firstMatch
            window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
                .withOffset(CGVector(dx: 1, dy: 0))
                .press(forDuration: 0.1, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)))
            assertFolderScreen(folderLabel, in: app)
        }

        guard !folderListShown else { return }
        let folderBack = backButton(in: app)
        XCTAssertTrue(folderBack.waitForExistence(timeout: 15))
        if !folderBack.label.isEmpty {
            XCTAssertEqual(folderBack.label, "RooSync")
        }
        folderBack.tap()
        XCTAssertTrue(app.navigationBars["RooSync"].waitForExistence(timeout: 15))
    }

    @MainActor
    func testChoosingAnotherFolderShowsItsOwnScreen() {
        let app = appWithTestGUIAddress()
        app.launch()
        openE2EFolder(in: app)
        assertFolderScreen("RooSync E2E Vault", in: app)
        let folderListShown = app.navigationBars["RooSync"].exists
        openFolderSubScreen("Share with devices", titled: "Share folder", in: app)
        if !folderListShown {
            backButton(in: app).tap()
            assertFolderScreen("RooSync E2E Vault", in: app)
            backButton(in: app).tap()
            XCTAssertTrue(app.navigationBars["RooSync"].waitForExistence(timeout: 15))
        }

        openFolder("notes+work", in: app)
        assertFolderScreen("Plus ID E2E Folder", in: app)
        XCTAssertFalse(app.navigationBars["Share folder"].exists)
        let transferPicker = app.descendants(matching: .any).matching(identifier: "transfer-order-picker").firstMatch
        XCTAssertTrue(scrollToReveal(transferPicker, in: app))
        if !folderListShown {
            backButton(in: app).tap()
            XCTAssertTrue(app.navigationBars["RooSync"].waitForExistence(timeout: 15))
            openE2EFolder(in: app)
            assertFolderScreen("RooSync E2E Vault", in: app)
            let vaultPicker = app.descendants(matching: .any).matching(identifier: "transfer-order-picker").firstMatch
            XCTAssertTrue(scrollToReveal(vaultPicker, in: app))
        }
    }

    @MainActor
    func testFirstRunQRCodeOpensAndCancels() {
        let app = appWithTestGUIAddress()
        app.launch()

        XCTAssertTrue(app.staticTexts["first-run-title"].waitForExistence(timeout: 30))
        app.buttons["first-run-show-my-qr"].tap()
        XCTAssertTrue(app.buttons["device-qr-copy"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["device-id"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["copy-device-id"].exists)
        app.buttons["first-run-qr-cancel"].tap()
        XCTAssertTrue(app.staticTexts["first-run-title"].waitForExistence(timeout: 15))
        app.buttons["first-run-on-another-device"].tap()
        XCTAssertTrue(app.buttons["device-qr-copy"].waitForExistence(timeout: 15))
        app.buttons["first-run-other-cancel"].tap()
        XCTAssertTrue(app.staticTexts["first-run-title"].waitForExistence(timeout: 15))
    }

    @MainActor
    func testFirstRunFilesFirstPickAndCancelDoesNotShare() {
        let app = appWithTestGUIAddress()
        app.launch()

        XCTAssertTrue(app.staticTexts["first-run-title"].waitForExistence(timeout: 30))
        app.buttons["first-run-on-this-iphone"].tap()
        guard chooseFilesFirstFixture(in: app) else { return }
        XCTAssertTrue(app.staticTexts["files-first-destination"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "New edits and deletions")).firstMatch.waitForExistence(timeout: 15))
        app.buttons["files-first-cancel"].tap()
        XCTAssertTrue(app.staticTexts["first-run-title"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "folder-row-")).firstMatch.exists)
    }

    @MainActor
    func testFirstRunFilesFirstAddedPeerKeepsSheetUntilCancelled() {
        guard let peerID = ProcessInfo.processInfo.environment["ROOSYNC_E2E_PEER_ID"], !peerID.isEmpty else {
            XCTFail("Docker peer setup was not provided.")
            return
        }
        let app = appWithTestGUIAddress()
        app.launch()

        XCTAssertTrue(app.staticTexts["first-run-title"].waitForExistence(timeout: 30))
        app.buttons["first-run-on-this-iphone"].tap()
        guard chooseFilesFirstFixture(in: app) else { return }
        XCTAssertTrue(app.staticTexts["files-first-destination"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "New edits and deletions")).firstMatch.waitForExistence(timeout: 15))

        app.buttons["files-first-add-device"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "device-id-entry").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        paste(peerID, into: field, in: app)
        app.buttons["add-device-confirmation"].tap()
        let fullID = app.staticTexts["manual-device-full-id"]
        XCTAssertTrue(fullID.waitForExistence(timeout: 10))
        XCTAssertEqual(fullID.label, peerID)
        app.buttons["add-device-confirmation"].tap()
        XCTAssertTrue(fullID.waitForNonExistence(timeout: 30))

        XCTAssertTrue(app.staticTexts["files-first-destination"].waitForExistence(timeout: 15))
        let device = app.buttons["files-first-device-\(peerID)"]
        XCTAssertTrue(device.waitForExistence(timeout: 15))
        device.tap()
        XCTAssertTrue(app.buttons["files-first-share"].waitForExistence(timeout: 15))
        app.buttons["files-first-cancel"].tap()

        let chooseFolders = app.buttons["choose-folders-\(peerID)"]
        XCTAssertTrue(scrollToReveal(chooseFolders, in: app))
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "folder-row-")).firstMatch.exists)
    }

    @MainActor
    func testManualDeviceVerificationShowsFingerprintAndCancel() {
        guard let peerID = ProcessInfo.processInfo.environment["ROOSYNC_E2E_PEER_ID"], !peerID.isEmpty else {
            XCTFail("Docker peer setup was not provided.")
            return
        }
        let app = appWithTestGUIAddress()
        app.launch()

        XCTAssertTrue(app.staticTexts["first-run-title"].waitForExistence(timeout: 30))
        app.buttons["first-run-on-another-device"].tap()
        app.descendants(matching: .any).matching(identifier: "first-run-advanced").firstMatch.tap()
        let manual = app.buttons["first-run-enter-manually"]
        XCTAssertTrue(manual.waitForExistence(timeout: 10))
        XCTAssertEqual(manual.label, "Enter a device ID manually")
        manual.tap()
        let field = app.descendants(matching: .any).matching(identifier: "device-id-entry").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        paste(peerID, into: field, in: app)
        app.buttons["add-device-confirmation"].tap()
        XCTAssertTrue(app.staticTexts["manual-device-full-id"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["manual-device-full-id"].label, peerID)
        XCTAssertTrue(app.staticTexts["manual-device-fingerprint"].exists)
        app.buttons["manual-device-cancel"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        app.buttons["manual-device-cancel"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 10))
        app.buttons["first-run-other-cancel"].tap()
        XCTAssertTrue(app.staticTexts["first-run-title"].waitForExistence(timeout: 15))
    }

    @MainActor
    func testFolderTransferOptionsAndIgnorePreviewsPersist() {
        let app = appWithTestGUIAddress()
        app.launch()
        openE2EFolder(in: app)

        let orderPicker = app.descendants(matching: .any).matching(identifier: "transfer-order-picker").firstMatch
        XCTAssertTrue(scrollToReveal(orderPicker, in: app))
        orderPicker.tap()
        let smallest = app.buttons["Small files first"]
        XCTAssertTrue(smallest.waitForExistence(timeout: 10))
        smallest.tap()
        XCTAssertTrue(waitUntil(timeout: 15) {
            (orderPicker.value as? String)?.contains("Small files first") == true
                || orderPicker.label.contains("Small files first")
        })
        let dataSaver = app.switches["data-saver-toggle"]
        XCTAssertTrue(scrollToReveal(dataSaver, in: app))
        XCTAssertTrue(waitUntil(timeout: 15) { dataSaver.isEnabled && (dataSaver.value as? String) != nil })
        if dataSaver.value as? String == "0" {
            tapSwitch(dataSaver)
        }
        XCTAssertTrue(waitUntil(timeout: 15) { dataSaver.value as? String == "1" })

        let ignoreLink = app.staticTexts["Ignore patterns"]
        XCTAssertTrue(scrollToReveal(ignoreLink, in: app))
        ignoreLink.tap()
        let obsidian = app.staticTexts["Obsidian"]
        XCTAssertTrue(obsidian.waitForExistence(timeout: 15))
        obsidian.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "ignore-preset-preview-Obsidian").firstMatch.waitForExistence(timeout: 5))
        app.buttons["ignore-preset-add-Obsidian"].tap()
        let savePatterns = app.buttons["Save patterns"]
        savePatterns.tap()
        XCTAssertTrue(
            waitUntil(timeout: 15) { savePatterns.exists && savePatterns.isEnabled },
            "Saving ignore patterns never finished."
        )
        app.terminate()

        app.launch()
        openE2EFolder(in: app)
        let reloadedSaver = app.switches["data-saver-toggle"]
        XCTAssertTrue(scrollToReveal(reloadedSaver, in: app))
        XCTAssertTrue(waitUntil(timeout: 20) { reloadedSaver.value as? String == "1" })
        let reloadedOrder = app.descendants(matching: .any).matching(identifier: "transfer-order-picker").firstMatch
        XCTAssertTrue(scrollToReveal(reloadedOrder, in: app))
        XCTAssertTrue(waitUntil(timeout: 10) {
            (reloadedOrder.value as? String)?.contains("Small files first") == true || reloadedOrder.label.contains("Small files first")
        })
        XCTAssertTrue(scrollToReveal(ignoreLink, in: app))
        ignoreLink.tap()
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertTrue((editor.value as? String)?.contains(".obsidian/workspace*.json") == true)
    }

    @MainActor
    func testOfflinePeerDoesNotConfirmTransfer() {
        guard let peerID = ProcessInfo.processInfo.environment["ROOSYNC_E2E_PEER_ID"], !peerID.isEmpty else {
            XCTFail("Docker peer setup was not provided.")
            return
        }
        let app = appWithTestGUIAddress()
        app.launch()
        openE2EFolder(in: app)

        let state = app.staticTexts["transfer-peer-state-\(peerID)"]
        XCTAssertTrue(scrollToReveal(state, in: app, timeout: 45))
        XCTAssertTrue(waitUntil(timeout: 30) { state.label.hasPrefix("Reconnecting to ") })
    }

    @MainActor
    func testPeerConfirmedAfterRecipientReceives() {
        guard let peerID = ProcessInfo.processInfo.environment["ROOSYNC_E2E_PEER_ID"], !peerID.isEmpty else {
            XCTFail("Docker peer setup was not provided.")
            return
        }
        let app = appWithTestGUIAddress()
        app.launch()
        openE2EFolder(in: app)

        let state = app.staticTexts["transfer-peer-state-\(peerID)"]
        XCTAssertTrue(scrollToReveal(state, in: app, timeout: 45))
        XCTAssertTrue(waitUntil(timeout: 60) { state.label.hasPrefix("Synced with ") })
        let updated = app.staticTexts["transfer-stale-roosync-e2e-vault"]
        XCTAssertTrue(updated.exists)
        XCTAssertFalse(updated.label.contains("stale"))
    }

    @MainActor
    func testConflictPreviewAndKeepMineVerifiesOriginalVersion() {
        resolveConflictChoiceFixture(named: "Choice mine fixture.md", buttonPrefix: "conflict-keep-current-Choice mine fixture.sync-conflict-", expectedLabel: "Keep original")
    }

    @MainActor
    func testConflictPreviewAndKeepTheirsUsesAtomicReplacement() {
        resolveConflictChoiceFixture(named: "Choice theirs fixture.md", buttonPrefix: "conflict-keep-current-Choice theirs fixture.sync-conflict-", expectedLabel: "Keep original")
    }

    @MainActor
    func testRebuiltConflictKeepsMine() {
        resolveConflictChoiceFixture(named: "Rebuilt.note.md", buttonPrefix: "conflict-keep-copy-version-Rebuilt.note.sync-conflict-", expectedLabel: "Keep conflict copy")
    }

    @MainActor
    func testConflictPreviewAndReverseKeepMineUsesAtomicReplacement() {
        resolveConflictChoiceFixture(named: "Reverse mine fixture.md", buttonPrefix: "conflict-keep-copy-version-Reverse mine fixture.sync-conflict-", expectedLabel: "Keep conflict copy")
    }

    @MainActor
    func testConflictPreviewAndKeepBothPreservesBothVersions() {
        resolveConflictChoiceFixture(named: "Choice both fixture.md", buttonPrefix: "conflict-keep-both-Choice both fixture.sync-conflict-", expectedLabel: "Keep both")
    }

    @MainActor
    private func resolveConflictChoiceFixture(named original: String, buttonPrefix: String, expectedLabel: String) {
        let app = appWithTestGUIAddress()
        app.launch()
        openE2EFolder(in: app)
        let conflicts = app.staticTexts["Conflicts"]
        XCTAssertTrue(scrollToReveal(conflicts, in: app))
        conflicts.tap()

        let title = app.staticTexts["conflict-title-\(original)"]
        XCTAssertTrue(scrollToReveal(title, in: app, timeout: 30))
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "conflict-preview-\(original)").firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "conflict-preview-\(original.replacingOccurrences(of: ".md", with: "")).sync-conflict-")).firstMatch.exists)
        let button = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", buttonPrefix)).firstMatch
        XCTAssertTrue(scrollToReveal(button, in: app, timeout: 20))
        XCTAssertEqual(button.label, expectedLabel)
        button.tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 20))
    }

    @MainActor
    func testActivityRecordsFolderPause() {
        let app = appWithTestGUIAddress()
        app.launch()
        openE2EFolder(in: app)
        changeSync(toPaused: true, in: app)
        app.tabBars.buttons["Activity"].tap()
        XCTAssertTrue(app.staticTexts["Paused RooSync E2E Vault"].waitForExistence(timeout: 20))
        app.tabBars.buttons["Folders"].tap()
        if !app.navigationBars["RooSync E2E Vault"].waitForExistence(timeout: 5) {
            openE2EFolder(in: app)
        }
        assertFolderScreen("RooSync E2E Vault", in: app)
        changeSync(toPaused: false, in: app)
    }

    @MainActor
    func testShareExtensionQueuesFileForVault() {
        let app = appWithTestGUIAddress()
        app.launch()
        _ = visibleFolderRow("roosync-e2e-vault", in: app)
        app.terminate()

        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        files.launch()
        guard revealRooSyncContents(in: files, host: app, item: "Share extension fixture", browseTimeout: 20) else { return }
        let fixture = files.cells.matching(NSPredicate(format: "label BEGINSWITH %@", "Share extension fixture")).firstMatch
        XCTAssertTrue(fixture.waitForExistence(timeout: 20))
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let row = fixture.frame
        screenPoint(CGPoint(x: row.midX, y: row.midY), in: springboard).press(forDuration: 1.2)
        let share = files.buttons["Share"]
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        share.tap()
        let activities = files.collectionViews["activityCollectionView"]
        let rooSyncAction = activities.cells.matching(NSPredicate(
            format: "identifier == %@ AND label IN %@", "shareCell", ["RooSync", "Add to RooSync"]
        )).firstMatch
        guard waitForShareSheet(in: files, action: rooSyncAction) else {
            attachScreenshot(named: "Files-share-sheet-empty")
            return XCTFail("The Files share sheet did not load any activities.")
        }
        guard waitUntil(timeout: 20, poll: 0.25, { rooSyncAction.exists && rooSyncAction.isHittable }) else {
            return XCTFail("Files did not offer RooSync as a share destination.")
        }
        rooSyncAction.tap()

        let extensionApp = XCUIApplication(bundleIdentifier: "com.rooindustries.roosync.share")
        let destinationID = "share-extension-folder-roosync-e2e-vault"
        let hosts = [files, extensionApp]
        let folders = NSPredicate(format: "identifier BEGINSWITH %@", "share-extension-folder-")
        func chooser(in host: XCUIApplication) -> XCUIElement {
            host.collectionViews.containing(folders).firstMatch
        }
        var host: XCUIApplication?
        guard waitUntil(timeout: 30, poll: 0.25, {
            host = hosts.first { chooser(in: $0).exists }
            return host != nil
        }), let host else {
            return XCTFail("The RooSync folder chooser did not open in Files.")
        }
        let list = chooser(in: host)
        let destination = list.buttons[destinationID]
        guard scrollToReveal(destination, in: files, within: list),
              waitUntil(timeout: 10, poll: 0.25, {
                  destination.exists && destination.isEnabled && destination.isHittable
              }) else {
            return XCTFail("The share extension did not make the selected vault available.")
        }
        tapCenter(of: destination, through: files)
        let done = host.buttons["share-extension-done"]
        guard waitUntil(timeout: 30, poll: 0.25, { done.exists && done.isEnabled && done.isHittable }) else {
            return XCTFail("RooSync did not confirm the queued file.")
        }
        tapCenter(of: done, through: files)
        XCTAssertTrue(done.waitForNonExistence(timeout: 15))

        app.launch()
        openE2EFolder(in: app)
        XCTAssertTrue(app.tabBars.buttons["Activity"].waitForExistence(timeout: 15))
        app.tabBars.buttons["Activity"].tap()
        XCTAssertTrue(scrollToReveal(app.staticTexts["Added Share extension fixture.txt"], in: app))
    }

    @MainActor
    private func revealRooSyncContents(
        in files: XCUIApplication,
        host: XCUIApplication,
        item: String,
        browseTimeout: TimeInterval = 60,
        folderMarker: String? = nil
    ) -> Bool {
        let backButtons = ["DOC.navBarButton.backInHistory", "BackButton"]
        let browse = files.buttons.matching(NSPredicate(
            format: "label == %@ AND NOT (identifier IN %@)", "Browse", backButtons
        )).element
        guard waitUntil(timeout: browseTimeout, poll: 0.25, { isTappable(browse, in: files) }) else {
            attachDocumentPickerDiagnostics(in: host, picker: nil, service: files, state: "Browse-unavailable")
            XCTFail("Files did not make Browse available.")
            return false
        }
        let screen = host.state == .runningForeground ? host : files
        if !browse.isSelected { tapCenter(of: browse, through: screen) }
        let local = "DOC.sidebar.item.On My iPhone"
        let container = "RooSync, Container"
        let target = files.cells.matching(NSPredicate(format: "label BEGINSWITH %@", item)).firstMatch
        var visited = Set<String>()
        while true {
            var next: XCUIElement?
            var location = ""
            var pending: String?
            let ready = waitUntil(timeout: 15, poll: 0.25) {
                let previous = pending
                pending = nil
                next = nil
                location = ""
                guard let snapshot = try? files.snapshot() else { return false }
                var nodes = snapshot.children
                var cells = Set<String>()
                var hasTarget = false
                var atItem = false
                var atRooSyncMenu = false
                var atLocalMenu = false
                var atRoot = false
                var canOpen = false
                var menu = ""
                var back: String?
                while let node = nodes.popLast() {
                    nodes.append(contentsOf: node.children)
                    guard !node.frame.isEmpty && (snapshot.frame.isEmpty || snapshot.frame.intersects(node.frame)) else { continue }
                    switch node.elementType {
                    case .cell:
                        cells.insert(node.identifier)
                        hasTarget = hasTarget || node.label.hasPrefix(item)
                    case .navigationBar:
                        atRoot = atRoot || node.identifier == "RooSync"
                    case .button where node.label == "\(item), Actions Menu":
                        atItem = true
                        menu = node.label
                    case .button where node.label == "RooSync, Actions Menu":
                        atRooSyncMenu = true
                        menu = node.label
                    case .button where node.label == "On My iPhone, Actions Menu":
                        atLocalMenu = true
                        menu = node.label
                    case .button where node.label.hasSuffix(", Actions Menu"):
                        menu = node.label
                    case .button where node.label == "Open" && node.isEnabled:
                        canOpen = true
                    case .button where node.isEnabled && backButtons.contains(node.identifier):
                        back = node.identifier
                    default: break
                    }
                }
                if let folderMarker, atItem {
                    return cells.contains(folderMarker) && canOpen
                }
                if atRoot || atRooSyncMenu {
                    guard hasTarget else { return false }
                    if folderMarker == nil { return true }
                    location = "RooSync"
                    next = target
                } else if cells.contains(container) {
                    location = container
                    next = files.cells[container]
                } else if atLocalMenu {
                    return false
                } else if cells.contains(local) {
                    location = local
                    next = files.cells[local]
                } else if let back, !menu.isEmpty {
                    location = menu
                    next = files.buttons[back]
                } else {
                    return false
                }
                guard !visited.contains(location), let next, isTappable(next, in: files) else { return false }
                pending = location
                return previous == location
            }
            guard ready else { break }
            guard let next else { return true }
            visited.insert(location)
            tapCenter(of: next, through: screen)
        }
        attachDocumentPickerDiagnostics(in: host, picker: nil, service: files, state: "RooSync-unavailable")
        XCTFail("Could not reach \(item) inside the RooSync container in Files.")
        return false
    }

    @MainActor
    private func chooseFilesFirstFixture(in app: XCUIApplication) -> Bool {
        let picker = XCUIApplication(bundleIdentifier: "com.apple.DocumentManagerUICore.Service")
        guard revealRooSyncContents(in: picker, host: app, item: "Files-first fixture", folderMarker: "inside, md") else {
            return false
        }
        let open = picker.buttons["Open"]
        guard waitUntil(timeout: 15, poll: 0.25, { open.exists && open.isEnabled && isTappable(open, in: picker) }) else {
            attachDocumentPickerDiagnostics(in: app, picker: nil, service: picker, state: "Files-first-unavailable")
            XCTFail("Files did not enable Open for the folder containing inside.md.")
            return false
        }
        tapCenter(of: open, through: app)
        return true
    }

    @MainActor
    private func openFolderSubScreen(_ link: String, titled title: String, in app: XCUIApplication) {
        let linkText = app.staticTexts[link]
        XCTAssertTrue(scrollToReveal(linkText, in: app, timeout: 15))
        linkText.tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 15))
    }

    @MainActor
    private func tapSwitch(_ toggle: XCUIElement) {
        XCTAssertTrue(toggle.isEnabled)
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
    }

    @MainActor
    private func changeSync(toPaused paused: Bool, in app: XCUIApplication) {
        let action = app.buttons[paused ? "Pause syncing" : "Resume syncing"]
        guard scrollToReveal(action, in: app, timeout: 15) else {
            XCTFail("Folder sync action missing")
            return
        }
        action.tap()
        let next = app.buttons[paused ? "Resume syncing" : "Pause syncing"]
        XCTAssertTrue(scrollToReveal(next, in: app, timeout: 15))
    }

    @MainActor
    private func backButton(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "BackButton").firstMatch
    }

    @MainActor
    private func assertFolderScreen(_ label: String, in app: XCUIApplication) {
        XCTAssertTrue(app.navigationBars[label].waitForExistence(timeout: 15))
        let rescan = app.buttons["Rescan now"]
        XCTAssertTrue(scrollToReveal(rescan, in: app, timeout: 15))
    }


    @MainActor
    func testPairingDeepLinkCancelLeavesNoPeer() {
        let invite = pairingInviteFixture()
        let app = appWithTestGUIAddress()
        openInviteDeepLink(invite, in: app)
        XCTAssertTrue(app.staticTexts["invite-fingerprint"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["invite-endpoint"].exists)
        attachScreenshot(named: "pairing-deeplink-connect-sheet")

        app.buttons["invite-cancel"].tap()
        XCTAssertTrue(app.buttons["invite-connect"].waitForNonExistence(timeout: 10))

        XCTAssertTrue(
            waitForEmptyDevicesState(in: app),
            "Cancelling the invite left a peer behind."
        )
    }

    @MainActor
    func testPairingDeepLinkConnectAddsPeerAndReimportIsIdempotent() {
        let invite = pairingInviteFixture()
        guard let peerID = ProcessInfo.processInfo.environment["ROOSYNC_PAIRING_PEER_ID"], !peerID.isEmpty else {
            XCTFail("The pairing peer ID fixture was not provided.")
            return
        }
        let app = appWithTestGUIAddress()
        openInviteDeepLink(invite, in: app)
        XCTAssertTrue(app.staticTexts["invite-fingerprint"].waitForExistence(timeout: 20))
        attachScreenshot(named: "pairing-deeplink-before-connect")
        app.buttons["invite-connect"].tap()
        XCTAssertTrue(
            waitForFolderPicker(in: app, timeout: 30),
            "A successful connect must transition to the folder picker inside the sheet."
        )
        attachScreenshot(named: "pairing-folder-picker")
        tapFolderPickerButton(app.buttons["folder-pick-not-now"], in: app)
        XCTAssertTrue(app.buttons["folder-pick-not-now"].waitForNonExistence(timeout: 15))

        let chooser = app.buttons["choose-folders-\(peerID)"]
        XCTAssertTrue(scrollToReveal(chooser, in: app), "The accepted invite did not add a paired peer row.")
        attachScreenshot(named: "pairing-peer-added")

        openInviteDeepLink(invite, in: app)
        XCTAssertTrue(app.staticTexts["invite-fingerprint"].waitForExistence(timeout: 20))
        app.buttons["invite-connect"].tap()
        XCTAssertTrue(waitForFolderPicker(in: app, timeout: 30))
        XCTAssertFalse(
            app.staticTexts["invite-connect-error"].exists,
            "Reimporting the same invite surfaced an error."
        )
        tapFolderPickerButton(app.buttons["folder-pick-not-now"], in: app)
        XCTAssertTrue(app.buttons["folder-pick-not-now"].waitForNonExistence(timeout: 15))
        attachScreenshot(named: "pairing-peer-reimported")
    }

    @MainActor
    func testPairingFolderPickerSharesExactlyTheChosenFolder() {
        let environment = ProcessInfo.processInfo.environment
        guard let peerID = environment["ROOSYNC_PAIRING_PEER_ID"], !peerID.isEmpty else {
            XCTFail("The pairing peer ID fixture was not provided.")
            return
        }
        let app = appWithTestGUIAddress()
        app.launch()
        XCTAssertTrue(waitForLoadedHome(in: app))

        let addMenu = app.buttons["Add"]
        XCTAssertTrue(addMenu.waitForExistence(timeout: 15))
        addMenu.tap()
        app.buttons["Add app folder"].tap()
        let nameField = app.textFields["Name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 10))
        nameField.tap()
        nameField.typeText("Picker Test Folder")
        app.buttons["Create in RooSync Documents"].tap()
        XCTAssertTrue(app.staticTexts["Picker Test Folder"].waitForExistence(timeout: 20))

        addMenu.tap()
        app.buttons["Add app folder"].tap()
        let privateNameField = app.textFields["Name"]
        XCTAssertTrue(privateNameField.waitForExistence(timeout: 10))
        privateNameField.tap()
        privateNameField.typeText("Picker Test Private")
        app.buttons["Create in RooSync Documents"].tap()
        XCTAssertTrue(app.staticTexts["Picker Test Private"].waitForExistence(timeout: 20))

        let chooser = app.buttons["choose-folders-\(peerID)"]
        XCTAssertTrue(scrollToReveal(chooser, in: app), "The paired peer must offer a choose-folders row.")
        chooser.tap()
        XCTAssertTrue(waitForFolderPicker(in: app, timeout: 15))

        let row = app.buttons["pick-folder-picker-test-folder"]
        let privateRow = app.buttons["pick-folder-picker-test-private"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "The new folder must be offered as an unselected row.")
        XCTAssertTrue(privateRow.waitForExistence(timeout: 10), "The private folder must be offered as an unselected row.")
        XCTAssertEqual(row.value as? String, "Not selected", "The first folder must start unshared.")
        XCTAssertEqual(privateRow.value as? String, "Not selected", "The private folder must start unshared.")
        row.tap()
        XCTAssertEqual(row.value as? String, "Selected", "Tapping the row must stage the folder.")
        XCTAssertTrue(revealInFolderPicker(app.buttons["folder-pick-share"], in: app))
        XCTAssertTrue(app.buttons["folder-pick-share"].isEnabled, "Share must enable once a folder is staged.")
        tapFolderPickerButton(app.buttons["folder-pick-not-now"], in: app)
        XCTAssertTrue(app.buttons["folder-pick-not-now"].waitForNonExistence(timeout: 10))

        XCTAssertTrue(scrollToReveal(chooser, in: app), "The choose-folders row must be reachable after skipping.")
        chooser.tap()
        XCTAssertTrue(waitForFolderPicker(in: app, timeout: 15))
        let rowAgain = app.buttons["pick-folder-picker-test-folder"]
        let privateAgain = app.buttons["pick-folder-picker-test-private"]
        XCTAssertTrue(rowAgain.waitForExistence(timeout: 10), "A skipped folder must not already be shared or staged.")
        XCTAssertEqual(rowAgain.value as? String, "Not selected", "A skipped share must leave the folder unstaged.")
        XCTAssertEqual(privateAgain.value as? String, "Not selected", "The private folder must stay unstaged after skipping.")
        rowAgain.tap()
        XCTAssertEqual(rowAgain.value as? String, "Selected", "The row must stage on tap.")
        XCTAssertTrue(revealInFolderPicker(app.buttons["folder-pick-share"], in: app))
        XCTAssertTrue(app.buttons["folder-pick-share"].isEnabled, "Share must be enabled before pressing.")
        attachScreenshot(named: "picker-one-folder-staged")
        tapFolderPickerButton(app.buttons["folder-pick-share"], in: app)
        XCTAssertTrue(app.buttons["folder-pick-share"].waitForNonExistence(timeout: 30), "The picker must finish after a successful share.")
        attachScreenshot(named: "picker-after-share")

        XCTAssertTrue(scrollToReveal(chooser, in: app), "The choose-folders row must be reachable after sharing.")
        chooser.tap()
        XCTAssertTrue(waitForFolderPicker(in: app, timeout: 15))
        XCTAssertFalse(app.buttons["pick-folder-picker-test-folder"].exists, "An already shared folder must not be offered as a selectable row.")
        let privateAfterShare = app.buttons["pick-folder-picker-test-private"]
        XCTAssertTrue(privateAfterShare.waitForExistence(timeout: 10), "The unshared private folder must still be offered.")
        XCTAssertEqual(privateAfterShare.value as? String, "Not selected", "The private folder must remain unstaged.")
        tapFolderPickerButton(app.buttons["folder-pick-not-now"], in: app)
    }

    @MainActor
    func testPairingRejectsNonTailnetAndGarbageDeepLinks() {
        let environment = ProcessInfo.processInfo.environment
        guard let peerID = environment["ROOSYNC_PAIRING_PEER_ID"], !peerID.isEmpty else {
            XCTFail("The pairing peer ID fixture was not provided.")
            return
        }
        let app = appWithTestGUIAddress()

        let lanInvite = "roosync://pair/v1?id=\(peerID)&endpoint=192.168.1.20%3A22000"
        openInviteDeepLink(lanInvite, in: app)
        XCTAssertFalse(
            app.buttons["invite-connect"].waitForExistence(timeout: 5),
            "A non-tailnet endpoint must not reach the connect sheet."
        )
        dismissErrorAlert(in: app)

        let garbageInvite = "roosync://pair/v1?id=not-an-id&endpoint=100.64.0.1%3A22000"
        openInviteDeepLink(garbageInvite, in: app)
        XCTAssertFalse(
            app.buttons["invite-connect"].waitForExistence(timeout: 5),
            "A garbage device ID must not reach the connect sheet."
        )
        dismissErrorAlert(in: app)

        app.launch()
        XCTAssertTrue(
            waitForEmptyDevicesState(in: app),
            "Rejected invites changed the peer list."
        )
    }

    @MainActor
    func testPairingSelfInviteFailsOnConnect() {
        let environment = ProcessInfo.processInfo.environment
        guard let endpoint = environment["ROOSYNC_PAIRING_ENDPOINT"], !endpoint.isEmpty else {
            XCTFail("The pairing endpoint fixture was not provided.")
            return
        }
        let app = appWithTestGUIAddress()
        app.launch()
        let ownID = readDeviceID(in: app)

        let encoded = endpoint.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? endpoint
        let selfInvite = "roosync://pair/v1?id=\(ownID)&endpoint=\(encoded)"
        openInviteDeepLink(selfInvite, in: app)
        XCTAssertTrue(app.staticTexts["invite-fingerprint"].waitForExistence(timeout: 20))
        app.buttons["invite-connect"].tap()

        XCTAssertTrue(
            app.staticTexts["invite-connect-error"].waitForExistence(timeout: 20),
            "Connecting to the device's own invite must fail on the form."
        )
        XCTAssertTrue(app.buttons["invite-connect"].exists, "The failure must stay on the form.")
        app.buttons["invite-cancel"].tap()
        XCTAssertTrue(
            waitForEmptyDevicesState(in: app),
            "The rejected self invite added a peer."
        )
    }

    @MainActor
    func testPairingAcceptSharedFolder() {
        let environment = ProcessInfo.processInfo.environment
        guard let folderID = environment["ROOSYNC_PAIRING_FOLDER_ID"], !folderID.isEmpty,
              let peerID = environment["ROOSYNC_PAIRING_PEER_ID"], !peerID.isEmpty else {
            XCTFail("The pairing folder and peer fixtures were not provided.")
            return
        }
        let app = appWithTestGUIAddress()
        app.launch()
        XCTAssertTrue(waitForLoadedHome(in: app))

        // The identifier carries the full sharing device ID, not a prefix.
        let acceptButton = app.buttons["accept-folder-\(folderID)-\(peerID)"]
        XCTAssertTrue(acceptButton.waitForExistence(timeout: 60), "The shared folder offer never appeared.")
        attachScreenshot(named: "pairing-folder-offer")
        acceptButton.tap()
        XCTAssertTrue(acceptButton.waitForNonExistence(timeout: 20))
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "folder-row-\(folderID)").firstMatch.waitForExistence(timeout: 30),
            "The accepted folder never appeared in the folder list."
        )
        attachScreenshot(named: "pairing-folder-accepted")
    }

    @MainActor
    func testPairingAcceptsBothOffersForOneFolder() {
        guard let firstPeerID = ProcessInfo.processInfo.environment["ROOSYNC_PAIRING_PEER_ID"], !firstPeerID.isEmpty else {
            XCTFail("The pairing peer ID fixture was not provided.")
            return
        }
        let folderID = "roosync-two-offers"
        let prefix = "accept-folder-\(folderID)-"
        let firstIdentifier = prefix + firstPeerID
        let app = appWithTestGUIAddress()
        app.launch()
        XCTAssertTrue(waitForLoadedHome(in: app))

        let firstAccept = app.buttons[firstIdentifier]
        let otherAccept = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@ AND identifier != %@", prefix, firstIdentifier)
        ).firstMatch
        guard scrollToReveal(firstAccept, in: app, timeout: 60), scrollToReveal(otherAccept, in: app) else {
            XCTFail("Both peers' offers for the one folder must be pending before accepting.")
            return
        }
        XCTAssertNotEqual(otherAccept.identifier, firstIdentifier)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).count, 2)
        attachScreenshot(named: "pairing-two-offers-pending")

        firstAccept.tap()
        otherAccept.tap()
        XCTAssertTrue(firstAccept.waitForNonExistence(timeout: 30), "The first offer stayed pending.")
        XCTAssertTrue(otherAccept.waitForNonExistence(timeout: 30), "The other offer stayed pending.")
        XCTAssertTrue(visibleFolderRow(folderID, in: app).exists)
        XCTAssertEqual(
            app.buttons.matching(identifier: "folder-row-\(folderID)").count,
            1,
            "The folder offered by both peers must exist once."
        )
        attachScreenshot(named: "pairing-two-offers-accepted")
    }

    @MainActor
    func testPairingEncryptedShareToUntrustedPeer() {
        guard let peerID = ProcessInfo.processInfo.environment["ROOSYNC_PAIRING_PEER_ID"], !peerID.isEmpty else {
            XCTFail("The pairing peer ID fixture was not provided.")
            return
        }
        let app = appWithTestGUIAddress()
        app.launch()
        XCTAssertTrue(waitForLoadedHome(in: app))

        let chooser = app.buttons["choose-folders-\(peerID)"]
        XCTAssertTrue(scrollToReveal(chooser, in: app), "The untrusted peer must offer a choose-folders row.")
        chooser.tap()
        XCTAssertTrue(waitForFolderPicker(in: app, timeout: 15))

        let privateRow = app.buttons["pick-folder-picker-test-private"]
        XCTAssertTrue(privateRow.waitForExistence(timeout: 10), "The unshared private folder must be offered.")
        privateRow.tap()
        XCTAssertEqual(privateRow.value as? String, "Selected", "The row must stage on tap.")
        let passwordField = app.secureTextFields["pick-password-picker-test-private"]
        XCTAssertTrue(passwordField.waitForExistence(timeout: 10), "An untrusted peer must require the secure folder password field.")
        XCTAssertTrue(revealInFolderPicker(app.buttons["folder-pick-share"], in: app))
        XCTAssertFalse(app.buttons["folder-pick-share"].isEnabled, "Share must stay disabled until the password is provided.")

        tapFolderPickerButton(app.buttons["folder-pick-not-now"], in: app)
        XCTAssertTrue(app.buttons["folder-pick-not-now"].waitForNonExistence(timeout: 10))

        XCTAssertTrue(scrollToReveal(chooser, in: app), "The choose-folders row must be reachable after the encrypted skip.")
        chooser.tap()
        XCTAssertTrue(waitForFolderPicker(in: app, timeout: 15))
        let privateAgain = app.buttons["pick-folder-picker-test-private"]
        XCTAssertTrue(privateAgain.waitForExistence(timeout: 10), "A skipped encrypted share must leave the folder unshared.")
        XCTAssertEqual(privateAgain.value as? String, "Not selected", "The folder must stay unstaged after skipping.")
        privateAgain.tap()
        XCTAssertEqual(privateAgain.value as? String, "Selected", "The row must stage on the second pass.")
        let alreadyEncryptedRow = app.buttons["pick-folder-picker-already-encrypted"]
        if !alreadyEncryptedRow.waitForExistence(timeout: 5) {
            app.collectionViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(alreadyEncryptedRow.waitForExistence(timeout: 10), "The receiveencrypted fixture folder must be offered.")
        if alreadyEncryptedRow.value as? String != "Selected" { alreadyEncryptedRow.tap() }
        XCTAssertEqual(alreadyEncryptedRow.value as? String, "Selected", "The receiveencrypted folder must stage on tap.")
        XCTAssertFalse(
            app.secureTextFields["pick-password-picker-already-encrypted"].waitForExistence(timeout: 1.5),
            "A receiveencrypted folder must not prompt for a per-folder password."
        )
        let fieldAgain = app.secureTextFields["pick-password-picker-test-private"]
        XCTAssertTrue(fieldAgain.waitForExistence(timeout: 10))
        fieldAgain.tap()
        fieldAgain.typeText("e2e-synthetic-test-value")
        fieldAgain.typeText("\n")
        XCTAssertTrue(revealInFolderPicker(app.buttons["folder-pick-share"], in: app))
        XCTAssertTrue(app.buttons["folder-pick-share"].isEnabled, "Share must enable once the password is provided.")
        attachScreenshot(named: "encrypted-share-staged")
        tapFolderPickerButton(app.buttons["folder-pick-share"], in: app)
        XCTAssertTrue(app.buttons["folder-pick-share"].waitForNonExistence(timeout: 30), "The picker must finish after the encrypted share.")
        attachScreenshot(named: "encrypted-share-after")
    }

    @MainActor
    func testPairingLANPolicyDisconnectAndRestore() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let folderID = environment["ROOSYNC_PAIRING_FOLDER_ID"], !folderID.isEmpty,
              let peerVault = environment["ROOSYNC_PAIRING_PEER_VAULT"], !peerVault.isEmpty,
              let markerPrefix = environment["ROOSYNC_PAIRING_LAN_MARKER_PREFIX"], !markerPrefix.isEmpty,
              let peer = PeerREST(environment: environment) else {
            XCTFail("The LAN policy fixtures (loopback peer REST, vault, marker prefix) were not provided.")
            return
        }
        let app = appWithTestGUIAddress()
        app.launch()
        let appID = readDeviceID(in: app)
        XCTAssertEqual(appID.count, 63, "The app did not show its full device ID.")

        setLANOnly(false, in: app)
        XCTAssertTrue(
            waitUntil(timeout: 150) { peer.isConnected(appID) == true },
            "The app never connected to the disposable peer before LAN only was enabled."
        )
        let firstAppState = app.state
        XCTAssertEqual(firstAppState, .runningForeground)
        attachScreenshot(named: "lan-policy-connected-before")

        setLANOnly(true, in: app)
        XCTAssertTrue(
            waitUntil(timeout: 60) { peer.isConnected(appID) == false },
            "Enabling LAN only did not disconnect the tailnet peer."
        )
        XCTAssertEqual(app.state, .runningForeground, "The app must stay alive while blocked.")

        let marker = "\(markerPrefix)-\(UUID().uuidString).txt"
        let markerURL = URL(fileURLWithPath: peerVault).appendingPathComponent(marker)
        try "lan-marker \(marker)\n".write(to: markerURL, atomically: true, encoding: .utf8)
        _ = peer.request("POST", "/rest/db/scan", query: ["folder": folderID])
        XCTAssertTrue(
            waitUntil(timeout: 60) { peer.request("GET", "/rest/db/file", query: ["folder": folderID, "file": marker]).status == 200 },
            "The peer never indexed the fresh marker."
        )
        XCTAssertTrue(
            waitUntil(timeout: 60) { peer.remoteNeed(folderID, appID)?.contains(marker) == true },
            "The peer does not report the blocked app as needing the marker."
        )
        let blockedDeadline = Date().addingTimeInterval(15)
        while Date() < blockedDeadline {
            XCTAssertEqual(peer.isConnected(appID), false, "The peer reconnected while LAN only was on.")
            XCTAssertEqual(peer.remoteNeed(folderID, appID)?.contains(marker), true, "The marker arrived while LAN only was on.")
            Thread.sleep(forTimeInterval: 3)
        }
        XCTAssertEqual(app.state, .runningForeground)
        attachScreenshot(named: "lan-policy-blocked")

        setLANOnly(false, in: app)
        XCTAssertTrue(
            waitUntil(timeout: 150) { peer.isConnected(appID) == true },
            "Disabling LAN only did not reconnect the tailnet peer."
        )
        XCTAssertTrue(
            waitUntil(timeout: 150) {
                peer.remoteNeed(folderID, appID).map { !$0.contains(marker) } == true
                    && peer.completion(folderID, appID) == 100
            },
            "The marker never reached the app after LAN only was disabled."
        )
        XCTAssertEqual(app.state, .runningForeground, "The same app instance must still be running after restore.")
        attachScreenshot(named: "lan-policy-restored")
    }

    @MainActor
    func testConflictListIgnoresFoldersAndUnparseableNames() {
        let app = appWithTestGUIAddress()
        app.launch()
        openE2EFolder(in: app)

        let conflicts = app.staticTexts["Conflicts"]
        XCTAssertTrue(scrollToReveal(conflicts, in: app, timeout: 15))
        conflicts.tap()

        let realConflict = app.staticTexts["Filter note.sync-conflict-20260101-120000-ABCDEFG.md"]
        XCTAssertTrue(realConflict.waitForExistence(timeout: 30), "The parseable conflict copy was not listed.")
        XCTAssertFalse(app.staticTexts["notes.sync-conflict-20260101-120000-ABCDEFG"].exists,
            "A directory whose name merely contains the conflict marker was listed.")
        XCTAssertFalse(app.staticTexts["x.sync-conflict-garbage.md"].exists,
            "A file with an unparseable conflict name was listed.")

        let keepOriginal = app.buttons["conflict-keep-current-Filter note.sync-conflict-20260101-120000-ABCDEFG.md"]
        guard scrollToReveal(keepOriginal, in: app, timeout: 20), keepOriginal.isEnabled else {
            return XCTFail("The filter note needs an original to keep.")
        }
        keepOriginal.tap()
        XCTAssertTrue(app.staticTexts["No conflicts"].waitForExistence(timeout: 30),
            "Keeping the original listed version did not reach the empty state.")
    }

    @MainActor
    private func inactiveSyncWindowArguments() -> [String] {
        let calendar = Calendar.current
        let now = Date()
        var start = calendar.date(byAdding: .hour, value: 2, to: now) ?? now
        var end = calendar.date(byAdding: .hour, value: 3, to: now) ?? now
        if calendar.component(.day, from: now) != calendar.component(.day, from: start)
            || calendar.component(.day, from: now) != calendar.component(.day, from: end) {
            start = calendar.date(byAdding: .hour, value: -3, to: now) ?? now
            end = calendar.date(byAdding: .hour, value: -2, to: now) ?? now
        }
        let startMinutes = calendar.component(.hour, from: start) * 60 + calendar.component(.minute, from: start)
        let endMinutes = calendar.component(.hour, from: end) * 60 + calendar.component(.minute, from: end)
        return ["-windowStartMinutes", "\(startMinutes)", "-windowEndMinutes", "\(endMinutes)"]
    }

    @MainActor
    func testScheduledHoursPauseFoldersWithReason() {
        let app = appWithTestGUIAddress()
        app.launchArguments += inactiveSyncWindowArguments()
        app.launch()
        XCTAssertTrue(waitForLoadedHome(in: app))

        let settingsTab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 20))
        settingsTab.tap()

        let syncPicker = app.buttons["settings-sync-hours"]
        XCTAssertTrue(syncPicker.waitForExistence(timeout: 15))
        syncPicker.tap()
        let scheduled = app.buttons["During set hours"]
        XCTAssertTrue(scheduled.waitForExistence(timeout: 10))
        scheduled.tap()
        var windowStart = app.datePickers["settings-window-start"]
        if !windowStart.exists {
            windowStart = app.descendants(matching: .any).matching(identifier: "settings-window-start").firstMatch
        }
        XCTAssertTrue(windowStart.waitForExistence(timeout: 10), "The window pickers did not appear after choosing set hours.")
        attachScreenshot(named: "settings-scheduled-hours")

        let save = app.buttons["settings-save"]
        let list = app.collectionViews.firstMatch
        for _ in 0..<8 where !(save.exists && save.isHittable) {
            list.swipeUp()
        }
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        save.tap()
        XCTAssertTrue(
            waitUntil(timeout: 30) { save.label == "Save settings" && save.isEnabled },
            "Saving settings never finished."
        )
        XCTAssertFalse(app.alerts.firstMatch.exists, "Saving the schedule surfaced an error.")

        app.tabBars.buttons["Folders"].tap()
        XCTAssertTrue(app.staticTexts["Paused"].firstMatch.waitForExistence(timeout: 40),
            "The folder row never showed Paused outside the sync window.")
        let detail = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@",
            "folder-detail-", "Paused until"
        )).firstMatch
        XCTAssertTrue(
            scrollToReveal(detail, in: app, timeout: 15),
            "The paused folder caption never scrolled into view."
        )
        attachScreenshot(named: "folder-list-paused-caption")

        settingsTab.tap()
        let settingsForm = app.collectionViews.firstMatch
        let syncPickerAgain = app.buttons["settings-sync-hours"]
        for _ in 0..<10 where !(syncPickerAgain.exists && syncPickerAgain.isHittable) {
            settingsForm.swipeDown()
        }
        XCTAssertTrue(syncPickerAgain.waitForExistence(timeout: 15))
        syncPickerAgain.tap()
        let anytime = app.buttons["Anytime"]
        XCTAssertTrue(anytime.waitForExistence(timeout: 10))
        anytime.tap()
        let saveAgain = app.buttons["settings-save"]
        for _ in 0..<8 where !(saveAgain.exists && saveAgain.isHittable) {
            list.swipeUp()
        }
        XCTAssertTrue(saveAgain.waitForExistence(timeout: 10))
        saveAgain.tap()
        XCTAssertTrue(
            waitUntil(timeout: 30) { saveAgain.label == "Save settings" && saveAgain.isEnabled },
            "Saving Anytime never finished."
        )
        app.tabBars.buttons["Folders"].tap()
        XCTAssertTrue(
            waitUntil(timeout: 40) { !app.staticTexts["Paused"].firstMatch.exists },
            "The folder stayed Paused after switching back to Anytime."
        )
    }


    @MainActor
    func testRenamePairedDevice() {
        let app = appWithTestGUIAddress()
        app.launch()
        XCTAssertTrue(waitForLoadedHome(in: app))

        let anyChooser = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "choose-folders-")).firstMatch
        XCTAssertTrue(
            scrollToReveal(anyChooser, in: app, timeout: 30),
            "No paired device row appeared."
        )
        XCTAssertTrue(anyChooser.isHittable, "The paired device row never scrolled into view.")
        let cell = app.cells.containing(.any, identifier: anyChooser.identifier).firstMatch
        let target = cell.exists ? cell : anyChooser
        target.press(forDuration: 1.2)
        let rename = app.buttons["Rename"]
        XCTAssertTrue(rename.waitForExistence(timeout: 10), "The context menu Rename action did not appear.")
        rename.tap()

        let renameAlert = app.alerts.firstMatch
        XCTAssertTrue(renameAlert.waitForExistence(timeout: 10), "The rename alert did not appear.")
        let field = renameAlert.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "The rename field did not appear in the alert.")
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        let originalName = (field.value as? String) ?? ""
        if !originalName.isEmpty {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: originalName.count + 5))
        }
        field.typeText("Studio Mac")
        XCTAssertEqual(field.value as? String, "Studio Mac",
            "The rename field did not end up with exactly the new name, got: \(String(describing: field.value))")
        attachScreenshot(named: "rename-device-alert")
        let saveButton = renameAlert.buttons["Save"].firstMatch
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5), "The rename Save button is missing.")
        saveButton.tap()

        XCTAssertTrue(app.staticTexts["paired-device-name-Studio Mac"].waitForExistence(timeout: 30),
            "The renamed device never showed its new name.")
        let presence = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "device-presence-")).firstMatch
        XCTAssertTrue(
            scrollToReveal(presence, in: app, timeout: 15),
            "The device presence caption never scrolled into view."
        )
        attachScreenshot(named: "device-row-renamed-presence")

        guard !originalName.isEmpty else { return }
        let restoreChooser = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "choose-folders-")).firstMatch
        XCTAssertTrue(scrollToReveal(restoreChooser, in: app, timeout: 20))
        let restoreCell = app.cells.containing(.any, identifier: restoreChooser.identifier).firstMatch
        let restoreTarget = restoreCell.exists ? restoreCell : restoreChooser
        restoreTarget.press(forDuration: 1.2)
        let renameAgain = app.buttons["Rename"]
        XCTAssertTrue(renameAgain.waitForExistence(timeout: 10), "The context menu Rename action did not appear for the restore.")
        renameAgain.tap()
        let restoreAlert = app.alerts.firstMatch
        XCTAssertTrue(restoreAlert.waitForExistence(timeout: 10), "The restore rename alert did not appear.")
        let restoreField = restoreAlert.textFields.firstMatch
        restoreField.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        if let current = restoreField.value as? String, !current.isEmpty {
            restoreField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count + 5))
        }
        restoreField.typeText(originalName)
        XCTAssertEqual(restoreField.value as? String, originalName,
            "The restore field did not end up with the original name, got: \(String(describing: restoreField.value))")
        restoreAlert.buttons["Save"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["paired-device-name-\(originalName)"].waitForExistence(timeout: 30),
            "The device name never restored to \(originalName).")
    }

    @MainActor
    func testSpeedPresetPersists() {
        let app = appWithTestGUIAddress()
        app.launch()
        let settingsTab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 20))
        settingsTab.tap()

        let upload = app.buttons["settings-upload-speed"]
        let form = app.collectionViews.firstMatch
        for _ in 0..<10 where !upload.isHittable {
            form.swipeUp()
        }
        XCTAssertTrue(upload.waitForExistence(timeout: 15))
        XCTAssertTrue(upload.isHittable, "The Upload picker never scrolled into view.")
        upload.tap()
        let gentle = app.buttons["Gentle, 1 MB/s"]
        XCTAssertTrue(gentle.waitForExistence(timeout: 10))
        gentle.tap()
        let speedSection = app.staticTexts["Speed"]
        let settingsList = app.collectionViews.firstMatch
        for _ in 0..<8 where !speedSection.isHittable {
            settingsList.swipeUp()
        }
        attachScreenshot(named: "settings-speed-section")

        let save = app.buttons["settings-save"]
        let list = app.collectionViews.firstMatch
        for _ in 0..<8 where !(save.exists && save.isHittable) {
            list.swipeUp()
        }
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        save.tap()
        XCTAssertTrue(
            waitUntil(timeout: 30) { save.label == "Save settings" && save.isEnabled },
            "Saving settings never finished."
        )
        XCTAssertFalse(app.alerts.firstMatch.exists, "Saving the speed preset surfaced an error.")

        app.tabBars.buttons["Folders"].tap()
        settingsTab.tap()
        let uploadAgain = app.buttons["settings-upload-speed"]
        let reopenedForm = app.collectionViews.firstMatch
        for _ in 0..<10 where !uploadAgain.isHittable {
            reopenedForm.swipeUp()
        }
        XCTAssertTrue(uploadAgain.waitForExistence(timeout: 15))
        XCTAssertTrue(
            waitUntil(timeout: 15) {
                (uploadAgain.value as? String)?.contains("Gentle") == true
                    || (uploadAgain.label as String).contains("Gentle")
                    || app.staticTexts["Gentle, 1 MB/s"].exists
            },
            "The Upload picker did not keep the Gentle preset."
        )
    }

    @MainActor
    private func setLANOnly(_ enabled: Bool, in app: XCUIApplication) {
        let settingsTab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 20))
        settingsTab.tap()
        let toggle = app.switches["settings-lan-only"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 20))
        let wanted = enabled ? "1" : "0"
        if (toggle.value as? String) != wanted {
            tapSwitch(toggle)
        }
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", wanted), object: toggle)], timeout: 10),
            .completed,
            "The LAN only switch did not change."
        )
        let save = app.buttons["settings-save"]
        let list = app.collectionViews.firstMatch
        for _ in 0..<8 where !(save.exists && save.isHittable) {
            list.swipeUp()
        }
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        save.tap()
        XCTAssertTrue(
            waitUntil(timeout: 30) { save.label == "Save settings" && save.isEnabled },
            "Saving settings never finished."
        )
        XCTAssertFalse(app.alerts.firstMatch.exists, "Saving LAN only surfaced an error.")
        list.swipeDown()
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval, poll: TimeInterval = 2, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(poll))
        } while Date() < deadline
        return condition()
    }


    @MainActor
    private func waitForEmptyDevicesState(in app: XCUIApplication, timeout: TimeInterval = 6) -> Bool {
        let title = app.staticTexts["first-run-title"]
        guard title.waitForExistence(timeout: timeout) else { return false }
        let qr = app.buttons.matching(NSPredicate(format: "identifier IN %@", ["first-run-show-my-qr", "show-my-qr"])).firstMatch
        guard qr.waitForExistence(timeout: timeout) else { return false }
        return !app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "choose-folders-")).firstMatch.exists
    }

    @MainActor
    private func waitForLoadedHome(in app: XCUIApplication, timeout: TimeInterval = 30) -> Bool {
        app.buttons.matching(NSPredicate(format: "identifier IN %@", ["first-run-show-my-qr", "show-my-qr"])).firstMatch.waitForExistence(timeout: timeout)
    }

    @MainActor
    private func readDeviceID(in app: XCUIApplication) -> String {
        let qr = app.buttons.matching(NSPredicate(format: "identifier IN %@", ["first-run-show-my-qr", "show-my-qr"])).firstMatch
        guard qr.waitForExistence(timeout: 30) else { XCTFail("The QR action is missing."); return "" }
        qr.tap()
        let identity = app.staticTexts["device-id"]
        guard identity.waitForExistence(timeout: 15) else { XCTFail("No device ID in the QR sheet."); return "" }
        let id = identity.label
        XCTAssertEqual(id.count, 63)
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", id)).count, 1)
        app.buttons["first-run-qr-cancel"].tap()
        XCTAssertTrue(identity.waitForNonExistence(timeout: 10))
        return id
    }

    @MainActor
    private func appWithTestGUIAddress() -> XCUIApplication {
        let app = XCUIApplication()
        if let gui = ProcessInfo.processInfo.environment["ROOSYNC_TEST_GUI_ADDRESS"], !gui.isEmpty {
            app.launchEnvironment["STGUIADDRESS"] = gui
        }
        return app
    }

    @MainActor
    private func pairingInviteFixture() -> String {
        guard let invite = ProcessInfo.processInfo.environment["ROOSYNC_PAIRING_INVITE"], !invite.isEmpty else {
            XCTFail("The pairing invite fixture was not provided.")
            return ""
        }
        return invite
    }

    @MainActor
    private func openInviteDeepLink(_ invite: String, in app: XCUIApplication) {
        guard let url = URL(string: invite) else {
            XCTFail("The invite fixture is not a URL.")
            return
        }
        app.open(url)
    }

    @MainActor
    private func dismissErrorAlert(in app: XCUIApplication) {
        let alert = app.alerts.firstMatch
        if alert.waitForExistence(timeout: 10) {
            alert.buttons["OK"].tap()
        }
    }

    @MainActor
    private func paste(_ text: String, into field: XCUIElement, in app: XCUIApplication) {
        UIPasteboard.general.string = text
        field.tap()
        var pasteItem = app.menuItems["Paste"]
        if !pasteItem.waitForExistence(timeout: 3) {
            field.press(forDuration: 1.1)
            pasteItem = app.menuItems["Paste"]
        }
        if !pasteItem.waitForExistence(timeout: 5) {
            field.tap()
            pasteItem = app.menuItems["Paste"]
        }
        XCTAssertTrue(pasteItem.waitForExistence(timeout: 5), "The paste menu did not appear.")
        pasteItem.tap()
    }

    @MainActor
    private func tapAddMenu(in app: XCUIApplication) {
        let addMenu = app.buttons["Add"]
        XCTAssertTrue(addMenu.waitForExistence(timeout: 30))
        addMenu.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    @MainActor
    private func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func attachDocumentPickerDiagnostics(
        in app: XCUIApplication,
        picker: XCUIElement?,
        service: XCUIApplication? = nil,
        state: String
    ) {
        if let service {
            let serviceHierarchy = XCTAttachment(string: service.debugDescription)
            serviceHierarchy.name = "Document manager service \(state) accessibility hierarchy"
            serviceHierarchy.lifetime = .keepAlways
            add(serviceHierarchy)
        }
        if let picker {
            let pickerHierarchy = XCTAttachment(string: picker.debugDescription)
            pickerHierarchy.name = "Document picker \(state) accessibility hierarchy"
            pickerHierarchy.lifetime = .keepAlways
            add(pickerHierarchy)
        }
        let hostHierarchy = XCTAttachment(string: "Host app state: \(app.state.rawValue)\n\(app.debugDescription)")
        hostHierarchy.name = "Host app \(state) accessibility hierarchy"
        hostHierarchy.lifetime = .keepAlways
        add(hostHierarchy)
        attachScreenshot(named: "Document picker \(state)")
    }

    @MainActor
    private func attachKeyboardFocusFailureDiagnostics(in app: XCUIApplication, field: XCUIElement) {
        let keyboard = app.keyboards.firstMatch
        let state = """
        appState=\(app.state)
        fieldExists=\(field.exists)
        fieldHittable=\(field.isHittable)
        keyboardExists=\(keyboard.exists)
        """

        let stateAttachment = XCTAttachment(string: String(state.prefix(2048)))
        stateAttachment.name = "Self-add keyboard focus state"
        add(stateAttachment)

        let hierarchyAttachment = XCTAttachment(string: String(app.debugDescription.prefix(12000)))
        hierarchyAttachment.name = "Self-add failure-time UI hierarchy"
        add(hierarchyAttachment)

        let screenshotAttachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshotAttachment.name = "Self-add failure-time screenshot"
        add(screenshotAttachment)
    }

    @MainActor
    private func openE2EFolder(in app: XCUIApplication) {
        XCTAssertTrue(app.collectionViews.firstMatch.waitForExistence(timeout: 30))
        openFolder("roosync-e2e-vault", in: app)
    }

    @MainActor
    private func addDeviceThroughForm(id: String, name: String, in app: XCUIApplication) {
        tapAddMenu(in: app)
        app.buttons["Add device"].tap()
        let idField = app.descendants(matching: .any).matching(identifier: "device-id-entry").firstMatch
        XCTAssertTrue(idField.waitForExistence(timeout: 15))
        idField.tap()
        idField.typeText(id)
        if !name.isEmpty {
            let nameField = app.textFields["Name"]
            nameField.tap()
            nameField.typeText(name)
            XCTAssertEqual(nameField.value as? String, name)
        }
        let addButton = app.buttons["add-device-confirmation"]
        addButton.tap()
        XCTAssertTrue(app.staticTexts["manual-device-full-id"].waitForExistence(timeout: 10))
        addButton.tap()
        let notNow = app.buttons["folder-pick-not-now"]
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = "Folders for \(displayName.isEmpty ? String(id.prefix(7)) : displayName)"
        XCTAssertTrue(
            app.navigationBars[title].waitForExistence(timeout: 30),
            "A successful manual add must transition to the folder picker inside the same sheet."
        )
        tapFolderPickerButton(notNow, in: app)
        XCTAssertTrue(notNow.waitForNonExistence(timeout: 15))
    }

    @MainActor
    private func shareUnnamedFolder(withUnnamedDevices deviceIDs: [String], in app: XCUIApplication) {
        visibleFolderRow("roosync-e2e-unnamed-folder", in: app).tap()
        openFolderSubScreen("Share with devices", titled: "Share folder", in: app)
        for deviceID in deviceIDs {
            let toggle = app.switches[String(deviceID.prefix(7))]
            XCTAssertTrue(scrollToReveal(toggle, in: app, timeout: 15))
            XCTAssertTrue(waitUntil(timeout: 15) { toggle.isEnabled && (toggle.value as? String) != nil })
            XCTAssertEqual(toggle.value as? String, "0")
            tapSwitch(toggle)
            let shared = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", "1"),
                object: app.switches["share-device-\(deviceID)"]
            )
            XCTAssertEqual(XCTWaiter.wait(for: [shared], timeout: 15), .completed)
        }
    }

    @MainActor
    private func assertPairedDeviceVisible(_ name: String, in app: XCUIApplication) {
        let folderList = app.collectionViews.firstMatch
        XCTAssertTrue(folderList.waitForExistence(timeout: 15))
        let pairedDevice = app.staticTexts["paired-device-name-\(name)"]
        guard scrollToReveal(pairedDevice, in: app, timeout: 15, fullyVisible: true) else {
            return XCTFail("The paired device name was not fully visible.")
        }
        XCTAssertEqual(pairedDevice.label, name)
    }

    @MainActor
    private func tapOffer(_ button: XCUIElement, in app: XCUIApplication, timeout: TimeInterval, file: StaticString = #filePath, line: UInt = #line) {
        guard button.waitForExistence(timeout: timeout) else { XCTFail("The share offer did not appear.", file: file, line: line); return }
        let list = app.collectionViews.firstMatch
        let viewport = list.frame.intersection(app.frame)
        let navigation = app.navigationBars.firstMatch
        let tabBar = app.tabBars.firstMatch
        let top = navigation.exists ? max(viewport.minY, navigation.frame.maxY) : viewport.minY
        let bottom = tabBar.exists ? min(viewport.maxY, tabBar.frame.minY) : viewport.maxY
        for _ in 0..<8 {
            let frame = button.frame
            if frame.isEmpty { break }
            if frame.midY >= bottom { list.swipeUp() } else if frame.midY <= top { list.swipeDown() } else { break }
        }
        var previous = CGRect.null
        var stableStart: Date?
        var settled = false
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            guard button.exists, button.isHittable else {
                previous = .null
                stableStart = nil
                continue
            }
            let current = button.frame
            let visible = !current.isEmpty && current.midY > top && current.midY < bottom
            if visible && current == previous {
                if stableStart == nil { stableStart = Date() }
                if let start = stableStart, Date().timeIntervalSince(start) >= 0.5 {
                    settled = true
                    break
                }
            } else {
                stableStart = nil
            }
            previous = current
        }
        guard settled else { XCTFail("The share offer did not settle on screen.", file: file, line: line); return }
        guard button.frame == previous, button.isHittable else { XCTFail("The share offer moved before the tap.", file: file, line: line); return }
        tapCenter(of: button, through: app)
    }

    @MainActor
    private func tapCenter(of element: XCUIElement, through app: XCUIApplication) {
        let frame = element.frame
        screenPoint(CGPoint(x: frame.midX, y: frame.midY), in: app).tap()
    }

    @MainActor
    private func screenPoint(_ point: CGPoint, in app: XCUIApplication) -> XCUICoordinate {
        let origin = app.frame.origin
        return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x - origin.x, dy: point.y - origin.y))
    }

    @MainActor
    private func currentFrame(of element: XCUIElement) -> CGRect {
        guard element.exists, let snapshot = try? element.snapshot() else { return .zero }
        return snapshot.frame
    }

    @MainActor
    private func isTappable(_ element: XCUIElement, in host: XCUIApplication) -> Bool {
        guard element.exists, let target = try? element.snapshot(), !target.frame.isEmpty,
              let root = try? host.snapshot() else { return false }
        var nodes: [(node: XCUIElementSnapshot, clip: CGRect)] = [(root, .infinite)]
        while let (node, clip) = nodes.popLast() {
            let visible = node.frame.isEmpty ? clip : clip.intersection(node.frame)
            if node.elementType == target.elementType, node.identifier == target.identifier,
               node.label == target.label, node.frame == target.frame {
                return !visible.isEmpty && element.isHittable
            }
            nodes.append(contentsOf: node.children.map { ($0, visible) })
        }
        return false
    }

    @MainActor
    private func pendingFolderRow(_ folderID: String, in app: XCUIApplication) -> XCUIElement {
        app.cells.containing(NSPredicate(format: "identifier BEGINSWITH %@", "accept-folder-\(folderID)-")).firstMatch
    }

    @MainActor
    private func scrollToReveal(
        _ element: XCUIElement,
        in app: XCUIApplication,
        timeout: TimeInterval = 30,
        fullyVisible: Bool = false,
        within container: XCUIElement? = nil
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        let lists = app.collectionViews
        let nav = app.navigationBars.firstMatch
        let bar = app.tabBars.firstMatch
        var towardEnd = true
        var previousEdge = CGRect.zero
        while true {
            let row = currentFrame(of: element)
            let candidates = container.map { [$0] } ?? lists.allElementsBoundByAccessibilityElement
            let visibleLists = candidates.compactMap { list -> (list: XCUIElement, frame: CGRect)? in
                let frame = currentFrame(of: list)
                return frame.isEmpty ? nil : (list, frame)
            }
            let containing = visibleLists.first { !row.isEmpty && $0.frame.minX <= row.midX && row.midX <= $0.frame.maxX }
            guard let selected = containing ?? visibleLists.max(by: { $0.frame.width < $1.frame.width }) else {
                if !fullyVisible && element.exists && element.isHittable { return true }
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0, (container ?? lists.firstMatch).waitForExistence(timeout: remaining) else { return false }
                continue
            }
            if !row.isEmpty {
                let frame = selected.frame.intersection(app.frame)
                let navFrame = container == nil ? currentFrame(of: nav) : .zero
                let barFrame = container == nil ? currentFrame(of: bar) : .zero
                let top = navFrame.isEmpty ? frame.minY : max(frame.minY, navFrame.maxY)
                let bottom = barFrame.isEmpty ? frame.maxY : min(frame.maxY, barFrame.minY)
                let visible = fullyVisible ? row.minY >= top && row.maxY <= bottom : row.midY > top && row.midY < bottom
                if visible && element.isHittable { return true }
                towardEnd = row.midY >= (top + bottom) / 2
                previousEdge = .zero
            } else {
                let current = currentFrame(of: selected.list.cells.firstMatch)
                if !current.isEmpty && current == previousEdge { towardEnd.toggle() }
                previousEdge = current
            }
            guard Date() < deadline else { return false }
            let upper = CGPoint(x: selected.frame.midX, y: selected.frame.minY + selected.frame.height * 0.32)
            let lower = CGPoint(x: selected.frame.midX, y: selected.frame.minY + selected.frame.height * 0.7)
            let start = screenPoint(towardEnd ? lower : upper, in: app)
            let end = screenPoint(towardEnd ? upper : lower, in: app)
            start.press(forDuration: 0.05, thenDragTo: end)
        }
    }

    @MainActor
    private func waitForFolderPicker(in app: XCUIApplication, timeout: TimeInterval = 15) -> Bool {
        app.navigationBars.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ OR label BEGINSWITH %@",
            "Folders for ", "Folders for "
        )).firstMatch.waitForExistence(timeout: timeout)
    }

    @MainActor
    private func revealInFolderPicker(_ element: XCUIElement, in app: XCUIApplication, timeout: TimeInterval = 20) -> Bool {
        let sheet = app.collectionViews.containing(.button, identifier: "pick-external-folder").firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.exists && element.isHittable { return true }
            if sheet.exists { sheet.swipeUp() } else { app.swipeUp() }
            usleep(400_000)
        }
        return element.exists && element.isHittable
    }

    @MainActor
    private func tapFolderPickerButton(_ button: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        guard revealInFolderPicker(button, in: app) else {
            XCTFail("The \(button.identifier) button never became visible in the folder picker.", file: file, line: line)
            return
        }
        button.tap()
    }

    @MainActor
    private func visibleFolderRow(_ folderID: String, in app: XCUIApplication) -> XCUIElement {
        let folderList = app.collectionViews.firstMatch
        XCTAssertTrue(folderList.waitForExistence(timeout: 15))
        let folder = app.descendants(matching: .any)
            .matching(identifier: "folder-row-\(folderID)")
            .firstMatch
        XCTAssertTrue(scrollToReveal(folder, in: app, fullyVisible: true))
        XCTAssertTrue(folder.waitForExistence(timeout: 30))
        XCTAssertTrue(folder.isHittable)
        return folder
    }

    @MainActor
    private func openFolder(_ folderID: String, in app: XCUIApplication) {
        visibleFolderRow(folderID, in: app).tap()
    }
}

private struct PeerREST {
    let base: URL
    private let apiKey: String

    init?(environment: [String: String]) {
        guard let gui = environment["ROOSYNC_PAIRING_PEER_GUI"], gui.hasPrefix("127.0.0.1:"),
              let key = environment["ROOSYNC_PAIRING_PEER_API_KEY"], !key.isEmpty,
              let base = URL(string: "http://\(gui)") else {
            return nil
        }
        self.base = base
        self.apiKey = key
    }

    func request(_ method: String, _ path: String, query: [String: String] = [:]) -> (status: Int, data: Data?) {
        var components = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty {
            components?.queryItems = query.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components?.url else { return (0, nil) }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = method
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let box = ResponseBox()
        session.dataTask(with: request) { data, response, _ in
            box.store((response as? HTTPURLResponse)?.statusCode ?? 0, data)
        }.resume()
        return box.wait(seconds: 15)
    }

    private final class ResponseBox: @unchecked Sendable {
        private let lock = NSLock()
        private let done = DispatchSemaphore(value: 0)
        private var status = 0
        private var data: Data?

        func store(_ status: Int, _ data: Data?) {
            lock.lock()
            self.status = status
            self.data = data
            lock.unlock()
            done.signal()
        }

        func wait(seconds: Double) -> (status: Int, data: Data?) {
            guard done.wait(timeout: .now() + seconds) == .success else { return (0, nil) }
            lock.lock()
            defer { lock.unlock() }
            return (status, data)
        }
    }

    private func json(_ path: String, query: [String: String] = [:]) -> [String: Any]? {
        let response = request("GET", path, query: query)
        guard response.status == 200, let data = response.data else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func isConnected(_ deviceID: String) -> Bool? {
        guard let value = json("/rest/system/connections"),
              let connections = value["connections"] as? [String: Any] else { return nil }
        guard let entry = connections[deviceID] as? [String: Any] else { return false }
        return entry["connected"] as? Bool ?? false
    }

    func remoteNeed(_ folderID: String, _ deviceID: String) -> [String]? {
        guard let value = json("/rest/db/remoteneed", query: ["folder": folderID, "device": deviceID, "perpage": "1000"]) else { return nil }
        let files = value["files"] as? [[String: Any]] ?? []
        return files.compactMap { $0["name"] as? String }
    }

    func completion(_ folderID: String, _ deviceID: String) -> Double? {
        json("/rest/db/completion", query: ["folder": folderID, "device": deviceID])?["completion"] as? Double
    }
}
