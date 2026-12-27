import CoreMedia
import Testing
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
