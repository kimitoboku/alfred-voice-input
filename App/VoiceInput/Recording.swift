import Foundation
import FoundationModels
import VoiceCore
import VoiceCorrection
import VoiceDictionary
import VoiceSpeech

@available(macOS 26, *)
extension VoiceApp {
    func begin(_ session: Session) async {
        do {
            let preferred = session.backend
            let statuses = await SpeechAssetInspector().inspect(localeIdentifier: session.localeIdentifier)
            try Task.checkCancellation()
            guard let available = SpeechBackendAvailability.recordingBackend(
                in: statuses, preferred: preferred, allowFallback: defaults.bool(forKey: "allowFallback")
            ) else {
                if statuses.first(where: { $0.backend == preferred })?.supported == false {
                    throw RPCError("UNSUPPORTED_LOCALE", L10n.text("この認識エンジンは選択中の言語に対応していません。設定で変更してください。", "This recognition engine does not support the selected language. Change it in Settings."))
                }
                throw RPCError("MODEL_NOT_READY", L10n.text("設定画面の「音声認識」で選択した言語のモデルを準備してください。", "Prepare the model for the selected language under Speech Recognition in Settings."))
            }
            session.backend = available.backend
            let appProfile = session.bundleID.flatMap { try? store?.appProfile(bundleID: $0) }
            session.profile = session.requestedProfile ?? appProfile ?? "global"
            if let profiles = try? store?.profiles(), !profiles.contains(where: { $0.name == session.profile }) {
                session.profile = "global"
            }
            session.terms = (try? store?.contextTerms(profile: session.profile, limit: 200)) ?? []
            session.dictionaryVersion = (try? store?.currentRevision()) ?? 0

            let phrases = useContextualStrings ? session.terms.prefix(40).map(\.canonical) : []
            let configuration = SpeechSessionConfiguration(backend: session.backend, localeIdentifier: available.localeIdentifier, contextualStrings: phrases)
            let snapshot = CustomLexicon.Snapshot(profile: session.profile, revision: session.dictionaryVersion,
                                                  localeIdentifier: available.localeIdentifier, terms: session.terms)
            let allowCustom = session.backend == .appleDictation && defaults.bool(forKey: "customLanguage")
            let custom = allowCustom ? lexicon?.ready(snapshot) : nil
            if allowCustom, custom == nil { lexicon?.schedule(snapshot) }
            let onFailure: @MainActor @Sendable () -> Void = { [weak self, weak session] in
                guard let self, let session, self.active === session, session.state == .recording else { return }
                self.failCapture(session)
            }
            let capture = MicrophoneSession(configuration: configuration, customLanguage: custom)
            session.capture = capture
            do {
                try await capture.start(onFailure: onFailure)
                if custom != nil { session.lexiconID = snapshot.key }
            } catch where custom != nil && !Task.isCancelled {
                await capture.cancel()
                try Task.checkCancellation()
                let fallback = MicrophoneSession(configuration: configuration)
                session.capture = fallback
                try await fallback.start(onFailure: onFailure)
            }
            try Task.checkCancellation()
            session.timer?.cancel()
            session.started = clock.now
            session.state = .recording
            let allowModel = !memoryPressure && allows("foundationModels", for: session.bundleID)
            session.modelSession = corrector.makeModelSession(allowed: allowModel && useDictionaryCorrection && useFoundationModels,
                                                              localeIdentifier: available.localeIdentifier)
            let prompt = TranscriptRefinement.prompt(for: session.profile, overrides: correctionPrompts)
            session.refinementSession = corrector.makeRefinementSession(allowed: allowModel && useTranscriptRefinement,
                                                                        prompt: prompt, localeIdentifier: available.localeIdentifier)
            refreshMenu()
            if session.stopRequested {
                _ = try stop(session)
            } else {
                session.timer = Task {
                    do {
                        try await Task.sleep(for: .seconds(60))
                        if active === session, session.state == .recording { _ = try stop(session) }
                    } catch {}
                }
            }
        } catch {
            await session.capture?.cancel()
            guard session.state != .cancelling else { return }
            session.error = recordingError(error)
            complete(session, state: .error)
        }
    }

    func failCapture(_ session: Session) {
        session.timer?.cancel()
        session.state = .transcribing
        session.work = Task {
            await session.capture?.cancel()
            guard session.state != .cancelling else { return }
            session.error = RPCError("AUDIO_DEVICE_ERROR", L10n.text("マイク入力が中断されたか音声バッファが溢れました。", "Microphone input was interrupted or the audio buffer overflowed."))
            complete(session, state: .error)
        }
        refreshMenu()
    }

