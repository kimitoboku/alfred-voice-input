import Foundation

public enum DictionaryVariantFilter {
    public static let maximumPerKind = 8

    public struct Suggestions: Equatable, Sendable {
        public let aliases: [String]
        public let misrecognitions: [String]

        public init(aliases: [String], misrecognitions: [String]) {
            self.aliases = aliases
            self.misrecognitions = misrecognitions
        }
    }

    public static func filter(
        aliases: [String],
        misrecognitions: [String],
        canonical: String,
        reading: String?,
        existing: [String]
    ) -> Suggestions {
        var seen: Set<String> = []
        func include(_ value: String) {
            let key = normalized(value)
            if !key.isEmpty { seen.insert(key) }
        }
        include(canonical)
        if let reading, !reading.isEmpty {
            let forms = [
                reading,
                reading.applyingTransform(.hiraganaToKatakana, reverse: false),
                reading.applyingTransform(.hiraganaToKatakana, reverse: true),
            ]
            for form in forms.compactMap({ $0 }) { include(form) }
        }
        existing.forEach(include)

        func accept(_ value: String) -> String? {
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 2, EditValidator.isSafeVariant(text) else { return nil }
            guard seen.insert(normalized(text)).inserted else { return nil }
            return text
        }

        let acceptedAliases = aliases.compactMap(accept).prefix(maximumPerKind)
        let acceptedMisrecognitions = misrecognitions.compactMap(accept).prefix(maximumPerKind)
        return Suggestions(aliases: Array(acceptedAliases), misrecognitions: Array(acceptedMisrecognitions))
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "ja-JP"))
    }
}
