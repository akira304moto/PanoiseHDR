import Foundation

enum L10n {
    static let isChinese: Bool = {
        for lang in Locale.preferredLanguages {
            let lower = lang.lowercased()
            if lower.hasPrefix("zh") { return true }
            if lower.hasPrefix("en") { return false }
        }
        return false
    }()

    static func t(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }
}
