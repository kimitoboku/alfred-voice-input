import AVFAudio
import Foundation
import Speech
import Synchronization

/// The worker owns each buffer it submits to the analyzer.
struct OwnedAudio: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}

private enum CaptureFailure: Error {
    case deviceUnavailable
    case conversion
}

/// Exactly one tap producer and one worker consumer. The producer publishes a
/// slot only after copying it, and cannot reuse it until the consumer releases it.
private final class AudioRing: @unchecked Sendable {
    private let buffers: [AVAudioPCMBuffer]
    private let written = Atomic<Int>(0)
    private let read = Atomic<Int>(0)
    let overflow = Atomic<Bool>(false)
    let finished = Atomic<Bool>(false)

    init(format: AVAudioFormat, frames: AVAudioFrameCount) throws {
        buffers = try (0..<48).map { _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
                throw CaptureFailure.deviceUnavailable
            }
            return buffer
        }
    }

    func push(_ source: AVAudioPCMBuffer) {
        if overflow.load(ordering: .relaxed) || finished.load(ordering: .relaxed) { return }
        let index = written.load(ordering: .relaxed)
        guard index - read.load(ordering: .acquiring) < buffers.count else {
            overflow.store(true, ordering: .releasing)
            return
        }
        let target = buffers[index % buffers.count]
        guard source.frameLength <= target.frameCapacity else {
            overflow.store(true, ordering: .releasing)
            return
        }
        target.frameLength = source.frameLength
        guard Self.copy(source, to: target) else {
            overflow.store(true, ordering: .releasing)
            return
        }
        written.store(index + 1, ordering: .releasing)
    }

    func consume<T>(_ body: (AVAudioPCMBuffer) throws -> T) rethrows -> T? {
        let index = read.load(ordering: .relaxed)
        guard written.load(ordering: .acquiring) > index else { return nil }
        defer { read.store(index + 1, ordering: .releasing) }
        return try body(buffers[index % buffers.count])
    }

    static func copy(_ source: AVAudioPCMBuffer, to target: AVAudioPCMBuffer) -> Bool {
        let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: source.audioBufferList))
        let output = UnsafeMutableAudioBufferListPointer(target.mutableAudioBufferList)
        guard input.count == output.count else { return false }
        for index in input.indices {
            let bytes = Int(input[index].mDataByteSize)
            guard bytes <= output[index].mDataByteSize, let from = input[index].mData,
                  let to = output[index].mData else { return false }
            memcpy(to, from, bytes)
        }
        return true
    }
}

@available(macOS 26, *)
@MainActor
public final class MicrophoneSession {
    private let engine = AVAudioEngine()
    private let analyzer: AppleSpeechStreamingSession
    private var ring: AudioRing?
    private var worker: Task<Void, Error>?
    private var configObserver: NSObjectProtocol?
    private var tapping = false

    public init(configuration: SpeechSessionConfiguration, customLanguage: SFSpeechLanguageModel.Configuration? = nil) {
        analyzer = AppleSpeechStreamingSession(configuration: configuration, customLanguage: customLanguage)
    }

    public var previews: AsyncStream<String> { analyzer.previews }

