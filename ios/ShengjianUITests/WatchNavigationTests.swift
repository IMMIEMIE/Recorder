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

    func testServiceSelectionSharedAcrossVoiceModes() throws {
        let app = launch()
        let settings = app.tabBars.buttons["设置"]
        let voice = app.tabBars.buttons["语音"]
        let service = app.buttons["settings.service"]
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        settings.tap()
        XCTAssertTrue(service.waitForExistence(timeout: 4))
        let previous = try XCTUnwrap(service.value as? String)
        func choose(_ name: String) {
            if service.value as? String != name {
                service.tap()
                let option = app.buttons[name]
                XCTAssertTrue(option.waitForExistence(timeout: 4))
                option.tap()
            }
            XCTAssertEqual(service.value as? String, name)
        }
        let seed = "Seed-LiveInterpret 2.0"
        choose(seed)
        voice.tap()
        XCTAssertTrue(app.buttons["speech.toggle"].isEnabled)
        app.buttons["voice.duo"].tap()
        let watch = app.buttons["dialogue.watch"]
        XCTAssertTrue(watch.waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["translation.service"].exists)
        XCTAssertTrue(app.buttons["speech.toggle"].isEnabled)
        watch.tap()
        XCTAssertTrue(app.buttons["duo.begin"].waitForExistence(timeout: 4))
        let previouslyLocal = app.staticTexts["duo.localNotice"].exists
        setLocalOnly(false, in: app)
        XCTAssertFalse(app.buttons["translation.service"].exists)
        XCTAssertTrue(app.staticTexts["duo.cloudNotice"].label.contains(seed))
        XCTAssertTrue(app.switches["duo.phoneAudio"].firstMatch.exists)
        if app.buttons["duo.configure"].exists { XCTAssertFalse(app.buttons["duo.begin"].isEnabled) }
        settings.tap()
        choose("Soniox")
        voice.tap()
        XCTAssertTrue(app.descendants(matching: .any)["duo.captionsOnly"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.switches["duo.phoneAudio"].firstMatch.exists)
        setLocalOnly(previouslyLocal, in: app)
        app.buttons["voice.solo"].tap()
        XCTAssertTrue(app.buttons["translation.language"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["speech.toggle"].isEnabled)
        settings.tap()
        choose(previous)
        voice.tap()
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testWatchSetupDoesNotRequireCloudOrStartMicrophones() {
        let app = launch()
        let dual = app.buttons["voice.duo"]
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
        app.buttons["voice.solo"].tap()
        XCTAssertTrue(app.buttons["translation.language"].waitForExistence(timeout: 5))
        XCTAssertFalse(watch.exists)
        dual.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        setLocalOnly(previouslyLocal, in: app)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }
}
