import Foundation

struct LiveServiceProfile: Codable, Equatable, Identifiable {
    static let qwenDefaultID = "qwen-default"
    static let qwenDisplayName = "Qwen LiveTranslate"
    static let qwenProtocolID = "qwen-livetranslate"
    static let qwenVersion = "3.8"
    static let qwenDefaultEndpoint = "wss://maas.qianwenaiapi.com/api-ws/v1/realtime"
    static let qwenDefaultModelID = "qwen3.8-livetranslate-flash-realtime"

    static let geminiDefaultID = "gemini-default"
    static let geminiDisplayName = "Gemini Live"
    static let geminiProtocolID = GeminiLiveProtocol.protocolID
    static let geminiVersion = GeminiLiveProtocol.version
    static let geminiDefaultEndpoint = GeminiLiveProtocol.defaultEndpoint
    static let geminiDefaultModelID = GeminiLiveProtocol.defaultModelID
    static let legacyGeminiDefaultModelID = "models/gemini-2.5-flash-native-audio-preview-12-2025"

    static let volcAstDefaultID = "volc-ast-default"
    static let volcAstDisplayName = "Seed-LiveInterpret 2.0"
    static let volcAstProtocolID = "volc-ast"
    static let volcAstVersion = "2.0"
    static let volcAstDefaultEndpoint = "wss://openspeech.bytedance.com/api/v4/ast/v2/translate"
    static let volcAstDefaultResourceID = "volc.service_type.10053"

    static let sonioxDefaultID = "soniox-default"
    static let sonioxDisplayName = "Soniox"
    static let sonioxProtocolID = SonioxProtocol.protocolID
    static let sonioxVersion = SonioxProtocol.version
    static let sonioxDefaultEndpoint = SonioxProtocol.defaultEndpoint
    static let sonioxDefaultModelID = SonioxProtocol.defaultModelID

    static let supportedSourceLanguages: [(String, String)] = [
        ("", "自动"),
        ("zhen", "中英双语 (zhen)"),
    ] + LiveTranslateConfiguration.languages

    var id = LiveServiceProfile.qwenDefaultID
    var name = LiveServiceProfile.qwenDisplayName
    var endpoint = LiveServiceProfile.qwenDefaultEndpoint
    var modelID = LiveServiceProfile.qwenDefaultModelID
    var protocolID = LiveServiceProfile.qwenProtocolID
    var version = LiveServiceProfile.qwenVersion
    var turnDetection = "server_vad"
    var threshold = 0.5
    var silenceMS = 1000
    var inputFormat = "pcm"
    /// Optional source language for protocols that require/support it (e.g. volc-ast). Empty means automatic.
    var sourceLanguage = ""
    /// Optional legacy App Key (App ID) for volc-ast dual-credential auth (`X-Api-App-Key` + `X-Api-Access-Key`).
    /// Leave blank to authenticate with the single `X-Api-Key` header. Never stores the secret API/Access Key.
    var appKey = ""

    var isGeminiLive: Bool { protocolID == Self.geminiProtocolID }
    var isVolcAst: Bool { protocolID == Self.volcAstProtocolID }
    var isSoniox: Bool { protocolID == Self.sonioxProtocolID }
    /// Soniox returns text only (speech-to-text translation); the others can stream translated speech.
    var supportsSpeechOutput: Bool { !isSoniox }

    var protocolDisplayName: String {
        if isGeminiLive { return "Gemini Live 1.0" }
        if isVolcAst { return "Seed-LiveInterpret 2.0" }
        if isSoniox { return "Soniox 1.0" }
        return "Qwen LiveTranslate 3.8"
    }

    /// Short localization key describing the built-in service's capability/region.
    var serviceSubtitleKey: String {
        if isGeminiLive { return "海外多语 · 原生同传" }
        if isVolcAst { return "字节火山 · 音色复刻" }
        if isSoniox { return "极速档 · 仅字幕" }
        return "国内直连 · 实时同传"
    }

    static func qwenDefault() -> LiveServiceProfile {
        LiveServiceProfile(
            id: qwenDefaultID,
            name: qwenDisplayName,
            endpoint: qwenDefaultEndpoint,
            modelID: qwenDefaultModelID,
            protocolID: qwenProtocolID,
            version: qwenVersion
        )
    }

