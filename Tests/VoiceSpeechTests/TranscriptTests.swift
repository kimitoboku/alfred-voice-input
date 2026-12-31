import CoreMedia
import Foundation
import Speech
import Testing
import VoiceCore
@testable import VoiceSpeech

@Test func picksPreparedModelForRequestedLocaleAndHonorsFallbackSetting() {
    let speech = SpeechBackendAvailability(backend: .appleSpeech, localeIdentifier: "en_US",
                                          supported: true, installed: false, assetStatus: .supported,
                                          supportsContextualStrings: false)
    let dictation = SpeechBackendAvailability(backend: .appleDictation, localeIdentifier: "en_US",
                                             supported: true, installed: true, assetStatus: .installed,
                                             supportsContextualStrings: true)
    let models = [speech, dictation]
    #expect(SpeechBackendAvailability.recordingBackend(in: models, preferred: .appleSpeech, allowFallback: false) == nil)
    #expect(SpeechBackendAvailability.recordingBackend(in: models, preferred: .appleSpeech, allowFallback: true) == dictation)
    #expect(SpeechBackendAvailability.recordingBackend(in: models, preferred: .appleDictation, allowFallback: false) == dictation)
}

@Test func suppliesContextualStringsToSpeechBackends() {
    guard #available(macOS 26.0, *) else { return }
    for backend in SpeechBackend.allCases {
        let configuration = SpeechSessionConfiguration(
            backend: backend,
            localeIdentifier: "ja-JP",
            contextualStrings: ["Envoy", "Ceph"]
        )
        let context = AppleSpeechStreamingSession.makeAnalysisContext(for: configuration)
        #expect(context.contextualStrings[.general] == ["Envoy", "Ceph"])
    }
    let empty = AppleSpeechStreamingSession.makeAnalysisContext(
        for: SpeechSessionConfiguration(contextualStrings: [])
    )
    #expect(empty.contextualStrings[.general] == nil)
}

@Test func assemblesConfidenceSpansAcrossFinalSegments() {
    var assembler = TranscriptAssembler()
    let first = CMTimeRange(start: CMTime(value: 0, timescale: 1), duration: CMTime(value: 1, timescale: 1))
    let second = CMTimeRange(start: CMTime(value: 1, timescale: 1), duration: CMTime(value: 1, timescale: 1))
    assembler.ingest(
        range: first,
        text: "エンボイ",
        isFinal: true,
        confidenceSpans: [.init(location: 0, length: 4, value: 0.5)]
    )
    assembler.ingest(
        range: second,
        text: "です",
        isFinal: true,
        confidenceSpans: [.init(location: 0, length: 2, value: 0.25)]
    )
    let transcript = assembler.transcript()
    #expect(transcript.text == "エンボイです")
    #expect(transcript.confidenceSpans == [
        ConfidenceSpan(location: 0, length: 4, value: 0.5),
        ConfidenceSpan(location: 4, length: 2, value: 0.25),
    ])
}

@Test func trimsConfidenceSpansWithTranscript() {
    let transcript = SpeechTranscript(
        text: " エンボイ\n",
        confidenceSpans: [.init(location: 1, length: 4, value: 0.75)]
    )
    let trimmed = transcript.trimmed()
    #expect(trimmed.text == "エンボイ")
    #expect(trimmed.confidenceSpans == [ConfidenceSpan(location: 0, length: 4, value: 0.75)])
}

@Test func extractsTranscriptionConfidenceFromAttributedText() {
    guard #available(macOS 26.0, *) else { return }
    var text = AttributedString("エンボイ")
    text.transcriptionConfidence = 0.5
    var suffix = AttributedString("です")
    suffix.transcriptionConfidence = 0.25
    text.append(suffix)
    #expect(AppleSpeechStreamingSession.confidenceSpans(in: text) == [
        ConfidenceSpan(location: 0, length: 4, value: 0.5),
        ConfidenceSpan(location: 4, length: 2, value: 0.25),
    ])
}

@Test func revisesPartialResultsAndReturnsFinalTextOnly() {
    var assembler = TranscriptAssembler()
    let first = CMTimeRange(start: CMTime(value: 0, timescale: 1), duration: CMTime(value: 1, timescale: 1))
    let second = CMTimeRange(start: CMTime(value: 1, timescale: 1), duration: CMTime(value: 1, timescale: 1))
    assembler.ingest(range: first, text: "エン", isFinal: false)
    assembler.ingest(range: first, text: "エンボイ", isFinal: false)
    #expect(assembler.transcript().text.isEmpty)
    assembler.ingest(range: first, text: "Envoy", isFinal: true)
    assembler.ingest(range: first, text: "Envoy", isFinal: true)
    assembler.ingest(range: second, text: "です", isFinal: false)
    assembler.ingest(range: second, text: "", isFinal: false)
    #expect(assembler.transcript().text == "Envoy")
    assembler.ingest(range: second, text: "です。", isFinal: true)
    #expect(assembler.transcript().text == "Envoyです。")
}

