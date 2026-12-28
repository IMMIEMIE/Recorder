import XCTest

@MainActor
final class NavigationTests: XCTestCase {
    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testVoiceModesShareOneRowInLandscape() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-welcome.complete", "YES", "-interface.language", "zh-Hans"]
        app.launch()
        let device = XCUIDevice.shared
        defer { device.orientation = .portrait }
        device.orientation = .landscapeLeft
        let solo = app.buttons["voice.solo"]
        let duo = app.buttons["voice.duo"]
        XCTAssertTrue(duo.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["record.toggle"].isHittable)
        capture("SoloLandscape")
        duo.tap()
        let watch = app.buttons["dialogue.watch"]
        XCTAssertTrue(watch.waitForExistence(timeout: 4))
        XCTAssertEqual(duo.frame.midY, watch.frame.midY, accuracy: 2)
        XCTAssertGreaterThanOrEqual(duo.frame.width, 100)
        XCTAssertTrue(watch.isHittable)
        capture("DuoLandscape")
        solo.tap()
        XCTAssertTrue(app.buttons["translation.language"].waitForExistence(timeout: 4))
    }

    func testChineseNavigationAndDialogue() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-interface.language", "zh-Hans", "-welcome.complete", "YES",
                               "-dialogue.acknowledged", "YES"]
        app.launch()
        let target = app.buttons["translation.language"]
        XCTAssertTrue(target.waitForExistence(timeout: 8))
        XCTAssertFalse(app.navigationBars.firstMatch.exists)
        XCTAssertFalse(app.buttons["translation.service"].exists)
        XCTAssertFalse(app.buttons["audio.source"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["transcript.source"].firstMatch.exists)
        let solo = app.buttons["voice.solo"]
        let duo = app.buttons["voice.duo"]
        XCTAssertTrue(solo.isSelected)
        XCTAssertEqual(solo.frame.width, duo.frame.width, accuracy: 1)
        XCTAssertGreaterThanOrEqual(solo.frame.height, 44)
        XCTAssertGreaterThanOrEqual(solo.frame.width + duo.frame.width, app.frame.width - 50)
        capture("Translation")
        target.tap()
        XCTAssertTrue(app.buttons["target.ja"].waitForExistence(timeout: 4))
        app.buttons["取消"].tap()
        let voice = app.tabBars.buttons["语音"]
        let graph = app.tabBars.buttons["图文"]
        let history = app.tabBars.buttons["历史"]
        XCTAssertTrue(voice.exists && graph.exists && history.exists)
        XCTAssertFalse(app.tabBars.buttons["双人对话"].exists)
        duo.tap()
        let rotate = app.buttons["dialogue.rotate"]
        XCTAssertTrue(rotate.waitForExistence(timeout: 4))
        XCTAssertTrue(duo.isSelected)
        capture("Dialogue")
        rotate.tap()
        XCTAssertTrue(app.staticTexts["同向阅读"].waitForExistence(timeout: 4))
        rotate.tap()
        graph.tap()
        XCTAssertTrue(app.textViews["graph.editor"].waitForExistence(timeout: 5))
        capture("Graph")
        voice.tap()
        XCTAssertTrue(rotate.waitForExistence(timeout: 4))
        solo.tap()
        XCTAssertTrue(target.waitForExistence(timeout: 4))
        history.tap()
        XCTAssertTrue(app.buttons["history.new"].waitForExistence(timeout: 4))
        capture("History")
        app.segmentedControls.buttons["图文"].tap()
        // History may already contain saved translations from earlier launches.
        XCTAssertTrue(app.navigationBars.buttons["收藏"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["history.new"].exists)
        capture("GraphHistory")
        app.segmentedControls.buttons["语音"].tap()
        XCTAssertTrue(app.buttons["history.new"].waitForExistence(timeout: 4))
        app.buttons["history.new"].tap()
        XCTAssertTrue(target.waitForExistence(timeout: 4))
        app.tabBars.buttons["设置"].tap()
        XCTAssertTrue(app.buttons["settings.test"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["settings.service"].exists)
        capture("Settings")
        XCTAssertTrue(app.secureTextFields["settings.key"].exists)
        voice.tap()
        XCTAssertTrue(target.waitForExistence(timeout: 4))
    }
}
