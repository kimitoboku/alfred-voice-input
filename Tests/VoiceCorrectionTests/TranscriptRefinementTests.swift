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
