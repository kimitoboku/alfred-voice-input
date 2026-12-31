import AppKit
import AVFoundation
import ApplicationServices
import FoundationModels
import ServiceManagement
import SwiftUI
import VoiceCore
import VoiceSpeech

extension SpeechBackend {
    var displayName: String {
        switch self {
        case .appleDictation: "Apple Dictation"
        case .appleSpeech: "Apple Speech"
        }
    }
}

private func recognitionLanguageName(_ identifier: String) -> String {
    Locale.current.localizedString(forIdentifier: identifier) ?? identifier
}

@available(macOS 26, *)
private struct SettingsDraft {
    var recordingShortcut: RecordingShortcut
    var backend: SpeechBackend
    var localeIdentifier: String
    var recordingDurationSeconds: Int
    var fallback: Bool
    var hints: Bool
    var dictionary: Bool
    var foundationModels: Bool
    var transcriptRefinement: Bool
    var translationTargetLanguage: String
    var autoLearnCorrections: Bool
    var customLanguage: Bool
    var automaticPaste: Bool
    var retainHistory: Bool

    @MainActor
    init(app: VoiceApp) {
        recordingShortcut = app.recordingShortcut
        backend = app.backend
        localeIdentifier = app.recognitionLocale
        recordingDurationSeconds = app.recordingDurationSeconds
        fallback = app.defaults.bool(forKey: "allowFallback")
        hints = app.useContextualStrings
        dictionary = app.useDictionaryCorrection
        foundationModels = app.useFoundationModels
        transcriptRefinement = app.useTranscriptRefinement
        translationTargetLanguage = app.translationTargetLanguage ?? ""
        autoLearnCorrections = app.autoLearnCorrections
        customLanguage = app.defaults.bool(forKey: "customLanguage")
        automaticPaste = app.autoPaste
        retainHistory = app.retainHistory
    }

    @MainActor
    func save(to app: VoiceApp) throws {
        let speechSelectionChanged = backend != app.backend || localeIdentifier != app.recognitionLocale
        guard !speechSelectionChanged || (app.active == nil && !app.setupInProgress) else { throw app.busy() }
        if app.retainHistory, !retainHistory { try app.clearHistory() }
        app.defaults.set(recordingShortcut.rawValue, forKey: "recordingShortcut")
        app.defaults.set(backend.rawValue, forKey: "backend")
        app.defaults.set(localeIdentifier, forKey: "recognitionLocale")
        app.defaults.set(recordingDurationSeconds, forKey: "recordingDurationSeconds")
        app.defaults.set(fallback, forKey: "allowFallback")
        app.defaults.set(hints, forKey: "contextualStrings")
        app.defaults.set(dictionary, forKey: "dictionaryCorrection")
        app.defaults.set(foundationModels, forKey: "foundationModels")
        app.defaults.set(transcriptRefinement, forKey: "foundationModelPostprocessing")
        if translationTargetLanguage.isEmpty {
            app.defaults.removeObject(forKey: "translationTargetLanguage")
        } else {
            app.defaults.set(translationTargetLanguage, forKey: "translationTargetLanguage")
        }
        app.defaults.set(autoLearnCorrections, forKey: "autoLearnCorrections")
        app.defaults.set(customLanguage, forKey: "customLanguage")
        app.defaults.set(automaticPaste, forKey: "autoPaste")
        app.defaults.set(retainHistory, forKey: "retainHistory")
        app.configureShortcut()
        app.scheduleLexicon()
    }
}

@available(macOS 26, *)
extension VoiceApp {
    static let microphoneAuthorizationDidChange = Notification.Name("VoiceInput.microphoneAuthorizationDidChange")

    func showSettings() {
        if NSApp.isHidden { NSApp.unhide(nil) }
        if let window = settingsWindow, window.isVisible || window.isMiniaturized {
            bringSettingsToFront(window)
            return
        }

        let window = NSWindow()
        window.isReleasedWhenClosed = false
        window.title = L10n.text("AlfredVoiceInput の設定", "AlfredVoiceInput Settings")
        window.styleMask = [.titled, .closable, .resizable]
        window.contentViewController = NSHostingController(rootView: SettingsView(app: self))
        window.contentMinSize = NSSize(width: 480, height: 380)
        window.setContentSize(NSSize(width: 600, height: 640))
        window.center()
        settingsWindow = window
        bringSettingsToFront(window)
    }

