import Foundation
import Testing
import VoiceCore

@Test func replacesSelectionUsingUTF16Offsets() throws {
    let edit = try #require(TextInsertion.replacing(NSRange(location: 2, length: 1), in: "😀旧文", with: "日本語"))
    #expect(edit.value == "😀日本語文")
    #expect(edit.caret == NSRange(location: 5, length: 0))
}

@Test func rejectsInvalidOrSplitSelections() {
    #expect(TextInsertion.replacing(NSRange(location: 1, length: 1), in: "😀", with: "日本語") == nil)
    #expect(TextInsertion.replacing(NSRange(location: 4, length: 0), in: "本文", with: "日本語") == nil)
}