    static func geminiDefault(modelID: String = geminiDefaultModelID) -> LiveServiceProfile {
        LiveServiceProfile(
            id: geminiDefaultID,
            name: geminiDisplayName,
            endpoint: geminiDefaultEndpoint,
            modelID: modelID,
            protocolID: geminiProtocolID,
            version: geminiVersion
        )
    }

    static func seedLiveInterpret(
        id: String = volcAstDefaultID,
        name: String = volcAstDisplayName,
        endpoint: String = volcAstDefaultEndpoint,
        resourceID: String = volcAstDefaultResourceID,
        sourceLanguage: String = "",
        appKey: String = ""
    ) -> LiveServiceProfile {
        LiveServiceProfile(
            id: id,
            name: name,
            endpoint: endpoint,
            modelID: resourceID,
            protocolID: volcAstProtocolID,
            version: volcAstVersion,
            sourceLanguage: sourceLanguage,
            appKey: appKey
        )
    }

    static func sonioxDefault() -> LiveServiceProfile {
        LiveServiceProfile(
            id: sonioxDefaultID,
            name: sonioxDisplayName,
            endpoint: sonioxDefaultEndpoint,
            modelID: sonioxDefaultModelID,
            protocolID: sonioxProtocolID,
            version: sonioxVersion
        )
    }

    static func builtInDefaults(geminiDefaultModel: String = geminiDefaultModelID) -> [LiveServiceProfile] {
        [qwenDefault(), geminiDefault(modelID: geminiDefaultModel), seedLiveInterpret(), sonioxDefault()]
    }

    static func builtInSlotID(for protocolID: String) -> String? {
        switch protocolID {
        case qwenProtocolID: return qwenDefaultID
        case geminiProtocolID: return geminiDefaultID
        case volcAstProtocolID: return volcAstDefaultID
        case sonioxProtocolID: return sonioxDefaultID
        default: return nil
        }
    }

    static func builtInDisplayName(for protocolID: String) -> String? {
        switch protocolID {
        case qwenProtocolID: return qwenDisplayName
        case geminiProtocolID: return geminiDisplayName
        case volcAstProtocolID: return volcAstDisplayName
        case sonioxProtocolID: return sonioxDisplayName
        default: return nil
        }
    }

    static func builtInDefault(
        forProtocolID protocolID: String,
        geminiDefaultModel: String = geminiDefaultModelID
    ) -> LiveServiceProfile? {
        switch protocolID {
        case qwenProtocolID: return qwenDefault()
        case geminiProtocolID: return geminiDefault(modelID: geminiDefaultModel)
        case volcAstProtocolID: return seedLiveInterpret()
        case sonioxProtocolID: return sonioxDefault()
        default: return nil
        }
    }

    static func builtInDefault(
        forSlotID slotID: String,
        geminiDefaultModel: String = geminiDefaultModelID
    ) -> LiveServiceProfile? {
        switch slotID {
        case qwenDefaultID: return qwenDefault()
        case geminiDefaultID: return geminiDefault(modelID: geminiDefaultModel)
        case volcAstDefaultID: return seedLiveInterpret()
        case sonioxDefaultID: return sonioxDefault()
        default: return nil
        }
    }

    /// Restores this built-in service's endpoint, model/resource ID, and protocol-specific
    /// advanced parameters back to official defaults without affecting API keys or other slots.
    func resetToDefault(geminiDefaultModel: String = Self.geminiDefaultModelID) -> LiveServiceProfile {
        Self.builtInDefault(forProtocolID: protocolID, geminiDefaultModel: geminiDefaultModel)
            ?? Self.builtInDefault(forSlotID: id, geminiDefaultModel: geminiDefaultModel)
            ?? Self.qwenDefault()
    }

