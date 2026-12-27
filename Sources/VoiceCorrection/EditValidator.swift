import Foundation
import VoiceCore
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
        public let confidence: Double?

        public init(
            id: Int,
            termID: Int64,
            location: Int,
            length: Int,
            source: String,
            replacement: String,
            mode: DictionaryStore.VariantMode,
            confidence: Double? = nil
        ) {
            self.id = id
            self.termID = termID
            self.location = location
            self.length = length
            self.source = source
            self.replacement = replacement
            self.mode = mode
            self.confidence = confidence
        }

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

    public static func candidates(
        in raw: String,
        terms: [DictionaryStore.Term],
        includePhonetic: Bool = false,
        confidenceSpans: [ConfidenceSpan] = []
    ) -> [Edit] {
        let text = raw as NSString
        let entire = NSRange(location: 0, length: text.length)
        let protected = protectedTokens.matches(in: raw, range: entire).map(\.range)
        let canonicalRanges = terms.flatMap { occurrences(of: $0.canonical, in: text, options: []) }
        let runs = includePhonetic ? readingRuns(in: raw) : []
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
                matches += readingMatches(reading, in: runs).map { ($0, .suggest) }
            }
            for (range, mode) in matches {
                let source = text.substring(with: range)
                guard source != term.canonical, safeWord(source), !unsafeASCIIAdjacency(source: source, range: range, in: text),
                      !protected.contains(where: { NSIntersectionRange($0, range).length > 0 }),
                      !canonicalRanges.contains(where: { $0.length >= range.length && NSIntersectionRange($0, range).length > 0 }),
                      !edits.contains(where: { $0.range == range && $0.replacement == term.canonical }) else { continue }
                edits.append(Edit(id: edits.count + 1, termID: term.id, location: range.location, length: range.length,
                                  source: source, replacement: term.canonical, mode: mode,
                                  confidence: ConfidenceSpan.average(for: range, in: confidenceSpans)))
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

    public static func isSafeVariant(_ word: String) -> Bool {
        safeWord(word)
    }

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

    private struct ReadingRun {
        var characters: [Character] = []
        var ranges: [NSRange] = []
    }

    private static let letterReadings: [Character: [Character]] = [
        "a": Array("えー"), "b": Array("びー"), "c": Array("しー"), "d": Array("でぃー"),
        "e": Array("いー"), "f": Array("えふ"), "g": Array("じー"), "h": Array("えいち"),
        "i": Array("あい"), "j": Array("じぇー"), "k": Array("けー"), "l": Array("える"),
        "m": Array("えむ"), "n": Array("えぬ"), "o": Array("おー"), "p": Array("ぴー"),
        "q": Array("きゅー"), "r": Array("あーる"), "s": Array("えす"), "t": Array("てぃー"),
        "u": Array("ゆー"), "v": Array("ぶい"), "w": Array("だぶりゅー"), "x": Array("えっくす"),
        "y": Array("わい"), "z": Array("ぜっと"),
    ]

    private static func readingRuns(in raw: String) -> [ReadingRun] {
        var runs: [ReadingRun] = []
        var current = ReadingRun()
        func flush() {
            if !current.characters.isEmpty { runs.append(current) }
            current = ReadingRun()
        }
        var index = raw.startIndex
        while index < raw.endIndex {
            let next = raw.index(after: index)
            let character = raw[index]
            let range = NSRange(index..<next, in: raw)
            let folded = String(character).folding(options: .widthInsensitive, locale: Locale(identifier: "ja-JP"))
            if character == " " || character == "\u{3000}" || character == "\t" {
                index = next
                continue
            }
            if folded.count == 1, let letter = folded.first, let ascii = letter.asciiValue,
               (65...90).contains(ascii) || (97...122).contains(ascii),
               let reading = letterReadings[Character(letter.lowercased())] {
                for character in reading {
                    current.characters.append(expandedLongVowel(character, after: current.characters.last))
                    current.ranges.append(range)
                }
            } else if let kana = normalizedKanaCharacter(folded) {
                current.characters.append(expandedLongVowel(kana, after: current.characters.last))
                current.ranges.append(range)
            } else {
                flush()
            }
            index = next
        }
        flush()
        return runs
    }

    private static func normalizedKanaCharacter(_ value: String) -> Character? {
        guard let kana = value.applyingTransform(.hiraganaToKatakana, reverse: true) else { return nil }
        let characters = Array(kana)
        guard characters.count == 1, let character = characters.first,
              character.unicodeScalars.count == 1,
              let scalar = character.unicodeScalars.first else { return nil }
        return (0x3041...0x3096).contains(scalar.value) || scalar.value == 0x30FC ? character : nil
    }

    private static func expandedLongVowel(_ character: Character, after previous: Character?) -> Character {
        guard character == "ー", let previous, previous != "ー" else { return character }
        let pair = String([previous, character])
        guard let expanded = pair.applyingTransform(.hiraganaToKatakana, reverse: true),
              expanded.count == 2, let last = expanded.last else { return character }
        return last
    }

    private static func normalizedKana(_ value: String) -> [Character]? {
        let normal = value.folding(options: .widthInsensitive, locale: Locale(identifier: "ja-JP"))
        var result: [Character] = []
        for character in normal {
            guard let kana = normalizedKanaCharacter(String(character)) else { return nil }
            result.append(expandedLongVowel(kana, after: result.last))
        }
        return result
    }

    private static func readingMatches(_ reading: [Character], in runs: [ReadingRun]) -> [NSRange] {
        let lengths = [reading.count + 1, reading.count, reading.count - 1].filter { $0 >= 3 }
        var matches: [NSRange] = []
        for run in runs {
            var start = 0
            while start < run.characters.count {
                var matched: (range: NSRange, length: Int)?
                for length in lengths where start + length <= run.characters.count {
                    let slice = run.characters[start..<(start + length)]
                    guard matchesReading(slice, reading) else { continue }
                    let first = run.ranges[start]
                    let last = run.ranges[start + length - 1]
                    matched = (NSRange(location: first.location, length: NSMaxRange(last) - first.location), length)
                    break
                }
                if let matched {
                    matches.append(matched.range)
                    start += matched.length
                } else {
                    start += 1
                }
            }
        }
        return matches
    }

    private static func matchesReading(_ candidate: ArraySlice<Character>, _ reading: [Character]) -> Bool {
        if candidate.elementsEqual(reading) { return true }
        guard abs(candidate.count - reading.count) <= 1 else { return false }
        let candidate = Array(candidate)
        let common = zip(candidate, reading).prefix { $0 == $1 }.count
        if candidate.count == reading.count {
            return common < candidate.count && candidate.dropFirst(common + 1).elementsEqual(reading.dropFirst(common + 1))
        }
        if candidate.count == reading.count + 1 {
            guard common > 0, common < reading.count else { return false }
            return candidate.dropFirst(common + 1).elementsEqual(reading.dropFirst(common))
        }
        guard common > 0, common < candidate.count else { return false }
        return candidate.dropFirst(common).elementsEqual(reading.dropFirst(common + 1))
    }
}
