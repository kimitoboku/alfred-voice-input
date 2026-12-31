import Foundation
import XCTest
@testable import VoiceDictionary

final class VoiceDictionaryTests: XCTestCase {
    private func makeStore() throws -> DictionaryStore {
        try DictionaryStore(inMemory: true)
    }

    func testTermSearchAndScopedCandidates() throws {
        let store = try makeStore()
        let term = try store.upsert(.init(canonical: "Envoy", profile: "network", reading: "えんぼい", priority: 2, pinned: true)).term
        _ = try store.addVariant(termID: term.id, text: "エンボイ", kind: .misrecognition)
        _ = try store.upsert(.init(canonical: "Cargo", profile: "coding", reading: "かーご"))

        XCTAssertEqual(try store.search(query: "env", profile: "network").map(\.canonical), ["Envoy"])
        XCTAssertTrue(try store.search(query: "cargo", profile: "network").isEmpty)
        XCTAssertEqual(try store.candidates(in: "エンボイ", profile: "network").map(\.replacement), ["Envoy"])
    }

    func testDictionaryRegistrationRejectsDuplicatesAndRemovalCanBeRestored() throws {
        let store = try makeStore()
        let term = try store.createTerm(.init(canonical: "Envoy", profile: "network", reading: "えんぼい", pinned: true)).term
        try store.addVariant(termID: term.id, text: "エンボイ")
        let original = try store.term(id: term.id)
        let revision = try store.currentRevision()

        XCTAssertThrowsError(try store.createTerm(.init(canonical: "Envoy", profile: "network"))) { error in
            XCTAssertEqual(error as? DictionaryError, .termAlreadyExists)
        }
        XCTAssertEqual(try store.term(id: term.id), original)
        XCTAssertEqual(try store.currentRevision(), revision)

        try store.disableTerm(id: term.id)
        XCTAssertTrue(try store.search(query: "えんぼい").isEmpty)
        XCTAssertTrue(try store.candidates(in: "エンボイ", profile: "network").isEmpty)
        XCTAssertEqual(try store.search(query: "えんぼい", includeDisabled: true).first?.enabled, false)
        try store.setTermEnabled(id: term.id, enabled: true)
        XCTAssertEqual(try store.term(id: term.id), original)
        XCTAssertEqual(try store.candidates(in: "エンボイ", profile: "network").map(\.replacement), ["Envoy"])
    }

    func testDictionaryListCanPageThroughOneProfileWithoutGlobalTerms() throws {
        let store = try makeStore()
        try store.createTerm(.init(canonical: "Cache", profile: "global"))
        try store.createTerm(.init(canonical: "DNS", profile: "network"))
        try store.createTerm(.init(canonical: "TLS", profile: "network"))

        XCTAssertEqual(try store.search(query: "", profile: "network").map(\.canonical), ["Cache", "DNS", "TLS"])
        XCTAssertEqual(try store.search(query: "", profile: "network", limit: 1, includeGlobal: false).map(\.canonical), ["DNS"])
        XCTAssertEqual(try store.search(query: "", profile: "network", limit: 1, includeGlobal: false, offset: 1).map(\.canonical), ["TLS"])
    }

    func testCorrectionConfirmationAndRevert() throws {
        let store = try makeStore()
        let session = try store.createSession(.init(backendID: "apple_dictation", modelID: "test", rawText: "エンボイ", finalText: "エンボイ"))
        let correction = try store.submitCorrection(sessionID: session.id, correctedText: "Envoy")
        XCTAssertEqual(correction.proposals.count, 1)
        _ = try store.confirmCorrection(id: correction.id, changes: [.init(canonical: "Envoy", variant: "エンボイ")])
        XCTAssertEqual(try store.candidates(in: "エンボイ").count, 1)
        _ = try store.revertCorrection(id: correction.id)
        XCTAssertTrue(try store.candidates(in: "エンボイ").isEmpty)
    }

