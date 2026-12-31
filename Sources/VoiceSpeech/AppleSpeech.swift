import AVFAudio
import CoreMedia
import Foundation
import Speech
import VoiceCore

@available(macOS 26.0, *)
public struct SpeechAssetInspector: Sendable {
    private struct Model: Sendable {
        let locale: Locale
        let module: any SpeechModule
    }

    public init() {}

    public func supportedLocaleIdentifiers() async -> [String] {
        async let dictation = DictationTranscriber.supportedLocales
        let speech = SpeechTranscriber.isAvailable ? await SpeechTranscriber.supportedLocales : []
        let locales = await dictation + speech
        return Set(locales.map { $0.identifier(.bcp47) }).sorted()
    }

    public func inspect(localeIdentifier: String) async -> [SpeechBackendAvailability] {
        let requested = Locale(identifier: localeIdentifier)
        async let dictation = inspect(backend: .appleDictation, requested: requested)
        async let speech = inspect(backend: .appleSpeech, requested: requested)
        return await [dictation, speech]
    }

    private func inspect(backend: SpeechBackend, requested: Locale) async -> SpeechBackendAvailability {
        let model = await model(for: backend, requested: requested)
        let status = await assetStatus(model?.module)
        return .init(backend: backend, localeIdentifier: model?.locale.identifier ?? requested.identifier,
                     supported: status != .unsupported, installed: status == .installed,
                     assetStatus: status, supportsContextualStrings: backend == .appleDictation)
    }

    /// Explicitly asks macOS to install the selected locale's assets. This is
    /// intentionally separate from `inspect` and from starting a recording.
    public func install(localeIdentifier: String, backend: SpeechBackend) async throws {
        guard let model = await model(for: backend, requested: Locale(identifier: localeIdentifier)) else {
            throw SpeechSessionError.unsupportedLocale(localeIdentifier)
        }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [model.module]) {
            try await request.downloadAndInstall()
        }
    }

    private func model(for backend: SpeechBackend, requested: Locale) async -> Model? {
        switch backend {
        case .appleDictation:
            guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: requested) else {
                return nil
            }
            return Model(locale: locale, module: DictationTranscriber(locale: locale, preset: .progressiveShortDictation))
        case .appleSpeech:
            guard SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
                return nil
            }
            return Model(locale: locale, module: SpeechTranscriber(locale: locale, preset: .progressiveTranscription))
        }
    }

    private func assetStatus(_ module: (any SpeechModule)?) async -> SpeechAssetStatus {
        guard let module else { return .unsupported }
        return mapStatus(await AssetInventory.status(forModules: [module]))
    }

    private func mapStatus(_ status: AssetInventory.Status) -> SpeechAssetStatus {
        switch status {
        case .unsupported: return .unsupported
        case .supported: return .supported
        case .downloading: return .downloading
        case .installed: return .installed
        @unknown default: return .unavailable
        }
    }
}