    private func bringSettingsToFront(_ window: NSWindow) {
        NSApp.activate()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    func requestMicrophone(returningTo returnWindow: NSWindow? = nil) -> Task<Void, Never>? {
        if let microphonePermissionTask { return microphonePermissionTask }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return nil
        case .notDetermined:
            break
        default:
            showSettings()
            return nil
        }

        // The user can take longer to answer than an Alfred or CLI request can wait.
        let task = Task { [weak returnWindow] in
            defer {
                microphonePermissionTask = nil
                NotificationCenter.default.post(name: Self.microphoneAuthorizationDidChange, object: self)
            }
            let originalLevel = returnWindow?.level
            if returnWindow?.isVisible == true { returnWindow?.level = .floating }
            NSApp.activate()
            let allowed = await AVCaptureDevice.requestAccess(for: .audio)
            if let returnWindow, let originalLevel {
                // macOS can finish restoring the previous app's focus after the permission callback.
                try? await Task.sleep(for: .milliseconds(350))
                returnWindow.level = originalLevel
                guard returnWindow.isVisible, !returnWindow.isMiniaturized else { return }
                bringSettingsToFront(returnWindow)
            } else if !allowed {
                showSettings()
            }
        }
        microphonePermissionTask = task
        return task
    }

    func openMicrophoneSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"),
              NSWorkspace.shared.open(url) else {
            Task {
                _ = await showAlert(title: L10n.text("マイクの設定を開けませんでした", "Couldn't Open Microphone Settings"),
                                    detail: L10n.text("システム設定の「プライバシーとセキュリティ」→「マイク」を開いてください。", "Open Privacy & Security → Microphone in System Settings."))
            }
            return
        }
    }

    func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"),
              NSWorkspace.shared.open(url) else {
            Task {
                _ = await showAlert(title: L10n.text("アクセシビリティの設定を開けませんでした", "Couldn't Open Accessibility Settings"),
                                    detail: L10n.text("システム設定の「プライバシーとセキュリティ」→「アクセシビリティ」を開いてください。", "Open Privacy & Security → Accessibility in System Settings."))
            }
            return
        }
    }

    func prepareModel(_ choice: SpeechBackend, localeIdentifier: String) async {
        guard active == nil, !setupInProgress else { return }
        let language = recognitionLanguageName(localeIdentifier)
        guard await showAlert(title: L10n.text("音声モデルを準備しますか", "Prepare Speech Model?"),
                        detail: L10n.text("macOS が \(choice.displayName) の「\(language)」のモデルをダウンロードします。", "macOS will download the \(choice.displayName) model for \(language)."),
                        buttons: [L10n.text("準備", "Prepare"), L10n.text("キャンセル", "Cancel")]) == 0, active == nil, !setupInProgress else { return }
        setupInProgress = true
        refreshMenu()
        defer {
            setupInProgress = false
            refreshMenu()
        }
        do {
            try await SpeechAssetInspector().install(localeIdentifier: localeIdentifier, backend: choice)
            _ = await showAlert(title: L10n.text("モデルの準備が完了しました", "Model Is Ready"), detail: L10n.text("\(choice.displayName) で「\(language)」を使用できます。", "You can now use \(language) with \(choice.displayName)."))
        } catch {
            _ = await showAlert(title: L10n.text("モデルを準備できませんでした", "Could Not Prepare Model"), detail: error.localizedDescription)
        }
    }

    func configureLoginItem() async {
        do {
            let service = SMAppService.mainApp
            switch service.status {
            case .enabled:
                try await service.unregister()
            case .requiresApproval:
                SMAppService.openSystemSettingsLoginItems()
            default:
                guard await showAlert(title: L10n.text("ログイン時に AlfredVoiceInput を起動しますか", "Launch AlfredVoiceInput at Login?"),
                                      detail: L10n.text("システム設定の「ログイン項目と機能拡張」から変更できます。", "You can change this later in System Settings under Login Items & Extensions."),
                                      buttons: [L10n.text("登録", "Register"), L10n.text("キャンセル", "Cancel")]) == 0 else { return }
                try service.register()
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        } catch { await presentError(error) }
    }
}