    func isCustomizedFromDefault(geminiDefaultModel: String = Self.geminiDefaultModelID) -> Bool {
        guard let base = Self.builtInDefault(forProtocolID: protocolID, geminiDefaultModel: geminiDefaultModel) else {
            return true
        }
        let endpointCustomized = endpoint.trimmingCharacters(in: .whitespacesAndNewlines) != base.endpoint
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelMatchesDefault = trimmedModel == base.modelID
            || (isGeminiLive && trimmedModel == Self.legacyGeminiDefaultModelID)
        let modelCustomized = !modelMatchesDefault
        if isVolcAst {
            return endpointCustomized || modelCustomized
                || !sourceLanguage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !appKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if isGeminiLive || isSoniox {
            return endpointCustomized || modelCustomized
        }
        return endpointCustomized || modelCustomized
            || turnDetection != base.turnDetection
            || threshold != base.threshold
            || silenceMS != base.silenceMS
    }

    func switchingProtocol(to targetProtocolID: String) -> LiveServiceProfile {
        guard targetProtocolID != protocolID else { return self }
        var next = self
        let targetVersion: String
        let targetEndpoint: String
        let targetModel: String
        let targetName: String
        switch targetProtocolID {
        case Self.geminiProtocolID:
            next.protocolID = Self.geminiProtocolID
            targetVersion = Self.geminiVersion
            targetEndpoint = Self.geminiDefaultEndpoint
            targetModel = Self.geminiDefaultModelID
            targetName = Self.geminiDisplayName
        case Self.volcAstProtocolID:
            next.protocolID = Self.volcAstProtocolID
            targetVersion = Self.volcAstVersion
            targetEndpoint = Self.volcAstDefaultEndpoint
            targetModel = Self.volcAstDefaultResourceID
            targetName = Self.volcAstDisplayName
        case Self.sonioxProtocolID:
            next.protocolID = Self.sonioxProtocolID
            targetVersion = Self.sonioxVersion
            targetEndpoint = Self.sonioxDefaultEndpoint
            targetModel = Self.sonioxDefaultModelID
            targetName = Self.sonioxDisplayName
        default:
            next.protocolID = Self.qwenProtocolID
            targetVersion = Self.qwenVersion
            targetEndpoint = Self.qwenDefaultEndpoint
            targetModel = Self.qwenDefaultModelID
            targetName = Self.qwenDisplayName
        }
        next.version = targetVersion

        let knownEndpoints = [Self.qwenDefaultEndpoint, Self.geminiDefaultEndpoint, Self.volcAstDefaultEndpoint, Self.sonioxDefaultEndpoint]
        let knownModels = [
            Self.qwenDefaultModelID,
            Self.geminiDefaultModelID,
            Self.legacyGeminiDefaultModelID,
            Self.volcAstDefaultResourceID,
            Self.sonioxDefaultModelID,
        ]
        let knownNames = [Self.qwenDisplayName, Self.geminiDisplayName, Self.volcAstDisplayName, Self.sonioxDisplayName]

        let trimmedEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedEndpoint.isEmpty || knownEndpoints.contains(trimmedEndpoint) {
            next.endpoint = targetEndpoint
        }
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedModel.isEmpty || knownModels.contains(trimmedModel) {
            next.modelID = targetModel
        }
        if knownNames.contains(name) {
            next.name = targetName
        }
        return next
    }

    func resolvedSourceLanguage(targetLanguage: String) -> String {
        let trimmed = sourceLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return targetLanguage == "zh" ? "en" : "zh"
    }

    func makeSession(clientFactory: () -> LiveTranslateClient, allowLocalhost: Bool = false) throws -> any LiveTranslationSession {
        try validate()
        if isGeminiLive {
            return GeminiLiveSession(allowLocalhost: allowLocalhost)
        }
        if isVolcAst {
            return SeedLiveInterpretSession(client: SeedLiveInterpretClient(allowLocalhost: allowLocalhost))
        }
        if isSoniox {
            return SonioxLiveSession(allowLocalhost: allowLocalhost)
        }
        return QwenLiveTranslationSession(client: clientFactory())
    }

    func validate() throws {
        let supportedProtocol = (protocolID == Self.qwenProtocolID && version == Self.qwenVersion)
            || (protocolID == Self.geminiProtocolID && version == Self.geminiVersion)
            || (protocolID == Self.volcAstProtocolID && version == Self.volcAstVersion)
            || (protocolID == Self.sonioxProtocolID && version == Self.sonioxVersion)
        guard supportedProtocol, inputFormat == "pcm" else {
            throw AIError.message("此协议版本或上行音频格式尚不受支持")
        }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              modelID.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw AIError.message(isVolcAst ? "请填写配置名称和有效的资源 ID" : "请填写配置名称和有效的模型 ID")
        }
        if isVolcAst {
            guard Self.supportedSourceLanguages.contains(where: { $0.0 == sourceLanguage }) else {
                throw AIError.message("请选择支持的源语言")
            }
            let trimmedAppKey = appKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmedAppKey.isEmpty || trimmedAppKey.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw AIError.message("App Key 格式无效，请重新填写")
            }
        } else if !isGeminiLive && !isSoniox {
            guard ["server_vad", "speaker_detection"].contains(turnDetection),
                  (0...1).contains(threshold), (1...60000).contains(silenceMS) else {
                throw AIError.message("请检查断句方式、阈值及静音时长")
            }
        }
    }

    var detectionParameters: [String: Any] {
        if turnDetection == "speaker_detection" { return ["type": turnDetection] }
        return ["type": turnDetection, "threshold": threshold, "silence_duration_ms": silenceMS]
    }

    enum CodingKeys: String, CodingKey {
        case id, name, endpoint, modelID, protocolID, version, turnDetection, threshold, silenceMS, inputFormat, sourceLanguage, appKey
    }

    init(
        id: String = LiveServiceProfile.qwenDefaultID,
        name: String = LiveServiceProfile.qwenDisplayName,
        endpoint: String = LiveServiceProfile.qwenDefaultEndpoint,
        modelID: String = LiveServiceProfile.qwenDefaultModelID,
        protocolID: String = LiveServiceProfile.qwenProtocolID,
        version: String = LiveServiceProfile.qwenVersion,
        turnDetection: String = "server_vad",
        threshold: Double = 0.5,
        silenceMS: Int = 1000,
        inputFormat: String = "pcm",
        sourceLanguage: String = "",
        appKey: String = ""
    ) {
        self.id = id
        self.name = name
        self.endpoint = endpoint
        self.modelID = modelID
        self.protocolID = protocolID
        self.version = version
        self.turnDetection = turnDetection
        self.threshold = threshold
        self.silenceMS = silenceMS
        self.inputFormat = inputFormat
        self.sourceLanguage = sourceLanguage
        self.appKey = appKey
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        endpoint = try c.decode(String.self, forKey: .endpoint)
        modelID = try c.decode(String.self, forKey: .modelID)
        protocolID = try c.decode(String.self, forKey: .protocolID)
        version = try c.decode(String.self, forKey: .version)
        turnDetection = try c.decodeIfPresent(String.self, forKey: .turnDetection) ?? "server_vad"
        threshold = try c.decodeIfPresent(Double.self, forKey: .threshold) ?? 0.5
        silenceMS = try c.decodeIfPresent(Int.self, forKey: .silenceMS) ?? 1000
        inputFormat = try c.decodeIfPresent(String.self, forKey: .inputFormat) ?? "pcm"
        sourceLanguage = try c.decodeIfPresent(String.self, forKey: .sourceLanguage) ?? ""
        appKey = try c.decodeIfPresent(String.self, forKey: .appKey) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(endpoint, forKey: .endpoint)
        try c.encode(modelID, forKey: .modelID)
        try c.encode(protocolID, forKey: .protocolID)
        try c.encode(version, forKey: .version)
        try c.encode(turnDetection, forKey: .turnDetection)
        try c.encode(threshold, forKey: .threshold)
        try c.encode(silenceMS, forKey: .silenceMS)
        try c.encode(inputFormat, forKey: .inputFormat)
        if !sourceLanguage.isEmpty { try c.encode(sourceLanguage, forKey: .sourceLanguage) }
        if !appKey.isEmpty { try c.encode(appKey, forKey: .appKey) }
    }
}

