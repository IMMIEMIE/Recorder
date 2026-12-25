import Translation
import XCTest
@testable import Shengjian

final class EngineGraphTests: XCTestCase {
    private func job(_ texts: [String], source: String? = nil, target: String = "zh-Hans",
                     ai: Bool = false, automatic: Bool = false) -> GraphTranslationJob {
        GraphTranslationJob(id: UUID(), texts: texts, source: source, target: target, ai: ai, automatic: automatic)
    }

    func testLanguageResolutionPreservesScriptsAndExplicitSelection() throws {
        let explicit = job(["Good morning"], source: "ja")
        XCTAssertEqual(try explicit.resolveSource(), "ja")
        XCTAssertTrue(explicit.sameLanguage("zh-Hans"))
        XCTAssertFalse(explicit.sameLanguage("zh-Hant"))
        let auto = job(["This is a complete English sentence. The train leaves at seven this morning."])
        XCTAssertEqual(try auto.resolveSource(), "en")
        let numbers = job(["$7.30"], target: "ja")
        XCTAssertEqual(try numbers.resolveSource(), "ja")
    }

    func testEmptyAndNumericPhotoRegionsRemainAligned() throws {
        let photo = job(["Tea", "¥6.00", "", "Pie", "🍵"])
        XCTAssertEqual(photo.translatableIndices, [0, 3])
        XCTAssertEqual(try photo.replacing(photo.translatableIndices, with: ["茶", "派"]),
                       ["茶", "¥6.00", "", "派", "🍵"])
        XCTAssertThrowsError(try photo.replacing(photo.translatableIndices, with: ["茶"]))
    }

    func testAppleResponsesKeepOCRIdentityAndRejectMissingDuplicates() throws {
        func region(_ id: String, _ target: String) -> TranslationSession.Response {
            .init(sourceLanguage: .init(identifier: "en"), targetLanguage: .init(identifier: "zh-Hans"),
                  sourceText: "box " + id, targetText: target, clientIdentifier: id)
        }
        let tea = region("0", "茶"), pie = region("1", "派")
        XCTAssertEqual(try GraphTranslationOutput.ordered([pie, tea], count: 2), ["茶", "派"])
        XCTAssertThrowsError(try GraphTranslationOutput.ordered([tea, tea], count: 2))
        XCTAssertThrowsError(try GraphTranslationOutput.ordered([pie], count: 2))
        XCTAssertThrowsError(try GraphTranslationOutput.ordered([region("8", "x")], count: 1))
        XCTAssertThrowsError(try GraphTranslationOutput.ordered([region("0", " ")], count: 1))
    }

    func testAIUsesSeparateCanonicalHTTPSAccounts() throws {
        let a = try GraphAIProfile(endpoint: " https://EXAMPLE.org:443/v1/ ", model: " mock ")
        let b = try GraphAIProfile(endpoint: "https://example.org/v1/chat/completions", model: "other")
        let c = try GraphAIProfile(endpoint: "https://example.org/tenant/v1", model: "mock")
        XCTAssertEqual(a.account, "graph.chat:https://example.org/v1/chat/completions")
        XCTAssertEqual(a.account, b.account)
        XCTAssertNotEqual(a.account, c.account)
        XCTAssertEqual(a.model, "mock")
        for endpoint in ["", "http://example.org", "https://user@example.org",
                         "https://example.org/?api_key=x", "https://example.org/#frag",
                         "https://example.org:99999", "https://example.org/x/../y"] {
            XCTAssertThrowsError(try GraphAIProfile(endpoint: endpoint, model: "mock"))
        }
        XCTAssertThrowsError(try GraphAIProfile(endpoint: "https://example.org", model: " "))
    }

    func testAIRequestsRequireExplicitConsentAndKeepKeyOutOfPayload() throws {
        let profile = try GraphAIProfile(endpoint: "https://example.org", model: "example")
        XCTAssertThrowsError(try profile.request(job(["text"]), key: "fixture"))
        XCTAssertThrowsError(try profile.request(job(["text"], ai: true, automatic: true), key: "fixture"))
        XCTAssertThrowsError(try profile.request(job(["text"], ai: true), key: "fake\nextra"))
        let request = try profile.request(job(["Tea\nHot", "Coffee"], ai: true), key: "fixture-secret")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-secret")
        XCTAssertEqual(request.httpMethod, "POST")
        let data = try XCTUnwrap(request.httpBody)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fixture-secret"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let messages = try XCTUnwrap(object["messages"] as? [[String: String]])
        XCTAssertEqual(messages.map { $0["role"] }, ["system", "user"])
        let user = try XCTUnwrap(messages.last?["content"])
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(user.utf8)),
                       ["0": "Tea\nHot", "1": "Coffee"])
    }

    func testAIRejectsTruncatedOrMisalignedResponsesAndRedactsHTTPBody() throws {
        func wrap(_ content: String, reason: String = "stop") throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "choices": [["message": ["content": content], "finish_reason": reason]]
            ])
        }
        let fence = String(repeating: "\u{60}", count: 3)
        let body = try wrap(fence + "json\n" + #"{"1":"茶","0":"咖啡"}"# + "\n" + fence)
        XCTAssertEqual(try GraphAIProfile.parse(body, status: 200, count: 2), ["咖啡", "茶"])
        XCTAssertEqual(try GraphAIProfile.parse(wrap("你好\n世界"), status: 200, count: 1), ["你好\n世界"])
        XCTAssertThrowsError(try GraphAIProfile.parse(body, status: 200, count: 3))
        XCTAssertThrowsError(try GraphAIProfile.parse(wrap("a", reason: "length"), status: 200, count: 1))
        XCTAssertThrowsError(try GraphAIProfile.parse(wrap(#"{"1":"a","3":"b"}"#), status: 200, count: 2))
        XCTAssertThrowsError(try GraphAIProfile.parse(Data("private-error".utf8), status: 401, count: 1)) { error in
            XCTAssertFalse(error.localizedDescription.contains("private-error"))
        }
    }
}