@available(macOS 26, *)
@MainActor
private struct SettingsView: View {
    private struct ModelCheck: Equatable {
        let localeIdentifier: String
        let revision: Int
    }

    private unowned let app: VoiceApp
    @State private var draft: SettingsDraft
    @State private var availableLocales: [String] = []
    @State private var checkedModels: (check: ModelCheck, models: [SpeechBackendAvailability])?
    @State private var modelCheckRevision = 0
    @State private var microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var requestingMicrophone = false
    @State private var accessibilityAllowed = false
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var diagnosticMessages: [String] = []
    @State private var configuringLoginItem = false
    @State private var preparingBackend: SpeechBackend?
    @State private var editingPrompts = false
    @AppStorage("lastCorrection") private var lastCorrection: String?

    init(app: VoiceApp) {
        self.app = app
        _draft = State(initialValue: SettingsDraft(app: app))
        _accessibilityAllowed = State(initialValue: AXIsProcessTrusted())
    }

    private var modelCheck: ModelCheck {
        ModelCheck(localeIdentifier: draft.localeIdentifier, revision: modelCheckRevision)
    }

    private var languageGroups: [LocaleGroup] {
        LocaleGrouping.group(availableLocales + [draft.localeIdentifier])
    }

    private var selectedLanguageKey: String {
        LocaleGrouping.group([draft.localeIdentifier]).first?.key ?? draft.localeIdentifier
    }

    private var selectedGroup: LocaleGroup? {
        languageGroups.first { $0.key == selectedLanguageKey }
    }

    private var languageSelection: Binding<String> {
        Binding(
            get: { selectedLanguageKey },
            set: { key in
                guard let first = languageGroups.first(where: { $0.key == key })?.identifiers.first else { return }
                draft.localeIdentifier = first
            }
        )
    }

