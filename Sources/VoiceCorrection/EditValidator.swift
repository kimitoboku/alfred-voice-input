import Foundation
import NaturalLanguage
import VoiceDictionary

public enum EditValidator {
    public struct Edit: Codable, Sendable {
        public let id: Int
        public let termID: Int64
        public let location: Int
        public let length: Int
        public let source: String
        public let replacement: String
        public let mode: DictionaryStore.VariantMode

        public var range: NSRange { NSRange(location: location, length: length) }
    }


    public static func deterministic(_ candidates: [Edit]) -> [Edit] {
        candidates.filter { edit in
            edit.mode == .scopedAuto && !candidates.contains { other in
                other.id != edit.id && NSIntersectionRange(edit.range, other.range).length > 0
            }
        }
    }

    public static func choose(_ ids: [Int], from options: [Edit]) -> [Edit]? {
        guard Set(ids).count == ids.count, ids.count <= options.count else { return nil }
        let chosen = options.filter { ids.contains($0.id) }
        guard chosen.count == ids.count, ordered(chosen) != nil else { return nil }
        return chosen
    }

    public static func apply(_ edits: [Edit], to raw: String) -> String? {
        guard let sorted = ordered(edits) else { return nil }
        let text = raw as NSString
        guard sorted.allSatisfy({ $0.location >= 0 && $0.length > 0 && $0.location <= text.length
            && $0.length <= text.length - $0.location && text.substring(with: $0.range) == $0.source }) else { return nil }
        let result = NSMutableString(string: raw)
        for edit in sorted.reversed() { result.replaceCharacters(in: edit.range, with: edit.replacement) }
        return result as String
    }

    private static func ordered(_ edits: [Edit]) -> [Edit]? {
        let sorted = edits.sorted { $0.location < $1.location }
        guard zip(sorted, sorted.dropFirst()).allSatisfy({ $0.location >= 0 && $1.location >= $0.location
            && $0.length <= $1.location - $0.location }) else { return nil }
        return sorted
    }

    public static func candidates(in raw: String, terms: [DictionaryStore.Term], includePhonetic: Bool = false) -> [Edit] {
        let text = raw as NSString
        let entire = NSRange(location: 0, length: text.length)
        let protected = protectedTokens.matches(in: raw, range: entire).map(\.range)
        let canonicalRanges = terms.flatMap { occurrences(of: $0.canonical, in: text, options: []) }
        let kana = includePhonetic ? kanaTokens(in: raw) : []
        var edits: [Edit] = []
        for term in terms {
            guard safeWord(term.canonical) else { continue }
            var forms = term.variants.filter(\.enabled).map { ($0.text, $0.mode) }
            if let reading = term.reading {
                forms.append((reading, .suggest))
                if let katakana = reading.applyingTransform(.hiraganaToKatakana, reverse: false) {
                    forms.append((katakana, .suggest))
                }
            }
            var matches = forms.filter { $0.0 != term.canonical && safeWord($0.0) }.flatMap { variant, mode in
                occurrences(of: variant, in: text).map { ($0, mode) }
            }
            if let reading = term.reading.flatMap(normalizedKana), reading.count >= 4 {
                matches += kana.filter { oneEditApart($0.reading, reading) }.map { ($0.range, .suggest) }
            }
            for (range, mode) in matches {
                let source = text.substring(with: range)
                guard source != term.canonical, safeWord(source), !unsafeASCIIAdjacency(source: source, range: range, in: text),
                      !protected.contains(where: { NSIntersectionRange($0, range).length > 0 }),
                      !canonicalRanges.contains(where: { $0.length >= range.length && NSIntersectionRange($0, range).length > 0 }),
                      !edits.contains(where: { $0.range == range && $0.replacement == term.canonical }) else { continue }
                edits.append(Edit(id: edits.count + 1, termID: term.id, location: range.location, length: range.length,
                                  source: source, replacement: term.canonical, mode: mode))
                if edits.count == 128 { return [] }
            }
        }
        return edits
    }

