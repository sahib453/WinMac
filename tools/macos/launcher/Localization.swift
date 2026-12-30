// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
import Foundation

// Resolve once per launch. This preference belongs to the app, never to a game profile.
enum LauncherLanguage: String, CaseIterable {
    case system, en, simplifiedChinese = "zh-Hans"

    static let preference = "launcherLanguage"
    static let current = selected(in: .standard)

    static func selected(in defaults: UserDefaults) -> Self {
        Self(rawValue: defaults.string(forKey: preference) ?? "") ?? .system
    }

    var name: String {
        switch self {
        case .system: L("Follow system")
        case .en: "English"
        case .simplifiedChinese: "简体中文"
        }
    }

    func resolved(preferred: [String]) -> Self {
        guard self == .system else { return self }
        let language = Locale.Language(identifier: preferred.first ?? "en")
        if language.languageCode == "zh", language.script == "Hans" { return .simplifiedChinese }
        return .en
    }
}

struct Localization {
    static let current = Localization(language: .current)
    private let bundle: Bundle?
    private let english: Bundle?

    init(language: LauncherLanguage, preferred: [String] = Locale.preferredLanguages, resources: URL? = Bundle.main.resourceURL) {
        func table(_ code: String) -> Bundle? {
            resources.flatMap { Bundle(url: $0.appendingPathComponent(code + ".lproj")) }
        }
        english = table("en")
        bundle = table(language.resolved(preferred: preferred).rawValue)
    }

    // English source strings double as keys, so even a standalone swiftc binary has usable UI.
    func text(_ key: String) -> String {
        let fallback = english?.localizedString(forKey: key, value: key, table: nil) ?? key
        return bundle?.localizedString(forKey: key, value: fallback, table: nil) ?? fallback
    }
}

func L(_ english: String) -> String { Localization.current.text(english) }

// Only format explicit templates. Percentages in plain labels and values are literal.
func LF(_ english: String, _ values: String...) -> String {
    func render(_ format: String) -> String? {
        let parts = format.components(separatedBy: "%@")
        guard parts.count == values.count + 1, !parts.contains(where: { $0.contains("%") }) else { return nil }
        return zip(values, parts.dropFirst()).reduce(into: parts[0]) { $0 += $1.0 + $1.1 }
    }
    return render(L(english)) ?? render(english) ?? english
}

// Preserve the emphasis and line breaks of the original SwiftUI string literals.
func localizedMarkdown(_ key: String) -> AttributedString {
    let text = L(key)
    return (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
        ?? AttributedString(text)
}

// Match known one-argument messages at the UI boundary. Leave unfamiliar tool output verbatim.
func localizedDiagnostic(_ message: String, templates: [String]) -> String {
    for template in templates {
        let parts = template.components(separatedBy: "%@")
        guard parts.count == 2, message.count >= parts[0].count + parts[1].count,
              message.hasPrefix(parts[0]), message.hasSuffix(parts[1]) else { continue }
        return LF(template, String(message.dropFirst(parts[0].count).dropLast(parts[1].count)))
    }
    return L(message)
}