    private var canSave: Bool {
        if preparingBackend != nil { return false }
        let selectionChanged = draft.backend != app.backend || draft.localeIdentifier != app.recognitionLocale
        return !selectionChanged || model(for: draft.backend)?.supported == true
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section(L10n.text("権限", "Permissions")) {
                    microphonePermissionRow
                    permissionRow(L10n.text("アクセシビリティ", "Accessibility"), allowed: accessibilityAllowed, action: app.requestAccessibility)
                    Text(L10n.text("アプリ独自の録音ショートカット、直接入力、選択テキストの編集や質問を使う場合に必要です。", "Required to use the app's own recording shortcuts, direct insertion, or selection editing and questions."))
                        .font(.callout).foregroundStyle(.secondary)
                    if !accessibilityAllowed {
                        Text(L10n.text("システム設定の「プライバシーとセキュリティ」→「アクセシビリティ」で AlfredVoiceInput をオンにしてください。一覧にない場合は /Applications/AlfredVoiceInput.app を追加してください。", "Turn on AlfredVoiceInput in System Settings under Privacy & Security → Accessibility. If it is not listed, add /Applications/AlfredVoiceInput.app."))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }

                Section(L10n.text("一般", "General")) {
                    Picker(L10n.text("録音ショートカット", "Recording Shortcut"), selection: $draft.recordingShortcut) {
                        ForEach(RecordingShortcut.allCases, id: \.self) { shortcut in
                            Text(shortcut.title).tag(shortcut)
                        }
                    }
                    Text(L10n.text("テキストを選択しているときは選択編集、選択していないときは通常の音声入力として動作します。", "When text is selected, the shortcut edits the selection; otherwise it starts normal dictation."))
                        .font(.callout).foregroundStyle(.secondary)
                    LabeledContent(L10n.text("ログイン時に起動", "Launch at Login")) {
                        HStack(spacing: 10) {
                            Text(loginStatusTitle).foregroundStyle(.secondary)
                            Button(loginActionTitle) {
                                configuringLoginItem = true
                                Task {
                                    await app.configureLoginItem()
                                    refreshSystemStatus()
                                    configuringLoginItem = false
                                }
                            }
                            .disabled(configuringLoginItem)
                        }
                    }
                }

                Section(L10n.text("音声認識", "Speech Recognition")) {
                    Picker(L10n.text("認識言語", "Recognition Language"), selection: languageSelection) {
                        ForEach(languageGroups, id: \.key) { group in
                            Text(LocaleGrouping.languageLabel(for: group.key)).tag(group.key)
                        }
                    }
                    .disabled(preparingBackend != nil)
                    if let group = selectedGroup {
                        if group.identifiers.count > 1 {
                            Picker(L10n.text("地域", "Region"), selection: $draft.localeIdentifier) {
                                ForEach(group.identifiers, id: \.self) { identifier in
                                    Text(LocaleGrouping.regionLabel(for: identifier, allIdentifiers: group.identifiers)).tag(identifier)
                                }
                            }
                            .disabled(preparingBackend != nil)
                        } else if let only = group.identifiers.first {
                            LabeledContent(L10n.text("地域", "Region")) {
                                Text(LocaleGrouping.regionLabel(for: only, allIdentifiers: [only]))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Picker(L10n.text("認識エンジン", "Recognition Engine"), selection: $draft.backend) {
                        ForEach(SpeechBackend.allCases, id: \.self) { backend in
                            Text(backend.displayName).tag(backend)
                                .disabled(model(for: backend)?.supported == false)
                        }
                    }
                    .disabled(preparingBackend != nil)
                    modelRow(for: .appleSpeech)
                    modelRow(for: .appleDictation)
                    if model(for: draft.backend)?.supported == false {
                        Text(L10n.text("選択中のエンジンはこの言語に未対応です。対応するエンジンを選択してください。", "The selected engine does not support this language. Choose a supported engine."))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Toggle(L10n.text("同じ言語の準備済みモデルがある別のエンジンを使う", "Use another engine with a prepared model for the same language"), isOn: $draft.fallback)
                    Picker(L10n.text("録音の最長", "Maximum Recording Length"), selection: $draft.recordingDurationSeconds) {
                        ForEach(RecordingDuration.presets, id: \.self) { seconds in
                            Text(L10n.text("\(seconds) 秒", "\(seconds) s")).tag(seconds)
                        }
                    }
                }

                Section(L10n.text("辞書と補正", "Dictionary and Correction")) {
                    Toggle(L10n.text("音声認識に辞書の語彙ヒントを渡す", "Provide dictionary vocabulary hints to speech recognition"), isOn: $draft.hints)
                    Toggle(L10n.text("辞書に基づいて認識結果を補正する", "Correct transcriptions using the dictionary"), isOn: $draft.dictionary)
                    Toggle(L10n.text("Foundation Models で辞書の補正候補を選ぶ", "Select dictionary correction candidates with Foundation Models"), isOn: $draft.foundationModels)
                    Toggle(L10n.text("Foundation Models で文字起こしを後処理する", "Refine transcriptions with Foundation Models"), isOn: $draft.transcriptRefinement)
                    Picker(L10n.text("翻訳先の言語", "Translation Target"), selection: $draft.translationTargetLanguage) {
                        Text(L10n.text("翻訳しない", "Do not translate")).tag("")
                        Text("日本語").tag("ja")
                        Text("English").tag("en")
                    }
                    Text(L10n.text("翻訳先を設定すると、通常の録音をオンデバイスで翻訳します。vp で固定したプロファイルでは適用されません。", "When set, regular recordings are translated on-device. Manual profiles pinned with vp are not translated."))
                        .font(.callout).foregroundStyle(.secondary)
                    Toggle(L10n.text("訂正から辞書へ自動登録", "Automatically add corrections to the dictionary"), isOn: $draft.autoLearnCorrections)
                    Text(L10n.text("同じ訂正が別のセッションでも確認できた場合に限って自動承認します。既定はオフです。", "Automatically approves only when the same correction is seen in another session. Off by default."))
                        .font(.callout).foregroundStyle(.secondary)
                    LabeledContent(L10n.text("プロファイル別の補正プロンプト", "Per-Profile Correction Prompts")) {
                        Button(L10n.text("編集…", "Edit…")) { editingPrompts = true }
                    }
                    Toggle(L10n.text("Dictation のカスタム言語モデルを使う（実験的）", "Use Dictation custom language model (experimental)"), isOn: $draft.customLanguage)
                    LabeledContent(L10n.text("ユーザー辞書", "User Dictionary")) {
                        Button(L10n.text("辞書を管理…", "Manage Dictionary…"), action: app.showDictionaryManager)
                    }
                    if !SystemLanguageModel.default.isAvailable {
                        Text(L10n.text("この Mac では現在 Foundation Models を利用できません。", "Foundation Models is currently unavailable on this Mac."))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }

                Section(L10n.text("入力と履歴", "Input and History")) {
                    Toggle(L10n.text("録音開始時と同じアプリに自動で入力する", "Automatically insert into the app where recording started"), isOn: $draft.automaticPaste)
                    Toggle(L10n.text("認識履歴を7日間保存する", "Keep recognition history for 7 days"), isOn: $draft.retainHistory)
                    LabeledContent(L10n.text("認識履歴", "Recognition History")) {
                        Button(L10n.text("履歴を表示…", "Show History…"), action: app.showHistory)
                    }
                    Menu(L10n.text("履歴を管理", "Manage History")) {
                        Button(L10n.text("直前の認識結果を訂正…", "Correct Latest Transcription…"), action: app.correctLatestTranscript)
                        Button(L10n.text("最後に承認した訂正を取り消す…", "Revert Last Approved Correction…"), action: app.undoLastCorrection)
                            .disabled(lastCorrection == nil)
                        Divider()
                        Button(L10n.text("履歴を削除…", "Delete History…"), role: .destructive, action: app.confirmClearHistory)
                    }
                    if app.retainHistory, !draft.retainHistory {
                        Text(L10n.text("この設定を保存すると、保存済みの履歴を削除します。", "Saving this setting deletes the stored history."))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }

                Section(L10n.text("アプリ別設定", "App Settings")) {
                    Button(L10n.text("プロファイルの割り当て…", "Assign Profile…"), action: app.editAppProfileBinding)
                    Button(L10n.text("アプリ別プライバシー…", "App Privacy…"), action: app.editAppPrivacy)
                }

                if !diagnosticMessages.isEmpty {
                    Section(L10n.text("診断", "Diagnostics")) {
                        ForEach(diagnosticMessages.indices, id: \.self) { index in
                            Text(diagnosticMessages[index])
                        }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack(spacing: 10) {
                Spacer()
                Button(L10n.text("キャンセル", "Cancel"), role: .cancel) { app.settingsWindow?.close() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.text("保存", "Save")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding(14)
        }
        .background(.background)
        .sheet(isPresented: $editingPrompts) { CorrectionPromptEditor(app: app) }
        .task {
            availableLocales = await SpeechAssetInspector().supportedLocaleIdentifiers()
            refreshSystemStatus()
        }
        .task(id: modelCheck) { await refreshAvailability(for: modelCheck) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if notification.object as? NSWindow === app.settingsWindow {
                refreshSystemStatus()
                modelCheckRevision += 1
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshSystemStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: VoiceApp.microphoneAuthorizationDidChange, object: app)) { _ in
            refreshSystemStatus()
        }
    }

    private var microphonePermissionRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(L10n.text("マイク", "Microphone"))
                Spacer()
                switch microphoneStatus {
                case .authorized:
                    Text(L10n.text("許可済み", "Allowed")).foregroundStyle(.secondary)
                case .notDetermined:
                    Text(L10n.text("未許可", "Not Allowed")).foregroundStyle(.secondary)
                    Button(L10n.text("許可…", "Allow…")) {
                        requestingMicrophone = true
                        let task = app.requestMicrophone(returningTo: app.settingsWindow)
                        Task {
                            await task?.value
                            refreshSystemStatus()
                            requestingMicrophone = false
                        }
                    }
                    .disabled(requestingMicrophone)
                    .accessibilityLabel(L10n.text("マイクを許可", "Allow Microphone"))
                case .denied:
                    Text(L10n.text("未許可", "Not Allowed")).foregroundStyle(.secondary)
                    Button(L10n.text("システム設定を開く…", "Open System Settings…"), action: app.openMicrophoneSettings)
                        .accessibilityLabel(L10n.text("マイクのシステム設定を開く", "Open Microphone System Settings"))
                default:
                    Text(L10n.text("利用が制限されています", "Restricted")).foregroundStyle(.secondary)
                }
            }
            if microphoneStatus == .denied {
                Text(L10n.text("システム設定の「プライバシーとセキュリティ」→「マイク」で AlfredVoiceInput を許可してください。", "Allow AlfredVoiceInput in System Settings under Privacy & Security → Microphone."))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func permissionRow(_ label: String, allowed: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Text(label)
            Spacer()
            Text(allowed ? L10n.text("許可済み", "Allowed") : L10n.text("未許可", "Not Allowed"))
                .foregroundStyle(.secondary)
            if !allowed {
                Button(L10n.text("許可…", "Allow…"), action: action)
                    .accessibilityLabel(L10n.text("\(label)を許可", "Allow \(label)"))
            }
        }
    }

    private var loginActionTitle: String {
        switch loginStatus {
        case .enabled: L10n.text("無効にする", "Disable")
        case .requiresApproval: L10n.text("システム設定を開く…", "Open System Settings…")
        default: L10n.text("有効にする…", "Enable…")
        }
    }

    private var loginStatusTitle: String {
        switch loginStatus {
        case .enabled: L10n.text("有効", "Enabled")
        case .requiresApproval: L10n.text("承認待ち", "Requires Approval")
        default: L10n.text("無効", "Disabled")
        }
    }

    private func model(for backend: SpeechBackend) -> SpeechBackendAvailability? {
        guard let checkedModels, checkedModels.check == modelCheck else { return nil }
        return checkedModels.models.first { $0.backend == backend }
    }

    private func modelRow(for backend: SpeechBackend) -> some View {
        HStack(spacing: 10) {
            Text(L10n.text("\(backend.displayName) のモデル", "\(backend.displayName) Model"))
            Spacer()
            if preparingBackend == backend {
                ProgressView().controlSize(.small).accessibilityLabel(L10n.text("準備中", "Preparing"))
            } else if let model = model(for: backend) {
                Text(modelStatus(model.assetStatus)).foregroundStyle(.secondary)
                if model.assetStatus == .supported {
                    Button(L10n.text("準備…", "Prepare…")) {
                        let language = draft.localeIdentifier
                        preparingBackend = backend
                        Task {
                            await app.prepareModel(backend, localeIdentifier: language)
                            modelCheckRevision += 1
                            preparingBackend = nil
                        }
                    }
                    .accessibilityLabel(L10n.text("\(backend.displayName) のモデルを準備", "Prepare \(backend.displayName) Model"))
                    .disabled(preparingBackend != nil)
                }
            } else {
                ProgressView().controlSize(.small).accessibilityLabel(L10n.text("確認中", "Checking"))
            }
        }
    }

    private func modelStatus(_ status: SpeechAssetStatus) -> String {
        switch status {
        case .installed: return L10n.text("準備済み", "Installed")
        case .supported: return L10n.text("未準備", "Not Prepared")
        case .downloading: return L10n.text("ダウンロード中", "Downloading")
        case .unsupported: return L10n.text("未対応", "Unsupported")
        case .unavailable: return L10n.text("利用できません", "Unavailable")
        }
    }

    private func refreshAvailability(for check: ModelCheck) async {
        let inspector = SpeechAssetInspector()
        while !Task.isCancelled {
            let models = await inspector.inspect(localeIdentifier: check.localeIdentifier)
            guard !Task.isCancelled else { return }
            checkedModels = (check, models)
            guard models.contains(where: { $0.assetStatus == .downloading }) else { return }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func refreshSystemStatus() {
        microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        accessibilityAllowed = AXIsProcessTrusted()
        loginStatus = SMAppService.mainApp.status
        diagnosticMessages = [app.lastFailure?.message, app.lastDeliveryNote].compactMap { $0 }
    }

    private func save() {
        do {
            try draft.save(to: app)
            app.settingsWindow?.close()
        } catch {
            Task { await app.presentError(error) }
        }
    }
}