    static let protectedTokens = try! NSRegularExpression(
        pattern: #"https?://[^\s、。！？「」『』`]+|[`「『][^`」』]*[`」』]|[\p{L}\p{N}._~:-]*[/\\=@][\p{L}\p{N}._~:/\\=@%-]+|[-–]{1,2}[A-Za-z][\w-]*|[A-Za-z0-9_]+[._-][A-Za-z0-9_]+|\p{N}+[.,\p{N}]*\s*(?:ms|GHz|MHz|GB|MB|KB|kHz|Hz|kg|km|cm|mm|°C)(?![A-Za-z])|\p{N}+[\p{N}.,:%°/A-Za-z]*|無効|不要|不許可|不可|無効化|失敗|できない|しない|ではない|じゃない|ません|なかった|ない|禁止|未対応|否定|\b(?:not|no|never|false|deny|denied|disable|disabled)\b"#,
        options: [.caseInsensitive]
    )

    private static let wordCharacters = CharacterSet.letters.union(.nonBaseCharacters).union(.whitespaces)

    private static func safeWord(_ word: String) -> Bool {
        (1...80).contains(word.count)
            && word.unicodeScalars.allSatisfy(wordCharacters.contains)
            && protectedTokens.firstMatch(in: word, range: NSRange(location: 0, length: word.utf16.count)) == nil
    }

    private static func occurrences(of word: String, in text: NSString, options: NSString.CompareOptions = [.caseInsensitive, .widthInsensitive]) -> [NSRange] {
        guard !word.isEmpty else { return [] }
        var start = 0
        var ranges: [NSRange] = []
        while start < text.length {
            let match = text.range(of: word, options: options,
                                   range: NSRange(location: start, length: text.length - start))
            guard match.location != NSNotFound, match.length > 0 else { break }
            ranges.append(match)
            start = NSMaxRange(match)
        }
        return ranges
    }

    private static func unsafeASCIIAdjacency(source: String, range: NSRange, in text: NSString) -> Bool {
        func wordByte(_ codeUnit: UInt16) -> Bool {
            (48...57).contains(codeUnit) || (65...90).contains(codeUnit)
                || (97...122).contains(codeUnit) || codeUnit == 95
        }
        return (source.utf16.first.map(wordByte) == true && range.location > 0
                && wordByte(text.character(at: range.location - 1)))
            || (source.utf16.last.map(wordByte) == true && NSMaxRange(range) < text.length
                && wordByte(text.character(at: NSMaxRange(range))))
    }

    private static func kanaTokens(in raw: String) -> [(range: NSRange, reading: [Character])] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = raw
        tokenizer.setLanguage(.japanese)
        var tokens: [(range: NSRange, reading: [Character])] = []
        tokenizer.enumerateTokens(in: raw.startIndex..<raw.endIndex) { range, _ in
            if let reading = normalizedKana(String(raw[range])), reading.count >= 3 {
                tokens.append((NSRange(range, in: raw), reading))
            }
            return tokens.count < 100
        }
        return tokens
    }

    private static func normalizedKana(_ value: String) -> [Character]? {
        let normal = value.folding(options: .widthInsensitive, locale: Locale(identifier: "ja-JP"))
        guard let kana = normal.applyingTransform(.hiraganaToKatakana, reverse: true),
              kana.unicodeScalars.allSatisfy({ (0x3041...0x3096).contains($0.value) || $0.value == 0x30FC }) else { return nil }
        return Array(kana)
    }

    private static func oneEditApart(_ left: [Character], _ right: [Character]) -> Bool {
        guard abs(left.count - right.count) <= 1 else { return false }
        let common = zip(left, right).prefix { $0 == $1 }.count
        if left.count == right.count {
            return common < left.count && left.dropFirst(common + 1).elementsEqual(right.dropFirst(common + 1))
        }
        if left.count < right.count { return left.dropFirst(common).elementsEqual(right.dropFirst(common + 1)) }
        return left.dropFirst(common + 1).elementsEqual(right.dropFirst(common))
    }
}
