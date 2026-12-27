import Foundation
import Testing
import VoiceCore
import VoiceCorrection
import VoiceDictionary

private func term(_ id: Int64, _ name: String, alias: String) -> DictionaryStore.Term {
    .init(id: id, canonical: name, lookupKey: name, reading: nil, xsampaJSON: nil,
          profile: .init(id: 1, name: "network", enabled: true), priority: 0, pinned: false, enabled: true,
          confirmedCount: 0, lastConfirmedAt: nil,
          variants: [.init(id: id, termID: id, text: alias, kind: .alias, mode: .scopedAuto, confirmedCount: 0, enabled: true)])
}

private func readingTerm(_ id: Int64, _ name: String, reading: String) -> DictionaryStore.Term {
    .init(id: id, canonical: name, lookupKey: name, reading: reading, xsampaJSON: nil,
          profile: .init(id: 1, name: "network", enabled: true), priority: 0, pinned: false, enabled: true,
          confirmedCount: 0, lastConfirmedAt: nil)
}

@Test func protectsPathsAndCode() {
    let raw = "エンボイを確認 https://host/エンボイ、`エンボイ`、10 GB、エンボイしない、OpenStack"
    let edits = EditValidator.candidates(in: raw, terms: [
        term(1, "Envoy", alias: "エンボイ"), term(2, "Gigabytes", alias: "GB"),
        term(3, "Other", alias: "Stack"), term(4, "Enable", alias: "しない"),
    ])
    let approved = EditValidator.deterministic(edits)
    #expect(EditValidator.apply(approved, to: raw) == "Envoyを確認 https://host/エンボイ、`エンボイ`、10 GB、Envoyしない、OpenStack")
}

@Test func attachesRecognitionConfidenceToCandidates() {
    let raw = "エンボイと政府"
    let edits = EditValidator.candidates(
        in: raw,
        terms: [term(1, "Envoy", alias: "エンボイ"), term(2, "Ceph", alias: "政府")],
        confidenceSpans: [
            .init(location: 0, length: 4, value: 0.5),
            .init(location: 5, length: 2, value: 0.25),
        ]
    )
    #expect(edits.map(\.source) == ["エンボイ", "政府"])
    #expect(edits.map(\.confidence) == [0.5, 0.25])
}

@Test(arguments: [
    ("エンジン Xの設定値を教えて。", "Nginxの設定値を教えて。"),
    ("エンジンXの設定値を教えて。", "Nginxの設定値を教えて。"),
    ("エンジン　Ｘの設定値を教えて。", "Nginxの設定値を教えて。"),
    ("エンジンエックスの設定値を教えて。", "Nginxの設定値を教えて。"),
    ("えんしんえっくすの設定値を教えて。", "Nginxの設定値を教えて。"),
])
func matchesReadingAcrossLettersAndWhitespace(raw: String, expected: String) {
    let edits = EditValidator.candidates(
        in: raw,
        terms: [readingTerm(1, "Nginx", reading: "えんじんえっくす")],
        includePhonetic: true
    )
    #expect(edits.map(\.replacement) == ["Nginx"])
    #expect(EditValidator.apply(edits, to: raw) == expected)
}

@Test(arguments: [
    ("クーバネティスを使う", "Kubernetesを使う"),
    ("クウパネティスを使う", "Kubernetesを使う"),
    ("エーピーアイを確認", "APIを確認"),
    ("ええぴいあいを確認", "APIを確認"),
])
func matchesReadingsWithLongVowels(raw: String, expected: String) {
    let edits = EditValidator.candidates(
        in: raw,
        terms: [
            readingTerm(1, "Kubernetes", reading: "くーぱねてぃす"),
            readingTerm(2, "API", reading: "えーぴーあい"),
        ],
        includePhonetic: true
    )
    #expect(EditValidator.apply(edits, to: raw) == expected)
}

@Test func rejectsConflictsAndUnknownSelections() throws {
    let raw = "政府の発表"
    let edits = EditValidator.candidates(in: raw, terms: [term(1, "Ceph", alias: "政府"), term(2, "Server", alias: "政府")])
    try #require(edits.count == 2)
    #expect(EditValidator.deterministic(edits).isEmpty)
    #expect(EditValidator.choose(edits.map(\.id), from: edits) == nil)
    #expect(EditValidator.choose([999], from: edits) == nil)
    #expect(EditValidator.apply([edits[0]], to: "東京の発表") == nil)
}