@Test func resolvesRecordingDurationPresets() {
    let cases: [(Int?, Int)] = [
        (nil, 60), (0, 60), (-30, 60), (45, 60), (301, 60),
        (30, 30), (60, 60), (120, 120), (180, 180), (300, 300),
    ]
    for (stored, expected) in cases {
        #expect(RecordingDuration.resolvedSeconds(stored) == expected)
    }
    #expect(RecordingDuration.presets == [30, 60, 120, 180, 300])
    #expect(SpeechSessionConfiguration().maximumDuration == TimeInterval(RecordingDuration.defaultSeconds))
}

@Test func groupsLocalesByLanguageAndDisambiguatesRegions() {
    let english = LocaleGrouping.group(["en-US", "en-GB"])
    #expect(english.map(\.key) == ["en"])
    #expect(Set(english[0].identifiers) == ["en-US", "en-GB"])
    let englishExpected = english[0].identifiers.sorted {
        let lhs = LocaleGrouping.regionLabel(for: $0)
        let rhs = LocaleGrouping.regionLabel(for: $1)
        return lhs == rhs ? $0 < $1 : lhs < rhs
    }
    #expect(english[0].identifiers == englishExpected)

    let japanese = LocaleGrouping.group(["ja-JP"])
    #expect(japanese == [LocaleGroup(key: "ja", identifiers: ["ja-JP"])])

    let chinese = LocaleGrouping.group(["zh-Hant-TW", "zh-Hans-CN"])
    #expect(chinese.map(\.key) == ["zh"])
    #expect(Set(chinese[0].identifiers) == ["zh-Hant-TW", "zh-Hans-CN"])
    #expect(LocaleGrouping.regionLabel(for: "zh-Hant-TW") != LocaleGrouping.regionLabel(for: "zh-Hans-CN"))

    let duplicates = LocaleGrouping.group(["en-US", "en-US", "en-GB"])
    #expect(duplicates == english)

    let available = ["en-US"]
    let combined = LocaleGrouping.group(available + ["en_US"])
    #expect(combined.map(\.key) == ["en"])
    #expect(Set(combined[0].identifiers) == ["en-US", "en_US"])
    let labels = combined[0].identifiers.map {
        LocaleGrouping.regionLabel(for: $0, allIdentifiers: combined[0].identifiers)
    }
    #expect(labels.allSatisfy { $0.contains("en-") || $0.contains("en_") })
    #expect(Set(labels).count == 2)
    #expect(LocaleGrouping.languageLabel(for: "en") != "xx")
}

@Test func previewTextReplacesPartialsRetractsEmptyAndIncludesVolatile() {
    var assembler = TranscriptAssembler()
    let first = CMTimeRange(start: CMTime(value: 0, timescale: 1), duration: CMTime(value: 1, timescale: 1))
    let second = CMTimeRange(start: CMTime(value: 1, timescale: 1), duration: CMTime(value: 1, timescale: 1))

    assembler.ingest(range: first, text: "エン", isFinal: false)
    #expect(assembler.previewText() == "エン")
    #expect(assembler.transcript().text.isEmpty)

    assembler.ingest(range: first, text: "エンボイ", isFinal: false)
    #expect(assembler.previewText() == "エンボイ")
    #expect(assembler.transcript().text.isEmpty)

    assembler.ingest(range: first, text: "", isFinal: false)
    #expect(assembler.previewText().isEmpty)
    #expect(assembler.transcript().text.isEmpty)

    assembler.ingest(range: first, text: "Envoy", isFinal: true)
    #expect(assembler.previewText() == "Envoy")
    #expect(assembler.transcript().text == "Envoy")

    assembler.ingest(range: second, text: "で", isFinal: false)
    #expect(assembler.previewText() == "Envoyで")
    #expect(assembler.transcript().text == "Envoy")

    assembler.ingest(range: second, text: "です", isFinal: false)
    #expect(assembler.previewText() == "Envoyです")
    #expect(assembler.transcript().text == "Envoy")

    assembler.ingest(range: second, text: "です。", isFinal: true)
    #expect(assembler.previewText() == "Envoyです。")
    #expect(assembler.transcript().text == "Envoyです。")
}
