import Foundation
import Testing
import VoiceCorrection
import VoiceDictionary

private func term(_ id: Int64, _ name: String, alias: String) -> DictionaryStore.Term {
    .init(id: id, canonical: name, lookupKey: name, reading: nil, xsampaJSON: nil,
          profile: .init(id: 1, name: "network", enabled: true), priority: 0, pinned: false, enabled: true,
          confirmedCount: 0, lastConfirmedAt: nil,
          variants: [.init(id: id, termID: id, text: alias, kind: .alias, mode: .scopedAuto, confirmedCount: 0, enabled: true)])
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

@Test func rejectsConflictsAndUnknownSelections() throws {
    let raw = "政府の発表"
    let edits = EditValidator.candidates(in: raw, terms: [term(1, "Ceph", alias: "政府"), term(2, "Server", alias: "政府")])
    try #require(edits.count == 2)
    #expect(EditValidator.deterministic(edits).isEmpty)
    #expect(EditValidator.choose(edits.map(\.id), from: edits) == nil)
    #expect(EditValidator.choose([999], from: edits) == nil)
    #expect(EditValidator.apply([edits[0]], to: "東京の発表") == nil)
}
