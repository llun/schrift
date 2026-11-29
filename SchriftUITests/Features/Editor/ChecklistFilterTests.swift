import XCTest

@MainActor
final class ChecklistFilterTests: XCTestCase {
    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--checklist-filter"] + arguments
        if arguments.contains("--accessibility") {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"]
        }
        app.launch()
        XCTAssertTrue(app.switches["checklist.hideCompleted"].waitForExistence(timeout: 10))
        app.absorbFirstTouch(on: app.switches["checklist.hideCompleted"].staticTexts["Hide completed"])
        XCTAssertEqual(app.switches["checklist.hideCompleted"].value as? String, "0")
        return app
    }

    /// The native editor's one text view carries the whole visible document as its value. With
    /// every item hidden the page shows no text view at all, so nothing is visible.
    private func text(_ app: XCUIApplication) -> String {
        let editor = app.textViews["nativeEditor.text"]
        return editor.exists ? editor.value as? String ?? "" : ""
    }

    private func waitForText(_ app: XCUIApplication, containing fragment: String) -> Bool {
        let editor = app.textViews["nativeEditor.text"]
        let shown = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value CONTAINS %@", fragment), object: editor)
        return XCTWaiter.wait(for: [shown], timeout: 5) == .completed
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Failure-only evidence, so the next CI failure shows whether the press reached the switch.
    private func attachSwitchDiagnostics(app: XCUIApplication, toggle: XCUIElement, nativeSwitch: XCUIElement) {
        var lines = [
            "nativeSwitch.frame: \(nativeSwitch.frame)",
            "nativeSwitch.isHittable: \(nativeSwitch.isHittable)",
            "nativeSwitch.value: \(String(describing: nativeSwitch.value))",
        ]
        if toggle.exists {
            lines.append("toggle.frame: \(toggle.frame)")
            lines.append("toggle.value: \(String(describing: toggle.value))")
        }
        let attachments = [
            ("Hide completed switch state", XCTAttachment(string: lines.joined(separator: "\n"))),
            ("Hide completed screenshot", XCTAttachment(screenshot: XCUIScreen.main.screenshot())),
            ("Hide completed hierarchy", XCTAttachment(string: app.debugDescription)),
        ]
        for (name, attachment) in attachments {
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func enableCompletedFilter(in app: XCUIApplication) -> Bool {
        let toggle = app.switches["checklist.hideCompleted"]
        XCTAssertEqual(toggle.value as? String, "0")
        let nativeSwitch = toggle.switches.firstMatch
        // Hosted inside the native text view, the switch reports isHittable false to XCTest even
        // though a touch reaches it (see NativeEditorUITests), so it is pressed by coordinate below.
        guard nativeSwitch.waitForExistence(timeout: 5), nativeSwitch.waitForStableFrame() else {
            attachSwitchDiagnostics(app: app, toggle: toggle, nativeSwitch: nativeSwitch)
            XCTFail("The native Hide completed switch must be settled and available for interaction")
            return false
        }
        // CI captured a correctly targeted 50ms tap that left the switch off.
        // Exercise one 200ms stationary press, without retrying or supplying
        // configured state, and verify it before testing projection/mode changes.
        nativeSwitch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.2)
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1"), object: toggle)
        guard XCTWaiter.wait(for: [enabled], timeout: 5) == .completed else {
            attachSwitchDiagnostics(app: app, toggle: toggle, nativeSwitch: nativeSwitch)
            XCTFail("The Hide completed gesture must enable filtering before the flow continues")
            return false
        }
        return true
    }

    private func setEditing(_ editing: Bool, in app: XCUIApplication) {
        let current = app.buttons[editing ? "Edit" : "Done"]
        let next = app.buttons[editing ? "Done" : "Edit"]
        XCTAssertTrue(current.waitForExistence(timeout: 5))
        func waitForChange() -> XCTWaiter.Result {
            let disappeared = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == false"), object: current)
            let appeared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true"), object: next)
            // A starved runner has kept the app non-idle ~9s after a correct swap,
            // and one accessibility snapshot alone took 4s of a 5s budget.
            return XCTWaiter.wait(for: [disappeared, appeared], timeout: 15)
        }
        XCTAssertTrue(current.waitForStableFrame(), "The mode action must stop moving before it is pressed")
        XCTAssertTrue(current.isEnabled && current.isHittable)
        current.press(forDuration: 0.2)
        let result = waitForChange()
        XCTAssertEqual(result, .completed, "The editor must complete the requested mode change")
    }

    func testMixedDocumentFilterRevealAndEditingRetainEveryItem() {
        let app = launch()
        XCTAssertTrue(waitForText(app, containing: "Finished one"))
        guard enableCompletedFilter(in: app) else { return }
        XCTAssertTrue(app.buttons["checklist.showCompleted"].waitForExistence(timeout: 5))
        XCTAssertFalse(text(app).contains("Finished one"))
        XCTAssertFalse(text(app).contains("Finished two"))
        XCTAssertTrue(text(app).contains("Next task"))
        XCTAssertTrue(text(app).contains("Introduction"))
        XCTAssertTrue(text(app).contains("First numbered"))
        XCTAssertTrue(text(app).contains("Second numbered"))
        XCTAssertTrue(text(app).contains("Tail paragraph"))
        XCTAssertTrue(app.staticTexts["Completed items hidden: 2"].exists)
        capture(app, "mixed-filtered")
        setEditing(true, in: app)
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.switches["checklist.hideCompleted"].exists)
        XCTAssertTrue(waitForText(app, containing: "Finished one"))
        XCTAssertTrue(waitForText(app, containing: "Finished two"))
        setEditing(false, in: app)
        XCTAssertTrue(app.buttons["checklist.showCompleted"].waitForExistence(timeout: 5))
        XCTAssertFalse(text(app).contains("Finished one"))
        app.buttons["checklist.showCompleted"].tap()
        XCTAssertTrue(app.buttons["checklist.showCompleted"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(waitForText(app, containing: "Finished one"))
        XCTAssertTrue(waitForText(app, containing: "Finished two"))
        capture(app, "mixed-revealed")
        app.terminate()
    }

    func testAllCompletedHasAccessibleRevealAtDefaultSize() throws {
        try verifyAllCompleted([])
    }

    func testAllCompletedHasAccessibleRevealAtAccessibilitySize() throws {
        try verifyAllCompleted(["--accessibility"])
    }

    private func verifyAllCompleted(_ arguments: [String]) throws {
        let app = launch(["--all-completed"] + arguments)
        guard enableCompletedFilter(in: app) else { return }
        let reveal = app.buttons["checklist.showCompleted"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 5))
        // The reveal replaces the whole document when the filter turns on, so it exists before the
        // swap has finished laying out; hittability and height are only meaningful once it holds still.
        XCTAssertTrue(reveal.waitForStableFrame(), "The reveal must stop moving before it is measured")
        XCTAssertTrue(reveal.isHittable)
        XCTAssertEqual(reveal.label, "Completed items hidden: 2. Show completed")
        XCTAssertGreaterThanOrEqual(reveal.frame.height, 44)
        XCTAssertFalse(app.staticTexts["Empty document"].exists)
        XCTAssertFalse(app.buttons["Start writing"].exists)
        XCTAssertFalse(text(app).contains("Finished one"))
        capture(app, arguments.isEmpty ? "all-completed-default" : "all-completed-accessibility")
        setEditing(true, in: app)
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5))
        // The editing surface realizes after the Done button, so wait for the text rather than read once.
        let editor = app.textViews["nativeEditor.text"]
        let showsBoth = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value CONTAINS %@ AND value CONTAINS %@", "Finished one", "Finished two"),
            object: editor)
        XCTAssertEqual(XCTWaiter.wait(for: [showsBoth], timeout: 5), .completed)
        setEditing(false, in: app)
        XCTAssertTrue(reveal.waitForExistence(timeout: 5))
        XCTAssertTrue(reveal.waitForStableFrame(), "The reveal must stop moving before it is pressed")
        XCTAssertTrue(reveal.isHittable)
        reveal.tap()
        XCTAssertTrue(app.buttons["checklist.showCompleted"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(waitForText(app, containing: "Finished one"))
        XCTAssertTrue(waitForText(app, containing: "Finished two"))
        app.terminate()
    }

    func testReadingControlsAccessibilityAuditAtDefaultSize() throws {
        try auditReadingControls(accessibility: false)
    }

    func testReadingControlsAccessibilityAuditAtAccessibilitySize() throws {
        try auditReadingControls(accessibility: true)
    }

    /// A loaded runner can run out of XCTest's audit budget at accessibility sizes (`-56`, "Audit failed to
    /// complete in time"): that is no verdict on the UI, so the audit gets one more run. Real findings are
    /// recorded as test failures by `performAccessibilityAudit`, never thrown, so they still fail the test,
    /// and a second timeout propagates.
    private func audit(_ app: XCUIApplication) throws {
        let types: XCUIAccessibilityAuditType = [
            .elementDetection, .sufficientElementDescription, .dynamicType, .textClipped,
        ]
        do {
            try app.performAccessibilityAudit(for: types)
        } catch let error as NSError
            where error.domain == "com.apple.xcode.xctest.accessibilityAudit" && error.code == -56
        {
            try app.performAccessibilityAudit(for: types)
        }
    }

    private func auditReadingControls(accessibility: Bool) throws {
        // Audit the real production controls without excluding any findings. The
        // complete-editor tests separately check discovery/reveal, all-hidden mode
        // swaps and scrolling; existing toolbar/offline chrome is outside this audit.
        for filtered in [false, true] {
            // Audit each configured state independently. The complete-editor tests
            // above exercise the actual toggle/reveal interactions; this fixture
            // checks their semantics/layout without coupling to synthesized taps.
            let app = XCUIApplication()
            app.launchArguments = ["--reading-controls-audit"]
            if filtered { app.launchArguments += ["--audit-hidden-completed"] }
            if accessibility {
                app.launchArguments += [
                    "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL",
                ]
            }
            app.launch()
            let toggle = app.switches["checklist.hideCompleted"]
            XCTAssertTrue(toggle.waitForExistence(timeout: 10))
            XCTAssertEqual(toggle.value as? String, filtered ? "1" : "0")
            if filtered {
                XCTAssertTrue(app.buttons["checklist.showCompleted"].waitForExistence(timeout: 5))
                XCTAssertTrue(app.staticTexts["Completed items hidden: 2"].exists)
            } else {
                XCTAssertFalse(app.buttons["checklist.showCompleted"].exists)
            }
            XCTAssertTrue(toggle.waitForStableFrame(), "The controls must settle before they are audited")
            try audit(app)
            XCTAssertEqual(toggle.value as? String, filtered ? "1" : "0")
            if filtered {
                XCTAssertTrue(app.buttons["checklist.showCompleted"].isHittable)
                capture(app, accessibility ? "controls-accessibility-audit" : "controls-default-audit")
            }
            app.terminate()
        }
    }
}