@available(macOS 26.0, *)
public actor AppleSpeechStreamingSession {
    private enum State: Sendable {
        case idle
        case prepared
        case recording
        case finishing
        case finished
        case cancelled
    }

    private let configuration: SpeechSessionConfiguration
    private let inputStream: AsyncStream<AnalyzerInput>
    private let inputContinuation: AsyncStream<AnalyzerInput>.Continuation
    private var analyzer: SpeechAnalyzer?
    private let module: any SpeechModule
    private let dictation: DictationTranscriber?
    private let speechTranscriber: SpeechTranscriber?
    private var state: State = .idle
    private var audioFormat: AVAudioFormat?
    private var audioSeconds: TimeInterval = 0
    private var assembler = TranscriptAssembler()
    private var analyzerError: Error?
    private let analysisContext: AnalysisContext
    private var resultTask: Task<Void, Never>?
    private nonisolated let previewStream: AsyncStream<String>
    private let previewContinuation: AsyncStream<String>.Continuation
    private var lastPreview: String?

    public init(configuration: SpeechSessionConfiguration = .init(), customLanguage: SFSpeechLanguageModel.Configuration? = nil) {
        self.configuration = configuration
        let locale = Locale(identifier: configuration.localeIdentifier)
        let context = Self.makeAnalysisContext(for: configuration)
        if configuration.backend == .appleDictation {
            var preset = DictationTranscriber.Preset.progressiveShortDictation
            preset.attributeOptions.insert(.transcriptionConfidence)
            if let customLanguage { preset.contentHints.insert(.customizedLanguage(modelConfiguration: customLanguage)) }
            let transcriber = DictationTranscriber(
                locale: locale,
                contentHints: preset.contentHints,
                transcriptionOptions: preset.transcriptionOptions,
                reportingOptions: preset.reportingOptions,
                attributeOptions: preset.attributeOptions
            )
            dictation = transcriber
            speechTranscriber = nil
            module = transcriber
        } else {
            var preset = SpeechTranscriber.Preset.progressiveTranscription
            preset.attributeOptions.insert(.transcriptionConfidence)
            let transcriber = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: preset.transcriptionOptions,
                reportingOptions: preset.reportingOptions,
                attributeOptions: preset.attributeOptions
            )
            dictation = nil
            speechTranscriber = transcriber
            module = transcriber
        }
        analysisContext = context

        let pair = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(128))
        inputStream = pair.stream
        inputContinuation = pair.continuation

        let previewPair = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        previewStream = previewPair.stream
        previewContinuation = previewPair.continuation
    }

    public nonisolated var previews: AsyncStream<String> { previewStream }

    /// Supplies dictionary hints to the analyzer for both backends. Apple
    /// documents `contextualStrings` for DictationTranscriber; whether
    /// SpeechTranscriber honors them is OS-defined, so hints are best-effort.
    nonisolated static func makeAnalysisContext(for configuration: SpeechSessionConfiguration) -> AnalysisContext {
        let context = AnalysisContext()
        if !configuration.contextualStrings.isEmpty {
            context.contextualStrings[.general] = Array(configuration.contextualStrings.prefix(100))
        }
        return context
    }

    nonisolated static func confidenceSpans(in text: AttributedString) -> [ConfidenceSpan] {
        var spans: [ConfidenceSpan] = []
        var offset = 0
        for run in text.runs {
            let length = String(text[run.range].characters).utf16.count
            if length > 0, let confidence = run.transcriptionConfidence {
                spans.append(ConfidenceSpan(location: offset, length: length, value: confidence))
            }
            offset += length
        }
        return spans
    }

    public var backend: SpeechBackend { configuration.backend }
    public var localeIdentifier: String { configuration.localeIdentifier }
    public var selectedAudioFormat: AVAudioFormat? { audioFormat }

    /// Checks model readiness and prepares the analyzer. The call does not
    /// start microphone capture or download an asset.
    @discardableResult
    public func prepare() async throws -> AVAudioFormat {
        guard state == .idle else {
            if let audioFormat, state == .prepared { return audioFormat }
            throw SpeechSessionError.invalidState(String(describing: state))
        }

        let status = await AssetInventory.status(forModules: [module])
        guard status == .installed else { throw SpeechSessionError.modelNotReady }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw SpeechSessionError.audioFormatUnavailable
        }
        try Task.checkCancellation()
        let created = SpeechAnalyzer(modules: [module])
        analyzer = created
        try await created.setContext(analysisContext)
        try await created.prepareToAnalyze(in: format)
        try Task.checkCancellation()
        guard state == .idle else { throw SpeechSessionError.cancelled }
        audioFormat = format
        state = .prepared
        return format
    }

    public func start() async throws {
        if state == .idle { _ = try await prepare() }
        guard state == .prepared else {
            throw SpeechSessionError.invalidState(String(describing: state))
        }
        state = .recording
        startResultTask()

        guard let analyzer else { throw SpeechSessionError.invalidState("analyzer not prepared") }
        try await analyzer.start(inputSequence: inputStream)
    }

    /// Enqueues an owned PCM buffer. The caller must provide the format from
    /// `selectedAudioFormat` or a format accepted by the analyzer.
    func append(_ chunk: OwnedAudio) throws {
        let buffer = chunk.buffer
        if let analyzerError { throw SpeechSessionError.analyzerFailed(String(describing: analyzerError)) }
        guard state == .recording else {
            throw SpeechSessionError.invalidState(String(describing: state))
        }
        let sampleRate = buffer.format.sampleRate
        guard sampleRate > 0 else { throw SpeechSessionError.audioFormatUnavailable }
        audioSeconds += TimeInterval(buffer.frameLength) / sampleRate
        guard audioSeconds <= configuration.maximumDuration else {
            inputContinuation.finish()
            state = .finishing
            throw SpeechSessionError.maximumDurationExceeded
        }
        switch inputContinuation.yield(AnalyzerInput(buffer: buffer)) {
        case .enqueued:
            return
        case .dropped:
            state = .finishing
            inputContinuation.finish()
            throw SpeechSessionError.bufferOverflow
        case .terminated:
            throw SpeechSessionError.cancelled
        @unknown default:
            state = .finishing
            throw SpeechSessionError.bufferOverflow
        }
    }

    public func finish() async throws -> SpeechTranscript {
        guard state == .recording || state == .finishing else {
            if state == .finished {
                previewContinuation.finish()
                return assembler.transcript()
            }
            throw SpeechSessionError.invalidState(String(describing: state))
        }
        if audioSeconds == 0 {
            await cancel()
            return SpeechTranscript(text: "")
        }
        state = .finishing
        inputContinuation.finish()
        do {
            guard let analyzer else {
                throw SpeechSessionError.invalidState("analyzer not prepared")
            }
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            analyzerError = error
        }
        if let resultTask { await resultTask.value }
        state = .finished
        previewContinuation.finish()
        if let analyzerError {
            throw SpeechSessionError.analyzerFailed(String(describing: analyzerError))
        }
        return assembler.transcript()
    }

    public func cancel() async {
        previewContinuation.finish()
        guard state != .cancelled, state != .finished else { return }
        state = .cancelled
        inputContinuation.finish()
        await analyzer?.cancelAndFinishNow()
        resultTask?.cancel()
    }

    private func startResultTask() {
        if let dictation {
            let session = self
            resultTask = Task { [weak session, dictation] in
                do {
                    for try await result in dictation.results {
                        await session?.consume(result)
                    }
                } catch {
                    await session?.recordAnalyzerError(error)
                }
            }
        } else if let speechTranscriber {
            let session = self
            resultTask = Task { [weak session, speechTranscriber] in
                do {
                    for try await result in speechTranscriber.results {
                        await session?.consume(result)
                    }
                } catch {
                    await session?.recordAnalyzerError(error)
                }
            }
        }
    }

    private func consume(_ result: DictationTranscriber.Result) {
        assembler.ingest(
            range: result.range,
            text: String(result.text.characters),
            isFinal: result.isFinal,
            confidenceSpans: Self.confidenceSpans(in: result.text)
        )
        publishPreview()
    }

    private func consume(_ result: SpeechTranscriber.Result) {
        assembler.ingest(
            range: result.range,
            text: String(result.text.characters),
            isFinal: result.isFinal,
            confidenceSpans: Self.confidenceSpans(in: result.text)
        )
        publishPreview()
    }

    private func publishPreview() {
        let preview = assembler.previewText()
        guard preview != lastPreview else { return }
        lastPreview = preview
        previewContinuation.yield(preview)
    }

    private func recordAnalyzerError(_ error: Error) {
        if analyzerError == nil { analyzerError = error }
    }
}