/// Fixed built-in LiveTranslate service catalog: Qwen LiveTranslate, Gemini Live, Seed-LiveInterpret 2.0, Soniox.
struct LiveServiceCatalog: Codable, Equatable {
    private(set) var selectedID: String
    private(set) var profiles: [LiveServiceProfile]

    private init(slots: [LiveServiceProfile], selectedID: String) {
        self.profiles = slots
        self.selectedID = selectedID
    }

    init(_ profile: LiveServiceProfile = .qwenDefault()) {
        self.profiles = LiveServiceProfile.builtInDefaults()
        self.selectedID = LiveServiceProfile.qwenDefaultID
        use(profile)
    }

    var selected: LiveServiceProfile {
        profiles.first { $0.id == selectedID } ?? profiles[0]
    }

    func profile(id: String) -> LiveServiceProfile? {
        profiles.first { $0.id == id }
    }

    mutating func select(id: String) {
        if profiles.contains(where: { $0.id == id }) {
            selectedID = id
        }
    }

    mutating func use(_ profile: LiveServiceProfile) {
        if let slotID = LiveServiceProfile.builtInSlotID(for: profile.protocolID),
           let index = profiles.firstIndex(where: { $0.id == slotID }) {
            var normalized = profile
            normalized.id = slotID
            if let displayName = LiveServiceProfile.builtInDisplayName(for: profile.protocolID) {
                normalized.name = displayName
            }
            profiles[index] = normalized
            selectedID = slotID
            return
        }
        // Preserve unsupported protocol values inside a fixed slot so validation rejects them.
        let fallbackIndex = profiles.firstIndex(where: { $0.id == profile.id }) ?? 0
        profiles[fallbackIndex] = profile
        selectedID = profile.id
    }

