import Foundation

public enum TextInsertion {
    /// AX reports selection offsets in UTF-16. Reject stale or split-character ranges.
    public static func replacing(_ range: NSRange, in value: String, with text: String) -> (value: String, caret: NSRange)? {
        guard range.location >= 0, range.length >= 0, range.location <= value.utf16.count,
              range.length <= value.utf16.count - range.location,
              let selection = Range(range, in: value),
              selection.lowerBound.samePosition(in: value.unicodeScalars) != nil,
              selection.upperBound.samePosition(in: value.unicodeScalars) != nil else { return nil }
        return (value.replacingCharacters(in: selection, with: text),
                NSRange(location: range.location + text.utf16.count, length: 0))
    }
}
