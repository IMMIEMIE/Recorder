import XCTest
@testable import Shengjian

final class PreferencesTests: XCTestCase {
    func testAllNineInterfacesHaveMatchingFormatArguments() throws {
        let languages = InterfaceLanguage.choices.map(\.0)
        XCTAssertEqual(languages.count, 9)
        var english: [String: String] = [:]
        let pattern = try NSRegularExpression(pattern: #"%\d+\$(?:\.\d+)?(?:ld|@|f)"#)
        func fields(_ text: String) -> [String] {
            pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
                .map { (text as NSString).substring(with: $0.range) }.sorted()
        }
        for code in ["en"] + languages {
            let bundle = InterfaceLanguage.bundle(code)
            let url = try XCTUnwrap(bundle.url(forResource: "Localizable", withExtension: "strings"))
            let data = try Data(contentsOf: url)
            let strings = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
            if english.isEmpty { english = strings }
            XCTAssertEqual(strings.keys.sorted(), english.keys.sorted())
            for (key, text) in strings {
                XCTAssertEqual(fields(text), fields(english[key] ?? ""), "\(code)/\(key)")
            }
        }
    }

    func testCredentialBoundariesAndSafePrompt() throws {
        let config = LiveTranslateConfiguration()
        var service = config.profile
        service.endpoint = "wss://EXAMPLE.com:443/test?model=abc"
        let custom = try config.validated(for: service)
        XCTAssertEqual(custom.keyAccount, "livetranslate:wss://example.com/test")
        XCTAssertNotEqual(config.keyAccount, custom.keyAccount)
        XCTAssertFalse(custom.profile.guidePrompt.contains("example.com"))
        XCTAssertThrowsError(try Credentials.validated("abc\r\nxyz"))
        XCTAssertThrowsError(try Credentials.validated("sk abc"))
        XCTAssertEqual(try Credentials.validated("  mock-only  "), "mock-only")
    }

    @MainActor
    func testEndpointEditClearsOnlyDraftCredential() {
        let draft = ServiceDraft()
        draft.key = "mock-only"
        draft.profile.silenceMS = 700
        XCTAssertEqual(draft.key, "mock-only")
        draft.profile.endpoint = "wss://example.com/test"
        XCTAssertTrue(draft.key.isEmpty)
    }
}