    /// Resets a single built-in service slot (defaults to the active slot) back to official defaults
    /// without altering the other slots or deleting API keys.
    mutating func resetToDefault(
        id: String? = nil,
        geminiDefaultModel: String = LiveServiceProfile.geminiDefaultModelID
    ) {
        let targetID = id ?? selectedID
        guard let index = profiles.firstIndex(where: { $0.id == targetID }) else { return }
        profiles[index] = profiles[index].resetToDefault(geminiDefaultModel: geminiDefaultModel)
    }

    /// Losslessly migrates legacy multi-profile catalogs (v0.8.x / v0.9.x) into the fixed built-in slots;
    /// a slot missing from an older catalog (Soniox) gets its defaults.
    /// - Prioritizes the previously selected profile for its protocol slot.
    /// - For other protocols, prefers the first valid customized profile, then first valid profile, then default.
    /// - Upgrades Gemini's legacy default model ID only when it matches the exact old default constant.
    static func migrate(
        profiles rawProfiles: [LiveServiceProfile],
        selectedID rawSelectedID: String,
        currentGeminiDefaultModel: String = LiveServiceProfile.geminiDefaultModelID
    ) -> LiveServiceCatalog {
        let originalSelected = rawProfiles.first { $0.id == rawSelectedID }
        let defaults = LiveServiceProfile.builtInDefaults(geminiDefaultModel: currentGeminiDefaultModel)

        let migratedSlots: [LiveServiceProfile] = defaults.map { baseSlot in
            let candidates = rawProfiles.filter { $0.protocolID == baseSlot.protocolID }
            let chosen: LiveServiceProfile?
            if let selected = originalSelected, selected.protocolID == baseSlot.protocolID {
                chosen = selected
            } else {
                let validCandidates = candidates.filter { (try? $0.validate()) != nil }
                chosen = validCandidates.first(where: {
                    $0.isCustomizedFromDefault(geminiDefaultModel: currentGeminiDefaultModel)
                }) ?? validCandidates.first
            }

            guard var winner = chosen else { return baseSlot }
            winner.id = baseSlot.id
            winner.name = baseSlot.name
            if baseSlot.protocolID == LiveServiceProfile.geminiProtocolID,
               winner.modelID == LiveServiceProfile.legacyGeminiDefaultModelID {
                winner.modelID = currentGeminiDefaultModel
            }
            return winner
        }

        let mappedSelectedID = originalSelected
            .flatMap { LiveServiceProfile.builtInSlotID(for: $0.protocolID) }
            ?? LiveServiceProfile.qwenDefaultID

        return LiveServiceCatalog(slots: migratedSlots, selectedID: mappedSelectedID)
    }

    enum CodingKeys: String, CodingKey { case selectedID, profiles }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawSelectedID = try c.decode(String.self, forKey: .selectedID)
        let rawProfiles = try c.decode([LiveServiceProfile].self, forKey: .profiles)
        let ids = Set(rawProfiles.map(\.id))
        guard ids.contains(rawSelectedID), ids.count == rawProfiles.count else {
            throw DecodingError.dataCorruptedError(forKey: .selectedID, in: c, debugDescription: "Invalid profile selection")
        }
        self = Self.migrate(profiles: rawProfiles, selectedID: rawSelectedID)
    }
}
