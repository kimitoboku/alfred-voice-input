import AppKit
import AVFoundation
import ApplicationServices
import Foundation
import FoundationModels
import ServiceManagement
import VoiceCore
import VoiceIPC
import VoiceSpeech
import VoiceDictionary

@available(macOS 26, *)
@MainActor
final class VoiceApp: NSObject, NSApplicationDelegate {
    var store: DictionaryStore?
    let shortcutMonitor = ShortcutMonitor()
    var settingsWindow: NSWindow?
    var dictionaryWindow: NSWindow?
    var historyWindow: NSWindow?
    var currentDialog: VoiceDialog?
    var recordingPanel: RecordingPanel?
    var variantFormController: DictionaryVariantFormController?
    var microphonePermissionTask: Task<Void, Never>?
    private var closeWindowMonitor: Any?
    var lexicon: CustomLexicon?
    let defaults = UserDefaults.standard
    let memoryMonitor = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
    var memoryPressure = false
    var historyMaintenance: Task<Void, Never>?
    var useContextualStrings: Bool { defaults.object(forKey: "contextualStrings") as? Bool ?? true }
    var useDictionaryCorrection: Bool { defaults.object(forKey: "dictionaryCorrection") as? Bool ?? true }
    let corrector = TranscriptCorrector()
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var setupInProgress = false
    var manualProfile: String? { defaults.string(forKey: "profile") }
    var backend: SpeechBackend {
        SpeechBackend(rawValue: defaults.string(forKey: "backend") ?? "") ?? SpeechBackend.defaultBackend
    }
    var recognitionLocale: String {
        defaults.string(forKey: "recognitionLocale") ?? SpeechSessionConfiguration.defaultLocaleIdentifier
    }
    var retainHistory: Bool { defaults.object(forKey: "retainHistory") as? Bool ?? true }
    var autoPaste: Bool { defaults.object(forKey: "autoPaste") as? Bool ?? true }
    var useFoundationModels: Bool { defaults.bool(forKey: "foundationModels") }
    var useTranscriptRefinement: Bool { defaults.bool(forKey: "foundationModelPostprocessing") }
    var autoLearnCorrections: Bool { defaults.bool(forKey: "autoLearnCorrections") }
    var recordingDurationSeconds: Int {
        RecordingDuration.resolvedSeconds(defaults.object(forKey: "recordingDurationSeconds") as? Int)
    }
    var translationTargetLanguage: String? {
        guard let value = defaults.string(forKey: "translationTargetLanguage"), ["ja", "en"].contains(value) else { return nil }
        return value
    }
    var learnedStyleByProfile: [String: String] {
        get { defaults.dictionary(forKey: "learnedStyleByProfile") as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: "learnedStyleByProfile") }
    }
    var correctionPrompts: [String: String] {
        get { defaults.dictionary(forKey: "foundationModelCorrectionPrompts") as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: "foundationModelCorrectionPrompts") }
    }

    func allows(_ key: String, for bundleID: String?) -> Bool {
        guard let bundleID else { return true }
        let policies = defaults.dictionary(forKey: "appPolicies") as? [String: [String]] ?? [:]
        return !(policies[bundleID.lowercased()]?.contains(key) ?? false)
    }

    enum State: String {
        case initializing, recording, transcribing, correcting, cancelling, ready, cancelled, error

        var label: String {
            switch self {
            case .initializing: L10n.text("録音準備中", "Preparing recording")
            case .recording: L10n.text("録音中", "Recording")
            case .transcribing: L10n.text("文字起こし中", "Transcribing")
            case .correcting: L10n.text("補正中", "Correcting")
            case .cancelling: L10n.text("キャンセル中", "Cancelling")
            case .ready: L10n.text("結果を取得できます", "Result ready")
            case .cancelled: L10n.text("キャンセル済み", "Cancelled")
            case .error: L10n.text("エラー", "Error")
            }
        }
    }

    @MainActor
    final class Session {
        let id = UUID()
        let created = Date()
        let target: InputTarget?
        let bundleID: String?
        let requestedProfile: String?
        let localeIdentifier: String
        let mode: RecordingMode
        let maximumDuration: Int
        let translationTarget: String?
        var state: State = .initializing
        var stopRequested = false
        var focusChanged = false
        var delivered = false
        var deliverOnReady = false
        var started: ContinuousClock.Instant?
        var timer: Task<Void, Never>?
        var work: Task<Void, Never>?
        var transcript: String?
        var error: RPCError?
        var capture: MicrophoneSession?
        var backend: SpeechBackend
        var profile = "global"
        var terms: [DictionaryStore.Term] = []
        var lexiconID: String?
        var dictionaryVersion = 0
        var modelSession: LanguageModelSession?
        var refinementSession: LanguageModelSession?
        var foundationModelRefined = false
        var stopped: ContinuousClock.Instant?
        var selection: SelectionSnapshot?
        var previewTask: Task<Void, Never>?

        init(target: InputTarget?, bundleID: String?, profile: String?, backend: SpeechBackend, localeIdentifier: String,
             mode: RecordingMode = .dictation, maximumDuration: Int = RecordingDuration.defaultSeconds,
             translationTarget: String? = nil, selection: SelectionSnapshot? = nil) {
            self.target = target
            self.bundleID = target?.bundleID ?? bundleID
            self.requestedProfile = profile
            self.backend = backend
            self.localeIdentifier = localeIdentifier
            self.mode = mode
            self.maximumDuration = maximumDuration
            self.translationTarget = translationTarget
            self.selection = selection
        }

        func reply(action: String? = nil, includeText: Bool = false) -> JSON {
            var result: [String: JSON] = [
                "session_id": .string(id.uuidString),
                "state": .string(state.rawValue),
                "label": .string(state.label),
                "backend": .string(backend.rawValue),
                "locale_identifier": .string(localeIdentifier),
                "mode": .string(mode.rawValue),
            ]
            if let action { result["action"] = .string(action) }
            if let error { result["error"] = try? JSON(encoding: error) }
            if includeText, let transcript {
                result["text"] = .string(transcript)
                result["profile"] = .string(profile)
                result["foundation_model_refined"] = .bool(foundationModelRefined)
            }
            return .object(result)
        }
    }

    var active: Session?
    var recent: [Session] = []
    var lastFailure: RPCError?
    var lastDeliveryNote: String?
    let clock = ContinuousClock()

    struct CachedRequest {
        let request: Request
        let response: Task<Response, Never>
    }
    var requests: [UUID: CachedRequest] = [:]
    var requestOrder: [UUID] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        umask(0o077)
        do {
            let dataDirectory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                           appropriateFor: nil, create: true)
                .appendingPathComponent("VoiceInput", isDirectory: true)
            try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let values = try dataDirectory.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values.isSymbolicLink != true, values.isDirectory == true else {
                throw RPCError("PERMISSION_DENIED", L10n.text("データディレクトリを開けません。", "Could not open the data directory."))
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dataDirectory.path)
            let databaseURL = dataDirectory.appendingPathComponent("dictionary.sqlite3")
            try prepareDatabaseFile(databaseURL)
            store = try DictionaryStore(path: databaseURL)
            lexicon = CustomLexicon(directory: dataDirectory.appendingPathComponent("lexicons", isDirectory: true))
            try Socket.serve { [weak self] request in
                guard let self else { return Response(id: request.request_id, error: RPCError("NOT_READY", L10n.text("起動中です。", "Starting up."))) }
                return await self.handle(request)
            }
            pruneHistory()
            scheduleLexicon()
        } catch {
            Task {
                await presentError(error)
                NSApp.terminate(nil)
            }
            return
        }

        memoryMonitor.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.memoryPressure = !self.memoryMonitor.data.intersection([.warning, .critical]).isEmpty
                if self.memoryPressure {
                    self.active?.modelSession = nil
                    self.active?.refinementSession = nil
                }
            }
        }
        memoryMonitor.resume()
        historyMaintenance = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3_600)) } catch { break }
                guard let self else { break }
                self.pruneHistory()
            }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(focusChanged), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
        configureShortcut()
        closeWindowMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "w",
                  let window = event.window ?? NSApp.keyWindow else { return event }
            window.performClose(nil)
            return nil
        }
        refreshMenu()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let closeWindowMonitor { NSEvent.removeMonitor(closeWindowMonitor) }
        historyMaintenance?.cancel()
        shortcutMonitor.stop()
    }

    @objc func focusChanged(_ notification: Notification) {
        configureShortcut()
        guard let active, let target = active.target else { return }
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            ?? NSWorkspace.shared.frontmostApplication
        // Using an Alfred command to stop should allow returning to the same field.
        // The delivery path still checks the exact frontmost field before writing.
        if !InputTarget.isAlfred(app?.bundleIdentifier), app?.processIdentifier != target.pid {
            active.focusChanged = true
        }
    }

    @objc func systemWillSleep() {
        shortcutMonitor.reset()
        if let active { cancel(active) }
    }

    func handle(_ request: Request) async -> Response {
        guard request.version == 1 else {
            return Response(id: request.request_id, error: RPCError("VERSION_MISMATCH", L10n.text("IPC プロトコルのバージョンが異なります。", "Incompatible IPC protocol version.")))
        }
        guard request.params.count <= 24, request.method.utf8.count <= 64,
              request.params.allSatisfy({ $0.key.utf8.count <= 64 && $0.value.utf8.count <= 65_536 && !$0.value.contains("\0") }) else {
            return Response(id: request.request_id, error: RPCError("INVALID_ARGUMENT", L10n.text("引数が上限を超えています。", "Arguments exceed the allowed limits.")))
        }
        let cache = !["health", "record.status", "session.get", "backend.list", "lexicon.status",
                       "dictionary.search", "history.list", "history.get", "profile.list"].contains(request.method)
        if let previous = requests[request.request_id] {
            guard previous.request == request else {
                return Response(id: request.request_id, error: RPCError("INVALID_ARGUMENT", L10n.text("リクエスト ID は使用済みです。", "Request ID has already been used.")))
            }
            return await previous.response.value
        }
        if !cache { return await reply(to: request) }
        let task = Task { await reply(to: request) }
        requests[request.request_id] = CachedRequest(request: request, response: task)
        requestOrder.append(request.request_id)
        if requestOrder.count > 128 { requests.removeValue(forKey: requestOrder.removeFirst()) }
        return await task.value
    }

    func reply(to request: Request) async -> Response {
        do {
            let result = try await route(request)
            if request.method == "dictionary.upsert" || request.method == "profile.select" {
                scheduleLexicon()
            }
            return Response(id: request.request_id, result: result)
        } catch let error as RPCError {
            return Response(id: request.request_id, error: error)
        } catch {
            return Response(id: request.request_id, error: RPCError("INTERNAL_ERROR", L10n.text("操作を完了できませんでした。", "The operation could not be completed.")))
        }
    }

    func route(_ request: Request) async throws -> JSON {
        let params = request.params
        switch request.method {
        case "health":
            let selected = backend
            let locale = recognitionLocale
            let allowFallback = defaults.bool(forKey: "allowFallback")
            let availability = await SpeechAssetInspector().inspect(localeIdentifier: locale)
            let ready = SpeechBackendAvailability.recordingBackend(in: availability, preferred: selected, allowFallback: allowFallback)
            return .object([
                "ready": .bool(ready != nil && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized),
                "backend": .string(selected.rawValue),
                "locale_identifier": .string(locale),
                "assets": try JSON(encoding: availability.first { $0.backend == selected }),
                "foundation_models": .string(String(describing: SystemLanguageModel.default.availability)),
                "accessibility": .bool(AXIsProcessTrusted()),
                "state": .string(active?.state.rawValue ?? "idle"),
            ])
        case "backend.list":
            let selected = backend
            let locale = recognitionLocale
            let available = await SpeechAssetInspector().inspect(localeIdentifier: locale)
            return .object(["backends": try JSON(encoding: available), "selected": .string(selected.rawValue),
                            "locale_identifier": .string(locale)])
        case "backend.select":
            guard active == nil, !setupInProgress else { throw busy() }
            guard let id = params["backend_id"], let selected = SpeechBackend(rawValue: id) else { throw invalid(L10n.text("ASR を選択してください。", "Select a speech recognition engine.")) }
            let locale = recognitionLocale
            let availability = await SpeechAssetInspector().inspect(localeIdentifier: locale)
            guard active == nil, !setupInProgress, recognitionLocale == locale else { throw busy() }
            guard availability.contains(where: { $0.backend == selected && $0.supported }) else {
                throw RPCError("UNSUPPORTED_LOCALE", L10n.text("この認識エンジンは選択中の言語に対応していません。", "This recognition engine does not support the selected language."))
            }
            defaults.set(selected.rawValue, forKey: "backend")
            scheduleLexicon()
            return .object(["backend": .string(selected.rawValue)])
        case "lexicon.status":
            guard defaults.bool(forKey: "customLanguage"), let lexicon else {
                return .object(["state": .string("disabled")])
            }
            let profile = params["profile"] ?? manualProfile ?? "global"
            let snapshot = makeLexiconSnapshot(profile: profile)
            let ready = snapshot.flatMap { lexicon.ready($0) } != nil
            return .object(["state": .string(ready ? "ready" : lexicon.status),
                            "cache_key": ready ? .string(snapshot?.key ?? "") : .null])
        case "record.status":
            var status: [String: JSON] = [
                "state": .string(active?.state.rawValue ?? (setupInProgress ? "setting_up" : "idle")),
                "label": .string(active?.state.label ?? (setupInProgress
                    ? L10n.text("モデル準備中", "Preparing model")
                    : L10n.text("待機中", "Idle"))),
            ]
            if let note = lastDeliveryNote { status["delivery_note"] = .string(note) }
            if let active { status["session_id"] = .string(active.id.uuidString) }
            if recent.contains(where: { $0.state == .ready }) { status["can_deliver"] = .string("true") }
            return .object(status)
        case "record.start", "record.toggle":
            var requestedMode: RecordingMode?
            if let rawMode = params["mode"] {
                guard let parsed = RecordingMode(rawValue: rawMode) else {
                    throw invalid(L10n.text("録音モードが不正です。", "Invalid recording mode."))
                }
                requestedMode = parsed
            }
            if request.method == "record.toggle", let active {
                if requestedMode == nil || requestedMode == active.mode { return try stop(active) }
                throw busy()
            }
            if let bundleID = params["bundle_id"], bundleID.utf8.count > 255 { throw invalid(L10n.text("Bundle ID が不正です。", "Invalid bundle ID.")) }
            if let profile = params["profile"], profile.utf8.count > 128 { throw invalid(L10n.text("プロファイル名が長すぎます。", "Profile name is too long.")) }
            return try start(bundleID: params["bundle_id"], profile: params["profile"],
                             useAlfred: params["alfred_paste"] == "true", mode: requestedMode ?? .dictation)
        case "record.stop":
            return try stop(findActive(params["session_id"]))
        case "record.cancel":
            if let active, params["session_id"] == nil || UUID(uuidString: params["session_id"] ?? "") == active.id {
                cancel(active)
                return active.reply(action: "cancel")
            }
            let session = try findRecent(params["session_id"])
            guard session.state == .ready, !session.delivered else { throw notFound() }
            try store?.deleteSession(id: session.id.uuidString)
            session.transcript = nil
            session.selection = nil
            session.state = .cancelled
            notifyHistoryChanged()
            return session.reply(action: "cancel")
        case "session.get":
            if let active, active.id == UUID(uuidString: params["session_id"] ?? "") { return active.reply() }
            return try findRecent(params["session_id"]).reply(includeText: true)
        case "record.deliver":
            return try deliver(findRecent(params["session_id"]), automatic: params["automatic"] == "true",
                               useAlfred: params["alfred_paste"] == "true")
        case "session.claim_result":
            let session = try findRecent(params["session_id"])
            guard session.state == .ready, session.transcript != nil else { throw notFound() }
            guard !session.delivered else { throw alreadyDelivered() }
            session.delivered = true
            session.selection = nil
            return session.reply(includeText: true)
        default:
            return try await routeData(request)
        }
    }

    func deliver(_ session: Session, automatic: Bool, useAlfred: Bool = false) throws -> JSON {
        guard session.state == .ready, let transcript = session.transcript else { throw notFound() }
        if automatic, session.delivered { throw alreadyDelivered() }
        if session.mode != .dictation {
            var wroteSelection = false
            if session.mode == .edit, automatic, autoPaste, allows("paste", for: session.bundleID),
               !session.focusChanged, let selection = session.selection {
                wroteSelection = try selection.pasteIfSafe(transcript)
            }
            if !wroteSelection { try InputTarget.copy(transcript) }
            let note: String
            if wroteSelection {
                note = L10n.text("選択テキストを置き換えました", "Replaced the selected text")
            } else if session.mode == .ask {
                note = L10n.text("回答をクリップボードへコピーしました", "Copied the answer to the clipboard")
            } else {
                note = L10n.text("編集結果をクリップボードへコピーしました", "Copied the edited text to the clipboard")
            }
            session.selection = nil
            lastDeliveryNote = note
            session.delivered = true
            refreshMenu()
            return .object([
                "action": .string("deliver"), "session_id": .string(session.id.uuidString),
                "state": .string("ready"),
                "delivery": .string(wroteSelection ? "paste" : "clipboard"),
                "delivery_note": .string(note),
            ])
        }
        let fallback: InputTarget.Failure?
        if !automatic || !autoPaste || !allows("paste", for: session.bundleID) {
            fallback = .disabled
        } else if session.focusChanged {
            fallback = .focusChanged
        } else if let target = session.target {
            fallback = useAlfred ? target.applicationPasteFailure() : target.insertIfSafe(transcript)
        } else {
            fallback = useAlfred ? .appUnavailable : .fieldUnavailable
        }
        if fallback != nil { try InputTarget.copy(transcript) }
        let handoff = useAlfred && fallback == nil
        let note = fallback?.message
            ?? (handoff ? L10n.text("Alfred に貼り付けを引き渡しました", "Handed off pasting to Alfred") : L10n.text("入力欄に文字起こしを挿入しました", "Inserted transcription into the input field"))
        session.selection = nil
        lastDeliveryNote = note
        session.delivered = true
        refreshMenu()
        var result: [String: JSON] = [
            "action": .string("deliver"), "session_id": .string(session.id.uuidString),
            "state": .string("ready"),
            "delivery": .string(fallback != nil ? "clipboard" : handoff ? "alfred_paste" : "paste"),
            "delivery_note": .string(note),
        ]
        if handoff { result["text"] = .string(transcript) }
        return .object(result)
    }

    private func alreadyDelivered() -> RPCError {
        RPCError("ALREADY_DELIVERED", L10n.text("結果の取得は完了しています。", "The result has already been retrieved."))
    }

    func start(bundleID: String?, profile: String?, useAlfred: Bool = false,
               mode: RecordingMode = .dictation, capturedSelection: SelectionSnapshot? = nil) throws -> JSON {
        guard active == nil, !setupInProgress else { throw busy() }
        if microphonePermissionTask != nil || AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            let returnWindow = NSApp.isActive && settingsWindow?.isKeyWindow == true ? settingsWindow : nil
            let requestingPermission = requestMicrophone(returningTo: returnWindow) != nil
            let message = requestingPermission
                ? L10n.text("マイクを許可したあと、入力先に戻ってもう一度録音を開始してください。", "After allowing microphone access, return to the input field and start recording again.")
                : L10n.text("設定画面の「権限」でマイクの許可を確認してください。", "Check microphone permission under Permissions in Settings.")
            return .object(["action": .string("permission_required"), "state": .string("idle"), "message": .string(message)])
        }
        var selection = capturedSelection
        if mode != .dictation, selection == nil {
            do {
                selection = try SelectionSnapshot.capture(expectedBundle: bundleID, allowNonText: mode == .ask)
            } catch let error as RPCError {
                if error.code == "ACCESSIBILITY_REQUIRED" { showSettings() }
                throw error
            }
        }
        let target = mode == .dictation
            ? InputTarget.capture(expectedBundle: bundleID, checkFocusedField: !useAlfred)
            : nil
        let session = Session(target: target,
                              bundleID: selection?.bundleID ?? bundleID,
                              profile: profile ?? manualProfile, backend: backend,
                              localeIdentifier: recognitionLocale, mode: mode,
                              maximumDuration: recordingDurationSeconds,
                              translationTarget: translationTargetLanguage, selection: selection)
        active = session
        lastFailure = nil
        lastDeliveryNote = nil
        refreshMenu()
        session.work = Task { await begin(session) }
        session.timer = Task {
            do {
                try await Task.sleep(for: .seconds(18))
                if active === session, session.state == .initializing {
                    session.error = RPCError("TIMEOUT", L10n.text("録音の準備に時間がかかりすぎています。", "Preparing the recording is taking too long."))
                    cancel(session)
                }
            } catch {}
        }
        return session.reply(action: "start")
    }

    func stop(_ session: Session) throws -> JSON {
        switch session.state {
        case .initializing:
            session.stopRequested = true
        case .recording:
            session.timer?.cancel()
            endPreview(session)
            session.state = .transcribing
            session.stopped = clock.now
            refreshMenu()
            session.work = Task { await finish(session) }
        case .transcribing, .correcting:
            break
        default: throw busy()
        }
        return session.reply(action: "stop")
    }

    func cancel(_ session: Session) {
        guard session.state != .cancelling else { return }
        session.timer?.cancel()
        endPreview(session)
        let previous = session.work
        session.state = .cancelling
        previous?.cancel()
        refreshMenu()
        session.work = Task {
            await session.capture?.cancel()
            await previous?.value
            complete(session, state: session.error == nil ? .cancelled : .error)
        }
    }

    func complete(_ session: Session, state: State) {
        guard active === session else { return }
        endPreview(session)
        session.timer?.cancel()
        session.timer = nil
        session.work = nil
        session.capture = nil
        session.terms = []
        session.modelSession = nil
        if state != .ready { session.selection = nil }
        session.state = state
        active = nil
        recent.insert(session, at: 0)
        if recent.count > (retainHistory ? 12 : 1) { recent.removeLast(recent.count - (retainHistory ? 12 : 1)) }
        lastFailure = session.error
        if state == .ready, session.deliverOnReady {
            do { _ = try deliver(session, automatic: true) }
            catch { lastFailure = RPCError("INTERNAL_ERROR", L10n.text("認識結果をクリップボードへコピーできませんでした。", "Could not copy the transcription to the clipboard.")) }
        }
        refreshMenu()
    }

    func findActive(_ id: String?) throws -> Session {
        guard let active, id == nil || UUID(uuidString: id ?? "") == active.id else { throw notFound() }
        return active
    }

    func findRecent(_ id: String?) throws -> Session {
        if let id {
            guard let uuid = UUID(uuidString: id), let found = recent.first(where: { $0.id == uuid }) else { throw notFound() }
            return found
        }
        guard let found = recent.first(where: { $0.state == .ready }) else { throw notFound() }
        return found
    }

    private func prepareDatabaseFile(_ database: URL) throws {
        for suffix in ["", "-wal", "-shm"] {
            let path = database.path + suffix
            var status = stat()
            if lstat(path, &status) == 0 {
                guard status.st_uid == geteuid(), status.st_mode & S_IFMT == S_IFREG,
                      chmod(path, 0o600) == 0 else {
                    throw RPCError("PERMISSION_DENIED", L10n.text("辞書データファイルの権限が不正です。", "The dictionary data file has invalid permissions."))
                }
            } else if errno != ENOENT {
                throw RPCError("PERMISSION_DENIED", L10n.text("辞書データファイルを確認できません。", "Could not check the dictionary data file."))
            }
        }
    }

    func busy() -> RPCError { RPCError("BUSY", L10n.text("録音またはモデルの処理中です。", "Recording or model processing is in progress.")) }
    func invalid(_ detail: String) -> RPCError { RPCError("INVALID_ARGUMENT", detail) }
    func notFound() -> RPCError { RPCError("NOT_FOUND", L10n.text("対象が見つかりません。", "Not found.")) }
}
