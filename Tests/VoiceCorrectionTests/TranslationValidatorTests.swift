import Foundation
import Testing
import VoiceCorrection

@Test(arguments: [
    ("", "hello", nil),
    ("a\0b", "hello", nil),
    (String(repeating: "a", count: 4_801), "hello", nil),
    ("hello world", "value 42", nil),
    ("visit site", "visit https://example.com", nil),
    ("run it", "run `make test`", nil),
    ("world hello", "hello world", "world hello"),
    ("  ok 42  ", "42 ok", "ok 42"),
    ("value 42 and 42", "42 and 42 value", "value 42 and 42"),
    ("10 20 10", "10 10 20", "10 20 10"),
    ("42", "42 and 42", nil),
    ("42", "42.", "42"),
])
func translationValidation(response: String, original: String, expected: String?) {
    #expect(TranslationValidator.validated(response, original: original) == expected)
}
