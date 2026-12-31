import Foundation

public enum TranslationValidator {
    public static func validated(_ response: String, original: String) -> String? {
        let output = response.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty, !output.contains("\0"), output.utf8.count <= 4_800 else { return nil }
        let originalCounts = counts(in: original)
        let outputCounts = counts(in: output)
        for (fragment, count) in originalCounts where outputCounts[fragment] != count {
            return nil
        }
        return output
    }

    private static let protectedTokens = try! NSRegularExpression(
        pattern: #"https?://[^\s、。！？「」『』`]+|`[^`]*`|\p{N}+[.,\p{N}]*\s*(?:ms|GHz|MHz|GB|MB|KB|kHz|Hz|kg|km|cm|mm|°C)(?![A-Za-z])|\p{N}+[\p{N}.,:%°/A-Za-z]*"#,
        options: [.caseInsensitive]
    )

    private static func counts(in text: String) -> [String: Int] {
        let string = text as NSString
        var counts: [String: Int] = [:]
        for match in protectedTokens.matches(in: text, range: NSRange(location: 0, length: string.length)) {
            let fragment = string.substring(with: match.range)
            let normalized: String
            if fragment.unicodeScalars.first.map(CharacterSet.decimalDigits.contains) == true {
                normalized = String(fragment.reversed().drop(while: { $0 == "." || $0 == "," }).reversed())
            } else {
                normalized = fragment
            }
            counts[normalized, default: 0] += 1
        }
        return counts
    }
}
