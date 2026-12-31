import Foundation
import Testing
import VoiceCorrection

@Test func selectionCommandEncodePromptRejectsInvalidInput() {
    #expect(SelectionCommand.encodePrompt(kind: .edit, instruction: "  \n", selection: "text") == nil)
    #expect(SelectionCommand.encodePrompt(kind: .edit, instruction: "fix\0it", selection: "text") == nil)
    #expect(SelectionCommand.encodePrompt(kind: .edit, instruction: String(repeating: "あ", count: 267), selection: "text") == nil)
    #expect(SelectionCommand.encodePrompt(kind: .edit, instruction: "fix", selection: "") == nil)
    #expect(SelectionCommand.encodePrompt(kind: .edit, instruction: "fix", selection: "a\0b") == nil)
    #expect(SelectionCommand.encodePrompt(kind: .edit, instruction: "fix", selection: String(repeating: "a", count: 1_601)) == nil)
}

@Test func selectionCommandEncodePromptAcceptsValidInput() throws {
    let encoded = try #require(SelectionCommand.encodePrompt(kind: .ask, instruction: " 要約して ", selection: "hello"))
    let payload = try JSONDecoder().decode(SelectionCommandPayload.self, from: Data(encoded.utf8))
    #expect(payload == SelectionCommandPayload(kind: .ask, instruction: "要約して", selection: "hello"))
    #expect(SelectionCommand.encodePrompt(kind: .edit, instruction: String(repeating: "a", count: 800),
                                         selection: String(repeating: "a", count: 1_600)) != nil)
}

@Test(arguments: [
    (" 結果です ", "結果です"),
    ("", nil),
    ("a\0b", nil),
    (String(repeating: "a", count: 4_801), nil),
])
func selectionCommandValidated(response: String, expected: String?) {
    #expect(SelectionCommand.validated(response, kind: .edit) == expected)
    #expect(SelectionCommand.validated(response, kind: .ask) == expected)
}
