import Foundation
import VoiceCore

/// The Apple speech module used by a session.
public enum SpeechBackend: String, CaseIterable, Codable, Sendable {
    case appleDictation = "apple_dictation"
    case appleSpeech = "apple_speech"

    public static let defaultBackend: Self = .appleSpeech
}

public enum SpeechAssetStatus: String, Codable, Sendable, Equatable {
    case unsupported
    case supported
    case downloading
    case installed
    case unavailable
}

public struct SpeechBackendAvailability: Codable, Sendable, Equatable {
    public let backend: SpeechBackend
    public let localeIdentifier: String
    public let supported: Bool
    public let installed: Bool
    public let assetStatus: SpeechAssetStatus
    public let supportsContextualStrings: Bool
    public let reason: String?

    public init(
        backend: SpeechBackend,
        localeIdentifier: String,
        supported: Bool,
        installed: Bool,
        assetStatus: SpeechAssetStatus,
        supportsContextualStrings: Bool,
        reason: String? = nil
    ) {
        self.backend = backend
        self.localeIdentifier = localeIdentifier
        self.supported = supported
        self.installed = installed
        self.assetStatus = assetStatus
        self.supportsContextualStrings = supportsContextualStrings
        self.reason = reason
    }

    public static func recordingBackend(
        in availability: [Self], preferred: SpeechBackend, allowFallback: Bool
    ) -> Self? {
        let ready = availability.filter { $0.supported && $0.installed }
        return ready.first { $0.backend == preferred } ?? (allowFallback ? ready.first : nil)
    }
}

public struct SpeechSessionConfiguration: Sendable, Equatable {
    public static let defaultLocaleIdentifier = "ja-JP"

    public var backend: SpeechBackend
    public var localeIdentifier: String
    public var contextualStrings: [String]
    public var maximumDuration: TimeInterval

    public init(
        backend: SpeechBackend = SpeechBackend.defaultBackend,
        localeIdentifier: String = Self.defaultLocaleIdentifier,
        contextualStrings: [String] = [],
        maximumDuration: TimeInterval = 60
    ) {
        self.backend = backend
        self.localeIdentifier = localeIdentifier
        self.contextualStrings = contextualStrings
        self.maximumDuration = max(1, maximumDuration)
    }
}

public struct SpeechTranscriptSegment: Sendable, Equatable {
    public let startTime: TimeInterval
    public let endTime: TimeInterval
    public let text: String
    public let isFinal: Bool
    public let confidenceSpans: [ConfidenceSpan]

    public init(
        startTime: TimeInterval,
        endTime: TimeInterval,
        text: String,
        isFinal: Bool,
        confidenceSpans: [ConfidenceSpan] = []
    ) {
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.isFinal = isFinal
        self.confidenceSpans = confidenceSpans
    }
}

public struct SpeechTranscript: Sendable, Equatable {
    public let text: String
    public let segments: [SpeechTranscriptSegment]
    public let confidenceSpans: [ConfidenceSpan]

    public init(
        text: String,
        segments: [SpeechTranscriptSegment] = [],
        confidenceSpans: [ConfidenceSpan] = []
    ) {
        self.text = text
        self.segments = segments
        self.confidenceSpans = confidenceSpans
    }
}

extension SpeechTranscript {
    /// Trims outer whitespace while keeping confidence UTF-16 offsets aligned.
    public func trimmed() -> (text: String, confidenceSpans: [ConfidenceSpan]) {
        let scalars = text.unicodeScalars
        let whitespace = CharacterSet.whitespacesAndNewlines
        guard let first = scalars.firstIndex(where: { !whitespace.contains($0) }),
              let last = scalars.lastIndex(where: { !whitespace.contains($0) }) else {
            return ("", [])
        }
        let raw = String(scalars[first...last])
        let offset = text[..<first].utf16.count
        let limit = raw.utf16.count
        let spans = confidenceSpans.compactMap { span -> ConfidenceSpan? in
            let start = max(0, span.location - offset)
            let end = min(limit, span.location + span.length - offset)
            guard end > start else { return nil }
            return ConfidenceSpan(location: start, length: end - start, value: span.value)
        }
        return (raw, spans)
    }
}

public enum SpeechSessionError: Error, LocalizedError, Sendable, Equatable {
    case unsupportedPlatform
    case unsupportedLocale(String)
    case modelNotReady
    case invalidState(String)
    case maximumDurationExceeded
    case audioFormatUnavailable
    case bufferOverflow
    case cancelled
    case analyzerFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            return "Apple SpeechAnalyzer requires macOS 26 or later."
        case .unsupportedLocale(let locale):
            return "Speech recognition is not available for locale \(locale)."
        case .modelNotReady:
            return "The speech model is not installed."
        case .invalidState(let state):
            return "The speech session is in an invalid state: \(state)."
        case .maximumDurationExceeded:
            return "The maximum recording duration was exceeded."
        case .audioFormatUnavailable:
            return "No compatible audio format is available for the speech model."
        case .bufferOverflow:
            return "The bounded audio buffer overflowed."
        case .cancelled:
            return "The speech session was cancelled."
        case .analyzerFailed(let message):
            return message
        }
    }
}

