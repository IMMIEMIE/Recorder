import XCTest

@MainActor
final class WatchNavigationTests: XCTestCase {
    private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-interface.language", "zh-Hans", "-welcome.complete", "YES",
                               "-dialogue.acknowledged", "NO"]
        app.launch()
        return app
    }

    private func setLocalOnly(_ local: Bool, in app: XCUIApplication) {
        let toggle = app.switches["duo.localOnly"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 4))
        let notice = app.staticTexts[local ? "duo.localNotice" : "duo.cloudNotice"]
        if !notice.exists { toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.90, dy: 0.5)).tap() }
        XCTAssertTrue(notice.waitForExistence(timeout: 4))
    }

    func testServiceSelectionSharedAcrossVoiceModes() {
        let app = launch()
        let service = app.buttons["translation.service"]
        XCTAssertTrue(service.waitForExistence(timeout: 8))
        let previous = service.label
        func choose(_ name: String) {
            if service.label != name {
                service.tap()
                let option = app.buttons[name]
                XCTAssertTrue(option.waitForExistence(timeout: 4))
                option.tap()
            }
            XCTAssertEqual(service.label, name)
        }
        let seed = "Seed-LiveInterpret 2.0"
        choose(seed)
        app.segmentedControls.buttons["双人"].tap()
        let watch = app.buttons["dialogue.watch"]
        XCTAssertTrue(watch.waitForExistence(timeout: 4))
        XCTAssertEqual(service.label, seed)
        watch.tap()
        XCTAssertTrue(app.buttons["duo.begin"].waitForExistence(timeout: 4))
        let previouslyLocal = app.staticTexts["duo.localNotice"].exists
        setLocalOnly(false, in: app)
        XCTAssertEqual(service.label, seed)
        XCTAssertTrue(app.staticTexts["duo.cloudNotice"].label.contains(seed))
        XCTAssertTrue(app.switches["duo.phoneAudio"].firstMatch.exists)
        if app.buttons["duo.configure"].exists { XCTAssertFalse(app.buttons["duo.begin"].isEnabled) }
        choose("Soniox")
        XCTAssertTrue(app.descendants(matching: .any)["duo.captionsOnly"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.switches["duo.phoneAudio"].firstMatch.exists)
        setLocalOnly(previouslyLocal, in: app)
        app.segmentedControls.buttons["单人"].tap()
        XCTAssertTrue(app.buttons["translation.language"].waitForExistence(timeout: 4))
        XCTAssertEqual(service.label, "Soniox")
        choose(previous)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testWatchSetupDoesNotRequireCloudOrStartMicrophones() {
        let app = launch()
        let dual = app.segmentedControls.buttons["双人"]
        XCTAssertTrue(dual.waitForExistence(timeout: 8))
        let watch = app.buttons["dialogue.watch"]
        let face = app.buttons["dialogue.face"]
        XCTAssertFalse(app.buttons["voice.watch"].exists)
        XCTAssertFalse(watch.exists)
        dual.tap()
        XCTAssertTrue(watch.waitForExistence(timeout: 5))
        XCTAssertTrue(face.isSelected)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        let faceShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        faceShot.name = "DuoModes"
        faceShot.lifetime = .keepAlways
        add(faceShot)
        watch.tap()
        let start = app.buttons["duo.begin"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["duo.watch.language"].exists)
        XCTAssertTrue(app.buttons["duo.phone.language"].exists)
        XCTAssertTrue(watch.isSelected)
        XCTAssertTrue(app.descendants(matching: .any)["duo.connection"].exists)
        XCTAssertFalse(app.buttons["dialogue.rotate"].exists)
        XCTAssertFalse(app.buttons["duo.speak"].exists)
        let previouslyLocal = app.staticTexts["duo.localNotice"].exists
        setLocalOnly(true, in: app)
        XCTAssertFalse(app.buttons["translation.service"].exists)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "WatchSetup"
        shot.lifetime = .keepAlways
        add(shot)
        let swap = app.buttons["duo.swap"]
        swap.tap()
        swap.tap()
        if start.isEnabled {
            start.tap()
            XCTAssertTrue(app.buttons["duo.speak"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["duo.reader"].exists)
            XCTAssertFalse(app.buttons["duo.cancel"].exists)
            app.buttons["duo.toFace"].tap()
            XCTAssertTrue(app.buttons["dialogue.rotate"].waitForExistence(timeout: 5))
            watch.tap()
            XCTAssertTrue(start.waitForExistence(timeout: 5))
            start.tap()
            XCTAssertTrue(app.buttons["duo.close"].waitForExistence(timeout: 5))
            app.buttons["duo.close"].tap()
            XCTAssertTrue(start.waitForExistence(timeout: 5))
        }
        face.tap()
        XCTAssertTrue(app.buttons["dialogue.rotate"].waitForExistence(timeout: 5))
        watch.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        app.segmentedControls.buttons["单人"].tap()
        XCTAssertTrue(app.buttons["translation.language"].waitForExistence(timeout: 5))
        XCTAssertFalse(watch.exists)
        dual.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        setLocalOnly(previouslyLocal, in: app)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }
}
