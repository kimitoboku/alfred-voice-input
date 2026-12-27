import Foundation
import VoiceCore

public enum TranscriptRefinement {
    public static let global = "global"
    public static let maximumPromptBytes = 2_400
    public static let maximumInputBytes = 2_400
    public static let standardPrompt = L10n.text(
        "音声認識の誤字、句読点と空白を整え、発話と同じ言語で自然な文章にしてください。不要な言いよどみは除き、発話の意味と話し方を保ってください。",
        "Fix typos, punctuation, and spacing in the speech recognition output and turn it into natural text in the same language as the speech. Remove unnecessary filler words while preserving the meaning and tone of the speech."
    )

    public static func prompt(for profile: String, overrides: [String: String]) -> String {
        func custom(_ name: String) -> String? {
            guard let value = overrides[name]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty, value.utf8.count <= maximumPromptBytes else { return nil }
            return value
        }
        return custom(profile) ?? custom(global) ?? standardPrompt
    }

    /// Keep protected fragments in order and reject empty or disproportionate responses.
    public static func validated(_ response: String, original: String) -> String? {
        let output = response.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty, output.utf8.count <= maximumInputBytes * 2, !output.contains("\0"),
              output.count <= original.count * 2 + 20,
              output.count >= max(1, original.count / 2),
              protectedFragments(in: output) == protectedFragments(in: original) else { return nil }
        return output
    }

    private static func protectedFragments(in text: String) -> [String] {
        let string = text as NSString
        return EditValidator.protectedTokens.matches(in: text, range: NSRange(location: 0, length: string.length)).map {
            let fragment = string.substring(with: $0.range)
            // The matcher includes trailing punctuation on bare numbers.
            // Periods within an IP address or decimal number are left intact.
            if fragment.unicodeScalars.first.map(CharacterSet.decimalDigits.contains) == true {
                return String(fragment.reversed().drop(while: { $0 == "." || $0 == "," }).reversed())
            }
            return fragment
        }
    }
}
