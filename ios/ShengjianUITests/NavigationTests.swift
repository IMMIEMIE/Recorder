import XCTest

@MainActor
final class NavigationTests: XCTestCase {
    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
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
        capture("Translation")
        target.tap()
        XCTAssertTrue(app.buttons["target.ja"].waitForExistence(timeout: 4))
        app.buttons["取消"].tap()
        let voice = app.tabBars.buttons["语音"]
        let graph = app.tabBars.buttons["图文"]
        let history = app.tabBars.buttons["历史"]
        XCTAssertTrue(voice.exists && graph.exists && history.exists)
        XCTAssertFalse(app.tabBars.buttons["双人对话"].exists)
        app.segmentedControls.buttons["双人"].tap()
        let rotate = app.buttons["dialogue.rotate"]
        XCTAssertTrue(rotate.waitForExistence(timeout: 4))
        capture("Dialogue")
        rotate.tap()
        XCTAssertTrue(app.staticTexts["同向阅读"].waitForExistence(timeout: 4))
        rotate.tap()
        graph.tap()
        XCTAssertTrue(app.textViews["graph.editor"].waitForExistence(timeout: 5))
        capture("Graph")
        voice.tap()
        XCTAssertTrue(rotate.waitForExistence(timeout: 4))
        app.segmentedControls.buttons["单人"].tap()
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
        capture("Settings")
        XCTAssertTrue(app.secureTextFields["settings.key"].exists)
        voice.tap()
        XCTAssertTrue(target.waitForExistence(timeout: 4))
    }
}