    func testApprovalRejectsUnproposedChangesAndUndoPreservesLaterApproval() throws {
        let store = try makeStore()
        let session = try store.createSession(.init(backendID: "test", modelID: "test", rawText: "政府", finalText: "政府"))
        let first = try store.submitCorrection(sessionID: session.id, correctedText: "Ceph")
        XCTAssertThrowsError(try store.confirmCorrection(id: first.id, changes: [.init(canonical: "Fabricated", variant: "政府")]))
        let change = DictionaryStore.CorrectionChange(canonical: "Ceph", variant: "政府")
        _ = try store.confirmCorrection(id: first.id, changes: [change])
        let second = try store.submitCorrection(sessionID: session.id, correctedText: "Ceph")
        _ = try store.confirmCorrection(id: second.id, changes: [change])
        _ = try store.revertCorrection(id: first.id)
        XCTAssertEqual(try store.contextTerms(profile: "global").first?.confirmedCount, 1)
        XCTAssertEqual(try store.candidates(in: "政府").count, 1)
        _ = try store.revertCorrection(id: second.id)
        XCTAssertTrue(try store.contextTerms(profile: "global").isEmpty)
    }

    func testDesignFormatImportsAndKeepsDisabledAliasesDisabled() throws {
        let input = Data(#"{"schema_version":1,"terms":[{"canonical":"Envoy","readings":["えんぼい"],"profile":"network","variants":[{"text":"エンボイ","kind":"alias","enabled":false}]}]}"#.utf8)
        let store = try makeStore()
        _ = try store.importJSON(input)
        let term = try XCTUnwrap(store.search(query: "Envoy", profile: "network").first)
        XCTAssertEqual(term.reading, "えんぼい")
        XCTAssertEqual(term.variants.first(where: { $0.kind == .alias })?.enabled, false)
        let destination = try makeStore()
        _ = try destination.importJSON(store.exportJSON())
        XCTAssertTrue(try destination.candidates(in: "エンボイ", profile: "network").isEmpty)
    }

    func testExportImportRoundTrip() throws {
        let source = try makeStore()
        let term = try source.upsert(.init(canonical: "QNAME minimisation", profile: "network", reading: "きゅーねーむ ミニマイゼーション")).term
        _ = try source.addVariant(termID: term.id, text: "QNAME minimum", kind: .misrecognition)
        let data = try source.exportJSON()

        let destination = try makeStore()
        let result = try destination.importJSON(data)
        XCTAssertEqual(result.importedTerms, 1)
        XCTAssertEqual(try destination.search(query: "QNAME", profile: "network").first?.canonical, "QNAME minimisation")
        XCTAssertEqual(try destination.candidates(in: "QNAME minimum", profile: "network").first?.replacement, "QNAME minimisation")
    }

    func testHistoryDeletionScrubsCorrectionText() throws {
        let store = try makeStore()
        let old = Date(timeIntervalSince1970: 10)
        let session = try store.createSession(.init(createdAt: old, backendID: "test", modelID: "test", rawText: "private text", finalText: "private text"))
        let change = try store.submitCorrection(sessionID: session.id, correctedText: "changed")
        _ = try store.deleteHistory(olderThan: Date(timeIntervalSince1970: 20))
        XCTAssertNil(try store.session(id: session.id))
        XCTAssertEqual(try store.correction(id: change.id)?.beforeText, "")
        XCTAssertEqual(try store.correction(id: change.id)?.afterText, "")
    }

    private let autoApprovalBundleID = "com.example.autolearn"

    private func makeChange(canonical: String = "Envoy", variant: String = "エンボイ") -> DictionaryStore.CorrectionChange {
        .init(canonical: canonical, variant: variant, kind: .misrecognition, mode: .suggest, profile: "global")
    }

    private func makeSession(_ store: DictionaryStore, bundleID: String? = "com.example.autolearn", text: String = "エンボイ") throws -> DictionaryStore.Session {
        try store.createSession(.init(bundleID: bundleID, backendID: "test", modelID: "test", rawText: text, finalText: text))
    }

    private func makeCorrection(_ store: DictionaryStore, sessionID: String, correctedText: String = "Envoy") throws -> DictionaryStore.CorrectionSubmission {
        try store.submitCorrection(sessionID: sessionID, correctedText: correctedText)
    }

    private func makeTarget(_ store: DictionaryStore, canonical: String = "Envoy", reading: String? = "えんぼい") throws -> DictionaryStore.Term {
        try store.createTerm(.init(canonical: canonical, profile: "global", reading: reading)).term
    }

    private func addEvidenceCorrection(_ store: DictionaryStore, bundleID: String? = "com.example.autolearn") throws -> DictionaryStore.CorrectionSubmission {
        let session = try makeSession(store, bundleID: bundleID)
        return try makeCorrection(store, sessionID: session.id)
    }

    func testAutoApprovalFirstASRCorrectionIsHeldPending() throws {
        let store = try makeStore()
        let target = try makeTarget(store)
        let first = try addEvidenceCorrection(store)
        XCTAssertEqual(try store.autoApproveCorrection(id: first.id, change: makeChange()), .insufficientEvidence)
        XCTAssertEqual(try store.correction(id: first.id)?.status, "pending")
        XCTAssertTrue(try store.candidates(in: "エンボイ").isEmpty)
        XCTAssertEqual(try store.term(id: target.id)?.confirmedCount, 0)
    }

    func testAutoApprovalApprovesSecondSessionWithSameBundle() throws {
        let store = try makeStore()
        let target = try makeTarget(store)
        let first = try addEvidenceCorrection(store)
        XCTAssertEqual(try store.autoApproveCorrection(id: first.id, change: makeChange()), .insufficientEvidence)
        let second = try addEvidenceCorrection(store)
        let result = try store.autoApproveCorrection(id: second.id, change: makeChange())
        XCTAssertEqual(result, .approved(correctionID: second.id, revision: try store.currentRevision()))
        XCTAssertEqual(try store.correction(id: second.id)?.status, "confirmed")
        let term = try XCTUnwrap(store.term(id: target.id))
        XCTAssertTrue(term.variants.contains { $0.text == "エンボイ" && $0.kind == .misrecognition && $0.mode == .suggest && $0.enabled })
        XCTAssertEqual(try store.candidates(in: "エンボイ").map(\.replacement), ["Envoy"])
    }

    func testAutoApprovalIgnoresSameSessionResends() throws {
        let store = try makeStore()
        _ = try makeTarget(store)
        let session = try makeSession(store)
        let first = try makeCorrection(store, sessionID: session.id)
        let second = try makeCorrection(store, sessionID: session.id)
        XCTAssertEqual(try store.autoApproveCorrection(id: first.id, change: makeChange()), .insufficientEvidence)
        XCTAssertEqual(try store.autoApproveCorrection(id: second.id, change: makeChange()), .insufficientEvidence)
        XCTAssertEqual(try store.correction(id: first.id)?.status, "pending")
        XCTAssertEqual(try store.correction(id: second.id)?.status, "pending")
    }

    func testAutoApprovalExcludesRejectedCorrectionFromEvidence() throws {
        let store = try makeStore()
        _ = try makeTarget(store)
        let rejected = try addEvidenceCorrection(store)
        _ = try store.rejectCorrection(id: rejected.id)
        let second = try addEvidenceCorrection(store)
        XCTAssertEqual(try store.autoApproveCorrection(id: second.id, change: makeChange()), .insufficientEvidence)
        let third = try addEvidenceCorrection(store)
        let result = try store.autoApproveCorrection(id: third.id, change: makeChange())
        XCTAssertEqual(result, .approved(correctionID: third.id, revision: try store.currentRevision()))
        XCTAssertEqual(try store.correction(id: second.id)?.status, "pending")
    }

    func testAutoApprovalRequiresTargetReading() throws {
        let store = try makeStore()
        _ = try makeTarget(store, reading: nil)
        _ = try addEvidenceCorrection(store)
        let second = try addEvidenceCorrection(store)
        XCTAssertEqual(try store.autoApproveCorrection(id: second.id, change: makeChange()), .manual)
        XCTAssertEqual(try store.correction(id: second.id)?.status, "pending")
        XCTAssertTrue(try store.candidates(in: "エンボイ").isEmpty)
    }

    func testAutoApprovalRejectsHomophoneOtherTerm() throws {
        let store = try makeStore()
        _ = try makeTarget(store, canonical: "Envoy", reading: "えんぼい")
        _ = try makeTarget(store, canonical: "Enby", reading: "えんぼい")
        _ = try addEvidenceCorrection(store)
        let second = try addEvidenceCorrection(store)
        XCTAssertEqual(try store.autoApproveCorrection(id: second.id, change: makeChange()), .manual)
        XCTAssertTrue(try store.candidates(in: "エンボイ").isEmpty)
    }

    func testAutoApprovalRejectsSourceMatchingOtherTermCanonical() throws {
        let store = try makeStore()
        _ = try makeTarget(store, canonical: "Envoy", reading: "えんぼい")
        _ = try makeTarget(store, canonical: "エンボイ", reading: nil)
        _ = try addEvidenceCorrection(store)
        let second = try addEvidenceCorrection(store)
        XCTAssertEqual(try store.autoApproveCorrection(id: second.id, change: makeChange()), .manual)
        XCTAssertTrue(try store.candidates(in: "エンボイ").isEmpty)
    }

    func testAutoApprovalRejectsSourceMatchingOtherTermVariant() throws {
        let store = try makeStore()
        let target = try makeTarget(store, canonical: "Envoy", reading: "えんぼい")
        let other = try makeTarget(store, canonical: "Cargo", reading: "かーご")
        _ = try store.addVariant(termID: other.id, text: "エンボイ", kind: .misrecognition)
        _ = try addEvidenceCorrection(store)
        let second = try addEvidenceCorrection(store)
        XCTAssertEqual(try store.autoApproveCorrection(id: second.id, change: makeChange()), .manual)
        XCTAssertEqual(try store.correction(id: second.id)?.status, "pending")
        let saved = try XCTUnwrap(store.term(id: target.id))
        XCTAssertFalse(saved.variants.contains { $0.text == "エンボイ" })
        XCTAssertFalse(try store.candidates(in: "エンボイ").contains { $0.replacement == "Envoy" })
    }

    func testAutoApprovalRejectsDisabledSameCandidate() throws {
        let store = try makeStore()
        let target = try makeTarget(store, canonical: "Envoy", reading: "えんぼい")
        _ = try store.updateTerm(id: target.id, edit: .init(
            canonical: "Envoy",
            profile: "global",
            reading: "えんぼい",
            variants: [.init(text: "エンボイ", kind: .misrecognition, mode: .suggest, enabled: false)]
        ))
        _ = try addEvidenceCorrection(store)
        let second = try addEvidenceCorrection(store)
        XCTAssertEqual(try store.autoApproveCorrection(id: second.id, change: makeChange()), .manual)
        XCTAssertTrue(try store.candidates(in: "エンボイ").isEmpty)
    }

    func testAutoApprovalRerunIsIdempotent() throws {
        let store = try makeStore()
        let target = try makeTarget(store)
        _ = try addEvidenceCorrection(store)
        let second = try addEvidenceCorrection(store)
        XCTAssertEqual(try store.autoApproveCorrection(id: second.id, change: makeChange()), .approved(correctionID: second.id, revision: try store.currentRevision()))
        let revision = try store.currentRevision()
        let termBefore = try XCTUnwrap(store.term(id: target.id))
        let variantBefore = try XCTUnwrap(termBefore.variants.first { $0.text == "エンボイ" && $0.kind == .misrecognition })
        XCTAssertEqual(try store.autoApproveCorrection(id: second.id, change: makeChange()), .approved(correctionID: second.id, revision: revision))
        XCTAssertEqual(try store.currentRevision(), revision)
        let termAfter = try XCTUnwrap(store.term(id: target.id))
        XCTAssertEqual(termAfter.confirmedCount, termBefore.confirmedCount)
        XCTAssertEqual(termAfter.variants.first { $0.text == "エンボイ" && $0.kind == .misrecognition }?.confirmedCount, variantBefore.confirmedCount)
    }

    func testAutoApprovalRevertRemovesCandidate() throws {
        let store = try makeStore()
        _ = try makeTarget(store)
        _ = try addEvidenceCorrection(store)
        let second = try addEvidenceCorrection(store)
        _ = try store.autoApproveCorrection(id: second.id, change: makeChange())
        XCTAssertEqual(try store.candidates(in: "エンボイ").count, 1)
        _ = try store.revertCorrection(id: second.id)
        XCTAssertTrue(try store.candidates(in: "エンボイ").isEmpty)
        XCTAssertEqual(try store.correction(id: second.id)?.status, "reverted")
        XCTAssertEqual(try store.autoApproveCorrection(id: second.id, change: makeChange()), .manual)
    }

    func testAutoApprovalRequiresKnownBundleID() throws {
        let store = try makeStore()
        _ = try makeTarget(store)
        let nilSession = try makeSession(store, bundleID: nil)
        let nilCorrection = try makeCorrection(store, sessionID: nilSession.id)
        XCTAssertEqual(try store.autoApproveCorrection(id: nilCorrection.id, change: makeChange()), .manual)
        let emptySession = try makeSession(store, bundleID: "")
        let emptyCorrection = try makeCorrection(store, sessionID: emptySession.id)
        XCTAssertEqual(try store.autoApproveCorrection(id: emptyCorrection.id, change: makeChange()), .manual)
    }

    func testAutoApprovalRequiresUniqueActiveGlobalTarget() throws {
        do {
            let store = try makeStore()
            _ = try addEvidenceCorrection(store)
            let second = try addEvidenceCorrection(store)
            XCTAssertEqual(try store.autoApproveCorrection(id: second.id, change: makeChange()), .manual)
        }
        do {
            let store = try makeStore()
            _ = try store.createTerm(.init(canonical: "Envoy", profile: "network", reading: "えんぼい"))
            _ = try addEvidenceCorrection(store)
            let second = try addEvidenceCorrection(store)
            XCTAssertEqual(try store.autoApproveCorrection(id: second.id, change: makeChange()), .manual)
        }
        do {
            let store = try makeStore()
            let target = try makeTarget(store)
            _ = try store.disableTerm(id: target.id)
            _ = try addEvidenceCorrection(store)
            let second = try addEvidenceCorrection(store)
            XCTAssertEqual(try store.autoApproveCorrection(id: second.id, change: makeChange()), .manual)
        }
        do {
            let store = try makeStore()
            _ = try makeTarget(store, canonical: "Envoy", reading: "えんぼい")
            _ = try makeTarget(store, canonical: "ENVOY", reading: "いんぼい")
            _ = try addEvidenceCorrection(store)
            let second = try addEvidenceCorrection(store)
            XCTAssertEqual(try store.autoApproveCorrection(id: second.id, change: makeChange()), .manual)
        }
    }

    func testHistoryBrowserFiltersBeforePagingAndOnlyReturnsSavedTranscripts() throws {
        let store = try makeStore()
        let cutoff = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try store.createSession(.init(createdAt: cutoff.addingTimeInterval(-1),
                                         backendID: "test", modelID: "test", finalText: "API 90%"))
        let oldest = try store.createSession(.init(createdAt: cutoff,
                                                  backendID: "test", modelID: "test", finalText: "API 80%"))
        let latest = try store.createSession(.init(createdAt: cutoff.addingTimeInterval(1),
                                                  backendID: "test", modelID: "test", finalText: "API 95%"))
        let unrelated = try store.createSession(.init(createdAt: cutoff.addingTimeInterval(2),
                                                     backendID: "test", modelID: "test", finalText: "API 100"))
        _ = try store.createSession(.init(createdAt: cutoff.addingTimeInterval(3),
                                         backendID: "test", modelID: "test", rawText: "API 10%"))

        XCTAssertEqual(try store.history(limit: 1, since: cutoff, matching: "%").map(\.id), [latest.id])
        XCTAssertEqual(try store.history(limit: 1, since: cutoff, matching: "%", offset: 1).map(\.id), [oldest.id])
        XCTAssertEqual(try store.history(since: cutoff, matching: "api").map(\.id), [unrelated.id, latest.id, oldest.id])
        XCTAssertEqual(try store.history(since: cutoff, matching: "").count, 3)
    }
}
