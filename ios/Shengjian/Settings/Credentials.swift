import Foundation
import Security

enum Credentials {
    // Keychain items are available to ongoing background sessions after the first unlock.
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Bundle.main.bundleIdentifier ?? "com.localrecorder.shengjian",
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    static func read(_ account: String) throws -> String {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = item as? Data, let key = String(data: data, encoding: .utf8)
        else { throw AIError.message(tr("keychain_access")) }
        return key
    }

    static func validated(_ input: String) throws -> String {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw AIError.message(tr("err_invalid_api_key_format"))
        }
        return key
    }

    static func save(_ key: String, account: String) throws {
        let value = try validated(key)
        guard !value.isEmpty else { return }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let match = query(account)
        var status = SecItemUpdate(match as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(match.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AIError.message(tr("err_secret_save_failed")) }
    }
}

extension LiveTranslateConfiguration {
    static var allowLocalMock: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    func validated(for service: LiveServiceProfile) throws -> Self {
        var result = self
        result.enabled = true
        result.catalog.use(service)
        return try result.normalized(allowLocalhost: Self.allowLocalMock)
    }

    func credential(replacing draft: String = "") throws -> String {
        let key = try Credentials.validated(draft)
        return try key.isEmpty ? Credentials.read(keyAccount) : key
    }
}

extension LiveServiceProfile {
    var guideID: String { isSoniox ? "soniox" : isVolcAst ? "volc" : isGeminiLive ? "gemini" : "qwen" }
    var guideURL: URL {
        switch guideID {
        case "soniox": URL(string: "https://docs.soniox.com/translation/stt-translation/rt-translation")!
        case "volc": URL(string: "https://www.volcengine.com/docs/6561/1756902")!
        case "gemini": URL(string: "https://ai.google.dev/gemini-api/docs/live-api/live-translate")!
        default: URL(string: "https://platform.qianwenai.com/docs/developer-guides/speech/realtime-translation")!
        }
    }
    var guideTags: [String] {
        [tr(isSoniox ? "tag_fast_soniox" : "tag_precision_\(guideID)"),
         tr("tag_network_" + (isSoniox ? "overseas" : isVolcAst ? "cn_direct" : isGeminiLive ? "google" : "multi_region")),
         tr(isSoniox ? "tag_subtitles_only" : isVolcAst ? "tag_speech_voice_clone" : "tag_speech_supported")]
    }
    var guidePrompt: String {
        let base = resetToDefault()
        let protocolLine = "\(base.protocolDisplayName) · WebSocket \(base.endpoint) · \(base.isVolcAst ? "X-Api-Resource-Id" : "model") \(base.modelID)"
        return tr("service_ai_prompt_template", base.name, protocolLine, base.guideURL.absoluteString, tr("service_prompt_fields_\(base.guideID)"))
    }
}
