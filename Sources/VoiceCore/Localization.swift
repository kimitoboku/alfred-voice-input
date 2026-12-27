import Foundation

public enum L10n {
    public static let isJapanese: Bool = {
        let identifier = Locale.preferredLanguages.first ?? ""
        return identifier.lowercased().hasPrefix("ja")
    }()

    public static func text(_ japanese: String, _ english: String) -> String {
        isJapanese ? japanese : english
    }
}
