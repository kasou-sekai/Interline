import Foundation

nonisolated enum LanguageOption: String, CaseIterable, Codable, Identifiable, Sendable {
    case simplifiedChinese = "zh-Hans"
    case english = "en-US"
    case japanese = "ja-JP"
    case korean = "ko-KR"
    case french = "fr-FR"
    case spanish = "es-ES"
    case german = "de-DE"

    var id: String { rawValue }

    var name: String {
        switch self {
        case .simplifiedChinese: String(localized: "Simplified Chinese")
        case .english: String(localized: "English")
        case .japanese: String(localized: "Japanese")
        case .korean: String(localized: "Korean")
        case .french: String(localized: "French")
        case .spanish: String(localized: "Spanish")
        case .german: String(localized: "German")
        }
    }

    var shortName: String {
        switch self {
        case .simplifiedChinese: String(localized: "ZH")
        case .english: "EN"
        case .japanese: "JA"
        case .korean: "KO"
        case .french: "FR"
        case .spanish: "ES"
        case .german: "DE"
        }
    }

    var locale: Locale { Locale(identifier: rawValue) }
    var language: Locale.Language { locale.language }
}