struct TranscriptAssembler: Sendable {
    private var segments: [SpeechTranscriptSegment] = []
    mutating func ingest(
        range: CMTimeRange,
        text: String,
        isFinal: Bool,
        confidenceSpans: [ConfidenceSpan] = []
    ) {
        let start = range.start.seconds
        let duration = range.duration.seconds
        let validStart = start.isFinite ? max(0, start) : 0
        let validEnd = duration.isFinite ? max(validStart, validStart + duration) : validStart

        // An empty volatile result retracts the current volatile range.
        if text.isEmpty {
            segments.removeAll { Self.overlaps($0, start: validStart, end: validEnd, includeZeroLength: true) && !$0.isFinal }
            return
        }

        // A final result replaces both stale volatile text and a repeated final
        // result for this time range. Volatile results only replace volatile
        // text, preserving already finalized preceding words.
        segments.removeAll {
            Self.overlaps($0, start: validStart, end: validEnd, includeZeroLength: !isFinal)
                && (isFinal || !$0.isFinal)
        }
        segments.append(SpeechTranscriptSegment(
            startTime: validStart,
            endTime: validEnd,
            text: text,
            isFinal: isFinal,
            confidenceSpans: confidenceSpans
        ))
        segments.sort { lhs, rhs in
            if lhs.startTime == rhs.startTime { return lhs.endTime < rhs.endTime }
            return lhs.startTime < rhs.startTime
        }
    }

    func previewText() -> String {
        segments
            .sorted { lhs, rhs in
                if lhs.startTime == rhs.startTime { return lhs.endTime < rhs.endTime }
                return lhs.startTime < rhs.startTime
            }
            .map(\.text)
            .joined()
    }

    func transcript() -> SpeechTranscript {
        let finalized = segments.filter(\.isFinal)
        var offset = 0
        var spans: [ConfidenceSpan] = []
        for segment in finalized {
            for span in segment.confidenceSpans {
                spans.append(ConfidenceSpan(
                    location: offset + span.location,
                    length: span.length,
                    value: span.value
                ))
            }
            offset += segment.text.utf16.count
        }
        return SpeechTranscript(
            text: finalized.map(\.text).joined(),
            segments: finalized,
            confidenceSpans: spans
        )
    }

    private static func overlaps(_ segment: SpeechTranscriptSegment, start: TimeInterval, end: TimeInterval, includeZeroLength: Bool) -> Bool {
        if includeZeroLength && start == end {
            return segment.startTime <= start && segment.endTime >= start
        }
        return segment.startTime < end && start < segment.endTime
    }
}


