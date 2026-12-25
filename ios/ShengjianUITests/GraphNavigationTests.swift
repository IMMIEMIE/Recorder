import XCTest

@MainActor
final class GraphNavigationTests: XCTestCase {
    func testTextInputAutomaticResultsAndAISettings() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-interface.language", "zh-Hans", "-welcome.complete", "YES",
                               "-graph.persist", "NO", "-graph.instant", "YES", "-graph.target", "zh-Hans"]
        app.launch()
        let tab = app.tabBars.buttons["图文"]
        XCTAssertTrue(tab.waitForExistence(timeout: 8))
        tab.tap()
        let input = app.textViews["graph.editor"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["image.camera"].exists)
        XCTAssertTrue(app.buttons["image.album"].exists)
        input.tap()
        // A numeric literal verifies the no-language-pack path, including preservation of prices.
        input.typeText("12345")
        let output = app.staticTexts["graph.output"]
        XCTAssertTrue(output.waitForExistence(timeout: 6))
        XCTAssertEqual(output.label, "12345")
        let clear = app.buttons["graph.clear"]
        clear.tap()
        XCTAssertTrue(output.waitForNonExistence(timeout: 3))
        input.tap()
        input.typeText("Good morning, how are you?")
        // Either Apple's translation, or its actionable language availability hint.
        let result = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier IN %@", ["graph.error", "graph.output"])).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        clear.tap()
        app.buttons["graph.service"].tap()
        let settings = app.buttons["图文 AI 翻译"]
        XCTAssertTrue(settings.waitForExistence(timeout: 4))
        settings.tap()
        XCTAssertTrue(app.buttons["graph.probe"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.secureTextFields["graph.key"].exists)
    }
}