    public func start(onFailure: @escaping @MainActor @Sendable () -> Void) async throws {
        let targetFormat = try await analyzer.prepare()
        try Task.checkCancellation()
        let node = engine.inputNode
        let inputFormat = node.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else { throw CaptureFailure.deviceUnavailable }
        let ring = try AudioRing(format: inputFormat, frames: 16_384)
        self.ring = ring
        try await analyzer.start()
        try Task.checkCancellation()

        let analyzer = analyzer
        worker = Task.detached(priority: .userInitiated) {
            do {
                try await Self.pump(ring, from: inputFormat, to: targetFormat, analyzer: analyzer)
            } catch {
                if !Task.isCancelled { await onFailure() }
                throw error
            }
        }
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                  object: engine, queue: .main) { _ in
            Task { @MainActor in onFailure() }
        }
        Self.installTap(on: node, format: inputFormat, ring: ring)
        tapping = true
        do {
            engine.prepare()
            try engine.start()
        } catch {
            await cancel()
            throw CaptureFailure.deviceUnavailable
        }
    }

    private nonisolated static func installTap(on node: AVAudioInputNode, format: AVAudioFormat, ring: AudioRing) {
        node.installTap(onBus: 0, bufferSize: 1_024, format: format) { buffer, _ in ring.push(buffer) }
    }

    private func stopTap() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        if tapping {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            tapping = false
        }
        ring?.finished.store(true, ordering: .releasing)
    }

    public func finish() async throws -> SpeechTranscript {
        stopTap()
        try await worker?.value
        return try await analyzer.finish()
    }

    public func cancel() async {
        stopTap()
        worker?.cancel()
        await analyzer.cancel()
        _ = await worker?.result
    }

    private nonisolated static func pump(_ ring: AudioRing, from input: AVAudioFormat, to output: AVAudioFormat,
                                         analyzer: AppleSpeechStreamingSession) async throws {
        let converter = input == output ? nil : AVAudioConverter(from: input, to: output)
        if input != output && converter == nil { throw CaptureFailure.conversion }
        let sampleRateRatio = output.sampleRate / input.sampleRate
        while !Task.isCancelled {
            guard !ring.overflow.load(ordering: .acquiring) else { throw SpeechSessionError.bufferOverflow }
            let finished = ring.finished.load(ordering: .acquiring)
            if let next = try ring.consume({ source in
                try converted(source, converter: converter, format: output, ratio: sampleRateRatio)
            }) {
                if next.buffer.frameLength > 0 {
                    do {
                        try await analyzer.append(next)
                    } catch SpeechSessionError.maximumDurationExceeded {
                        return
                    }
                }
            } else if finished {
                if let converter {
                    while true {
                        let tail = try convert(converter, format: output, capacity: 512, source: nil)
                        guard tail.buffer.frameLength > 0 else { break }
                        do {
                            try await analyzer.append(tail)
                        } catch SpeechSessionError.maximumDurationExceeded {
                            break
                        }
                    }
                }
                return
            } else {
                try await Task.sleep(for: .milliseconds(4))
            }
        }
    }

    private nonisolated static func converted(_ source: AVAudioPCMBuffer, converter: AVAudioConverter?,
                                               format: AVAudioFormat, ratio: Double) throws -> OwnedAudio {
        if let converter {
            let frames = AVAudioFrameCount(ceil(Double(source.frameLength) * ratio)) + 512
            return try convert(converter, format: format, capacity: frames, source: source)
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: source.frameLength) else {
            throw CaptureFailure.conversion
        }
        buffer.frameLength = source.frameLength
        guard AudioRing.copy(source, to: buffer) else { throw CaptureFailure.conversion }
        return OwnedAudio(buffer: buffer)
    }

    private nonisolated static func convert(_ converter: AVAudioConverter, format: AVAudioFormat,
                                             capacity: AVAudioFrameCount, source: AVAudioPCMBuffer?) throws -> OwnedAudio {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw CaptureFailure.conversion
        }
        let pending = ConversionInput(source)
        let isEndOfStream = source == nil
        var error: NSError?
        let status = converter.convert(to: buffer, error: &error) { _, status in
            if let source = pending.take() {
                status.pointee = .haveData
                return source
            }
            status.pointee = isEndOfStream ? .endOfStream : .noDataNow
            return nil
        }
        guard status != .error else { throw error ?? CaptureFailure.conversion }
        return OwnedAudio(buffer: buffer)
    }
}

/// AVAudioConverter calls its input block synchronously inside convert.
private final class ConversionInput: @unchecked Sendable {
    private var source: AVAudioPCMBuffer?
    init(_ source: AVAudioPCMBuffer?) { self.source = source }

    func take() -> AVAudioPCMBuffer? {
        defer { source = nil }
        return source
    }
}
