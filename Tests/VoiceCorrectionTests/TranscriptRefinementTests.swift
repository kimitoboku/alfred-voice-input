import Foundation
import Testing
import VoiceCorrection

@Test func refinementUsesSelectedPromptAndInheritsGlobal() {
    let prompts = ["global": "標準の句読点", "chat": "短い文に整える", "notes": " \n"]
    #expect(TranscriptRefinement.prompt(for: "chat", overrides: prompts) == "短い文に整える")
    #expect(TranscriptRefinement.prompt(for: "notes", overrides: prompts) == "標準の句読点")
    #expect(TranscriptRefinement.prompt(for: "other", overrides: [:]) == TranscriptRefinement.standardPrompt)
}

@Test func refinementPreservesNumericAndCodeFragments() {
    let original = "明日は 3.5 GB を確保して `deploy --dry-run` を実行しない"
    let corrected = "明日は 3.5 GB を確保して、`deploy --dry-run` を実行しない。"
    #expect(TranscriptRefinement.validated(corrected, original: original) == corrected)
    #expect(TranscriptRefinement.validated(corrected.replacing("3.5", with: "5"), original: original) == nil)
    #expect(TranscriptRefinement.validated(corrected.replacing("--dry-run", with: "--force"), original: original) == nil)
    #expect(TranscriptRefinement.validated(corrected.replacing("しない", with: "する"), original: original) == nil)
}

@Test func refinementAcceptsSelfCorrectionAndBulletList() {
    #expect(TranscriptRefinement.validated("会議は水曜です", original: "会議は火曜、いや水曜です") == "会議は水曜です")
    let bullet = "手順:\n- 設定を開く\n- 保存する"
    #expect(TranscriptRefinement.validated(bullet, original: "次の手順です。まず設定を開く。次に保存する。") == bullet)
}

@Test func refinementRejectsDroppedNumbersAndCode() {
    #expect(TranscriptRefinement.validated("会議は13日です", original: "会議は12日、いや13日です") == nil)
    #expect(TranscriptRefinement.validated("実行して結果を確認する", original: "`ls` を実行して結果を確認する") == nil)
    #expect(TranscriptRefinement.validated("設定を確認する", original: "設定を 42 回確認する") == nil)
}

@Test func refinementAppliesLearnedStyleForSameProfileOnly() {
    let base = "短い文に整える"
    let overrides = ["global": "標準の句読点", "chat": base]
    #expect(TranscriptRefinement.prompt(for: "chat", overrides: overrides, learnedStyles: ["chat": " 敬体で書く\n"])
        == base + "\n敬体で書く")
    #expect(TranscriptRefinement.prompt(for: "chat", overrides: overrides, learnedStyles: ["other": "敬体で書く"]) == base)
    #expect(TranscriptRefinement.prompt(for: "chat", overrides: overrides, learnedStyles: ["chat": " \n"]) == base)
    #expect(TranscriptRefinement.prompt(for: "chat", overrides: [:], learnedStyles: ["chat": "敬体"])
        == TranscriptRefinement.standardPrompt + "\n敬体")
}

@Test func refinementLearnedStyleRespectsPriorityAndLimit() {
    let custom = String(repeating: "あ", count: 700)
    #expect(TranscriptRefinement.prompt(for: "chat", overrides: ["chat": custom], learnedStyles: ["chat": "敬体"])
        == custom + "\n敬体")
    #expect(TranscriptRefinement.prompt(for: "chat", overrides: ["chat": custom],
                                        learnedStyles: ["chat": String(repeating: "あ", count: 100)]) == custom)
}

@Test(arguments: [
    (" 丁寧な文体 ", "丁寧な文体"),
    ("", nil),
    ("a\0b", nil),
    (String(repeating: "あ", count: 133), String(repeating: "あ", count: 133)),
    (String(repeating: "あ", count: 134), nil),
])
func styleExtractionValidates(response: String, expected: String?) {
    #expect(StyleExtraction.validated(response) == expected)
}
