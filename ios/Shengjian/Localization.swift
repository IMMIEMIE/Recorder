import Foundation

enum InterfaceLanguage {
    static let choices = [
        ("zh-Hans", "简体中文"), ("zh-Hant", "繁體中文"), ("en", "English"),
        ("ja", "日本語"), ("ko", "한국어"), ("es", "Español"),
        ("fr", "Français"), ("de", "Deutsch"), ("ta", "தமிழ்")
    ]
    static let preference = "interface.language"
    static var selected: String { UserDefaults.standard.string(forKey: preference) ?? "system" }

    static func bundle(_ language: String) -> Bundle {
        guard language != "system", choices.contains(where: { $0.0 == language }),
              let path = Bundle.main.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return .main }
        return bundle
    }

    // The shared provider adapters report some messages in the macOS source language.
    static let messageIDs: [String: String] = {
        guard let url = bundle("zh-Hans").url(forResource: "Localizable", withExtension: "strings"),
              let data = try? Data(contentsOf: url),
              let entries = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String]
        else { return [:] }
        return Dictionary(entries.map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    }()

    static func message(_ value: String) -> String {
        if let key = messageIDs[value] { return tr(key) }
        return value
    }
}

func tr(_ key: String, _ args: CVarArg...) -> String {
    let text = InterfaceLanguage.bundle(InterfaceLanguage.selected).localizedString(forKey: key, value: nil, table: nil)
    return args.isEmpty ? text : String(format: text, arguments: args)
}

func languageName(_ code: String) -> String {
    LiveTranslateConfiguration.languages.first { $0.0 == code }?.1 ?? code
}
