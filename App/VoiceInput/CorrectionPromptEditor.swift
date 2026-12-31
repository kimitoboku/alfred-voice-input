import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VoiceCorrection
import VoiceCore

@available(macOS 26, *)
@MainActor
struct CorrectionPromptEditor: View {
    @Environment(\.dismiss) private var dismiss
    private unowned let app: VoiceApp
    @State private var profiles: [String]
    @State private var drafts: [String: String]
    @State private var learnedStyles: [String: String]
    @State private var selected = TranscriptRefinement.global
    @State private var newName = ""
    @State private var adding = false
    @State private var assignment: String?
    @State private var error: String?

    init(app: VoiceApp) {
        self.app = app
        _profiles = State(initialValue: Self.loadProfiles(app: app))
        _drafts = State(initialValue: app.correctionPrompts)
        _learnedStyles = State(initialValue: app.learnedStyleByProfile)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.text("補正プロンプト", "Correction Prompts")).font(.headline)
            HStack {
                Picker(L10n.text("プロファイル", "Profile"), selection: $selected) {
                    ForEach(profiles, id: \.self) { name in
                        Text(name == TranscriptRefinement.global ? L10n.text("標準", "Standard") : name).tag(name)
                    }
                }
                Button(L10n.text("新規…", "New…")) { adding = true }
                    .popover(isPresented: $adding) {
                        VStack(alignment: .leading, spacing: 12) {
                            TextField(L10n.text("プロファイル名", "Profile Name"), text: $newName)
                            Button(L10n.text("追加", "Add")) { addProfile() }
                                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        .frame(width: 235)
                        .padding()
                    }
            }
            TextEditor(text: selectedPrompt)
                .font(.body)
                .frame(minHeight: 150)
                .padding(6)
                .border(.quaternary)
                .accessibilityLabel(L10n.text("補正プロンプト本文", "Correction Prompt Text"))
            Text(selected == TranscriptRefinement.global
                 ? L10n.text("未割り当てのアプリに適用します。空欄の場合は初期プロンプトを使います。", "Applies to apps without an assigned profile. If empty, the default prompt is used.")
                 : L10n.text("空欄の場合は標準プロンプトを使います。", "If empty, the standard prompt is used."))
                .font(.callout).foregroundStyle(.secondary)
            if let style = learnedStyles[selected], !style.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.text("学習した文体の補足", "Learned Style Instruction")).font(.headline)
                    Text(style).textSelection(.enabled)
                    Button(L10n.text("文体の補足を削除", "Delete Style Instruction")) {
                        learnedStyles.removeValue(forKey: selected)
                        app.learnedStyleByProfile = learnedStyles
                    }
                }
            }
            HStack {
                Button(L10n.text("このプロファイルをアプリに割り当て…", "Assign This Profile to an App…")) { Task { await assignProfile() } }
                if let assignment { Text(assignment).font(.callout).foregroundStyle(.secondary) }
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button(L10n.text("キャンセル", "Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.text("プロンプトを保存", "Save Prompts")) { save() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 550)
        .onChange(of: selected) { _, _ in
            assignment = nil
        }
    }

    private var selectedPrompt: Binding<String> {
        Binding(
            get: { drafts[selected] ?? (selected == TranscriptRefinement.global ? TranscriptRefinement.standardPrompt : "") },
            set: { drafts[selected] = $0 }
        )
    }

    private static func loadProfiles(app: VoiceApp) -> [String] {
        let names = (try? app.store?.profiles().map(\.name)) ?? []
        return [TranscriptRefinement.global] + names.filter { $0 != TranscriptRefinement.global }
    }

    private func addProfile() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.utf8.count <= 128, let store = app.store else {
            error = L10n.text("プロファイル名を128バイト以内で入力してください。", "Enter a profile name within 128 bytes.")
            adding = false
            return
        }
        do {
            let created = try store.ensureProfile(name: name)
            profiles = Self.loadProfiles(app: app)
            selected = created.name
            newName = ""
            adding = false
            error = nil
        } catch {
            adding = false
            self.error = L10n.text("プロファイルを作成できませんでした。", "Could not create the profile.")
        }
    }

    private func assignProfile() async {
        guard let store = app.store else { return }
        let profile = selected
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask).first
        panel.prompt = L10n.text("割り当て", "Assign")
        guard await panel.begin() == .OK, let url = panel.url else { return }
        guard let bundleID = Bundle(url: url)?.bundleIdentifier else {
            error = L10n.text("選んだアプリの Bundle ID を取得できませんでした。", "Could not get the bundle ID of the selected app.")
            return
        }
        do {
            _ = try store.setAppProfile(bundleID: bundleID, profile: profile)
            assignment = L10n.text("\(url.deletingPathExtension().lastPathComponent) に割り当てました", "Assigned to \(url.deletingPathExtension().lastPathComponent)")
            error = nil
        } catch {
            self.error = L10n.text("選んだアプリにプロファイルを割り当てられませんでした。", "Could not assign the profile to the selected app.")
        }
    }

    private func save() {
        let prompts = drafts.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty }
        if let name = profiles.first(where: { (prompts[$0]?.utf8.count ?? 0) > TranscriptRefinement.maximumPromptBytes }) {
            selected = name
            error = L10n.text("プロンプトは \(TranscriptRefinement.maximumPromptBytes) バイト以内で入力してください。", "Enter prompts within \(TranscriptRefinement.maximumPromptBytes) bytes.")
            return
        }
        app.correctionPrompts = prompts
        dismiss()
    }
}