    func finish(_ session: Session) async {
        guard let capture = session.capture else {
            session.error = RPCError("AUDIO_DEVICE_ERROR", L10n.text("録音を開始できませんでした。", "Could not start recording."))
            complete(session, state: .error)
            return
        }
        session.timer = Task {
            do {
                try await Task.sleep(for: .seconds(18))
                if active === session, session.state == .transcribing {
                    session.error = RPCError("TIMEOUT", L10n.text("音声認識の確定に時間がかかりすぎています。", "Finalizing speech recognition is taking too long."))
                    await capture.cancel()
                }
            } catch {}
        }
        do {
            let recognition = try await capture.finish()
            session.timer?.cancel()
            try Task.checkCancellation()
            if let error = session.error { throw error }
            let trimmed = recognition.trimmed()
            let raw = trimmed.text
            guard !raw.isEmpty else { throw RPCError("NO_SPEECH", L10n.text("発話を認識できませんでした。", "Could not recognize any speech.")) }
            session.state = .correcting
            refreshMenu()
            let correction = await corrector.correct(raw, terms: useDictionaryCorrection ? session.terms : [],
                                                      profile: session.profile,
                                                      confidenceSpans: trimmed.confidenceSpans,
                                                      session: session.modelSession)
            try Task.checkCancellation()
            let refined = await corrector.refine(correction.text, session: session.refinementSession)
            try Task.checkCancellation()
            let finalText = refined ?? correction.text
            session.foundationModelRefined = finalText != correction.text
            session.transcript = finalText
            if retainHistory, allows("history", for: session.bundleID), let store {
                pruneHistory()
                let osBuild = ProcessInfo.processInfo.operatingSystemVersionString
                let duration = session.started.map { $0.duration(to: session.stopped ?? clock.now) } ?? .zero
                let audioMilliseconds = Int(Double(duration.components.seconds) * 1_000
                                            + Double(duration.components.attoseconds) / 1e15)
                let edits = try? JSONEncoder().encode(correction.edits)
                let timing = session.stopped.map { $0.duration(to: clock.now) } ?? .zero
                let timingMilliseconds = Double(timing.components.seconds) * 1_000 + Double(timing.components.attoseconds) / 1e15
                let timings = try? JSONEncoder().encode(["stop_to_ready_ms": timingMilliseconds])
                do {
                    try store.createSession(.init(id: session.id.uuidString, createdAt: session.created,
                                                  bundleID: session.bundleID, backendID: session.backend.rawValue,
                                                  modelID: "\(session.backend.rawValue) · \(session.localeIdentifier) · \(osBuild)", osBuild: osBuild,
                                                  compiledLexiconID: session.lexiconID, dictionaryVersion: session.dictionaryVersion,
                                                  audioMilliseconds: audioMilliseconds, rawText: raw, finalText: finalText,
                                                  editsJSON: edits.map { String(decoding: $0, as: UTF8.self) },
                                                  timingsJSON: timings.map { String(decoding: $0, as: UTF8.self) }))
                    notifyHistoryChanged()
                } catch {
                    session.error = RPCError("STORAGE_ERROR", L10n.text("履歴を保存できませんでした。認識結果は取得できます。", "Could not save the history. The transcription is still available."))
                }
            }
            complete(session, state: .ready)
        } catch {
            await capture.cancel()
            guard session.state != .cancelling else { return }
            if session.error == nil { session.error = recordingError(error) }
            complete(session, state: .error)
        }
    }

    func makeLexiconSnapshot(profile: String) -> CustomLexicon.Snapshot? {
        guard let store, let revision = try? store.currentRevision(),
              let terms = try? store.contextTerms(profile: profile, limit: 200) else { return nil }
        return .init(profile: profile, revision: revision, localeIdentifier: recognitionLocale, terms: terms)
    }

    func scheduleLexicon() {
        guard defaults.bool(forKey: "customLanguage"), backend == .appleDictation,
              let snapshot = makeLexiconSnapshot(profile: manualProfile ?? "global") else { return }
        lexicon?.schedule(snapshot)
    }

    private func recordingError(_ error: Error) -> RPCError {
        if let error = error as? RPCError { return error }
        if let error = error as? SpeechSessionError {
            switch error {
            case .modelNotReady: return RPCError("MODEL_NOT_READY", L10n.text("設定画面の「音声認識」で選択した言語のモデルを準備してください。", "Prepare the model for the selected language under Speech Recognition in Settings."))
            case .bufferOverflow, .audioFormatUnavailable:
                return RPCError("AUDIO_DEVICE_ERROR", L10n.text("音声形式またはバッファに問題が発生しました。", "There was a problem with the audio format or buffer."))
            default: return RPCError("MODEL_ERROR", L10n.text("音声認識を完了できませんでした。", "Could not complete speech recognition."))
            }
        }
        if error is CancellationError { return RPCError("CANCELLED", L10n.text("録音をキャンセルしました。", "Recording was cancelled.")) }
        return RPCError("AUDIO_DEVICE_ERROR", L10n.text("マイクを開けませんでした。", "Could not open the microphone."))
    }
}
