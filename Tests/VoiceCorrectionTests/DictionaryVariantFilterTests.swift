import Foundation
import Testing
import VoiceCorrection

@Test func filtersUnsafeDuplicatesAndReadingForms() {
    let result = DictionaryVariantFilter.filter(
        aliases: ["クーバネティス", " クーバネティス ", "Kubernetes", "k", "https://x", "K8s", "Kube", "KUBE", "クベルネティス"],
        misrecognitions: ["クーバネティス", "Ceph", "クーパネティス", "Ceph", "政府"],
        canonical: "Kubernetes",
        reading: "くーぱねてぃす",
        existing: ["クベルネティス"]
    )
    #expect(result.aliases == ["クーバネティス", "Kube"])
    #expect(result.misrecognitions == ["Ceph", "政府"])
}

@Test func limitsEachKindToEightCandidates() {
    let words = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "india", "juliet"]
    let result = DictionaryVariantFilter.filter(
        aliases: words,
        misrecognitions: words.reversed(),
        canonical: "Kubernetes",
        reading: nil,
        existing: []
    )
    #expect(result.aliases == Array(words.prefix(8)))
    #expect(result.misrecognitions.isEmpty)
}

@Test func rejectsSingleCharacterAndProtectedCandidates() {
    let result = DictionaryVariantFilter.filter(
        aliases: ["a", "10 GB", "無効", "Envoy"],
        misrecognitions: ["政府", "not allowed"],
        canonical: "Envoy",
        reading: "えんぼい",
        existing: []
    )
    #expect(result.aliases.isEmpty)
    #expect(result.misrecognitions == ["政府"])
}
