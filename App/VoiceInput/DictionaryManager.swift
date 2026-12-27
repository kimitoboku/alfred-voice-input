import AppKit
import SwiftUI
import VoiceDictionary
import VoiceCore

@available(macOS 26, *)
extension VoiceApp {
    func showDictionaryManager() {
        guard let store else {
            Task { _ = await showAlert(title: L10n.text("辞書を開けません", "Couldn't Open Dictionary"), detail: L10n.text("辞書データベースを開けませんでした。", "Could not open the dictionary database.")) }
            return
        }
        if dictionaryWindow?.isVisible != true {
            let window = NSWindow()
            window.title = L10n.text("ユーザー辞書", "User Dictionary")
            window.styleMask = [.titled, .closable, .resizable]
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: DictionaryManager(app: self, store: store))
            window.contentMinSize = NSSize(width: 610, height: 370)
            window.setContentSize(NSSize(width: 750, height: 520))
            window.center()
            dictionaryWindow = window
        }
        NSApp.activate()
        dictionaryWindow?.makeKeyAndOrderFront(nil)
    }
}

@available(macOS 26, *)
@MainActor
private struct DictionaryManager: View {
    unowned let app: VoiceApp
    let store: DictionaryStore

    @State private var profiles: [DictionaryStore.Profile] = []
    @State private var profileName: String?
    @State private var query = ""
    @State private var showDisabled = false
    @State private var terms: [DictionaryStore.Term] = []
    @State private var selection: Int64?
    @State private var page = 0
    @State private var hasNextPage = false
    @State private var loadError = false
    @State private var word = ""
    @State private var reading = ""
    @State private var message: String?
    @State private var error: String?
    @FocusState private var wordFocused: Bool

    private let pageSize = 100
    private var registrationProfile: String { profileName ?? "global" }
    private var selectedTerm: DictionaryStore.Term? { terms.first { $0.id == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                TextField(L10n.text("単語・読みを検索", "Search words or readings"), text: $query, prompt: Text(L10n.text("単語・読みを検索", "Search words or readings")))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                Picker(L10n.text("表示するプロファイル", "Profile to Display"), selection: $profileName) {
                    Text(L10n.text("すべてのプロファイル", "All Profiles")).tag(nil as String?)
                    ForEach(profiles, id: \.id) { profile in
                        Text(profileTitle(profile.name)).tag(Optional(profile.name))
                    }
                }
                .labelsHidden()
                Toggle(L10n.text("削除済みを表示", "Show Deleted"), isOn: $showDisabled)
            }

            HStack(spacing: 10) {
                TextField(L10n.text("正しい表記", "Correct Spelling"), text: $word, prompt: Text(L10n.text("正しい表記", "Correct Spelling")))
                    .focused($wordFocused)
                TextField(L10n.text("読み（任意）", "Reading (Optional)"), text: $reading, prompt: Text(L10n.text("読み（任意）", "Reading (Optional)")))
                Text(L10n.text("登録先  \(profileTitle(registrationProfile))", "Profile: \(profileTitle(registrationProfile))"))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 160)
                Button(L10n.text("登録", "Add"), action: addTerm)
                    .buttonStyle(.borderedProminent)
                    .disabled(clean(word).isEmpty || loadError)
            }
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .onSubmit(addTerm)

            Table(terms, selection: $selection) {
                TableColumn(L10n.text("表記", "Spelling"), value: \.canonical)
                TableColumn(L10n.text("読み", "Reading")) { term in Text(term.reading ?? "") }
                TableColumn(L10n.text("プロファイル", "Profile")) { term in Text(profileTitle(term.profile.name)) }
                TableColumn(L10n.text("状態", "Status")) { term in
                    Text(term.enabled ? L10n.text("有効", "Active") : L10n.text("削除済み", "Deleted"))
                        .foregroundStyle(term.enabled ? .primary : .secondary)
                }
                .width(min: 70, ideal: 85)
            }
            .onDeleteCommand {
                if let term = selectedTerm, term.enabled { deleteTerm(term) }
            }
            .overlay {
                if loadError {
                    Text(L10n.text("辞書を読み込めませんでした。", "Could not load the dictionary.")).foregroundStyle(.secondary)
                } else if terms.isEmpty {
                    Text(clean(query).isEmpty ? L10n.text("表示できる単語がありません。", "No words to display.") : L10n.text("一致する単語がありません。", "No matching words."))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 10) {
                Button(L10n.text("編集…", "Edit…"), action: editSelectedTerm)
                    .disabled(selectedTerm == nil)
                if let term = selectedTerm, !term.enabled {
                    Button(L10n.text("復元", "Restore")) { setEnabled(true, for: term) }
                } else {
                    Button(L10n.text("削除…", "Delete…"), role: .destructive) {
                        if let term = selectedTerm { deleteTerm(term) }
                    }
                    .disabled(selectedTerm == nil)
                }
                Spacer()
                if page > 0 || hasNextPage {
                    Button(L10n.text("前へ", "Previous")) { load(page: page - 1) }.disabled(page == 0)
                    Text(L10n.text("\(page + 1) ページ", "Page \(page + 1)")).foregroundStyle(.secondary)
                    Button(L10n.text("次へ", "Next")) { load(page: page + 1) }.disabled(!hasNextPage)
                }
                Menu(L10n.text("辞書ファイル", "Dictionary File")) {
                    Button(L10n.text("インポート…", "Import…"), action: app.importDictionary)
                    Button(L10n.text("エクスポート…", "Export…"), action: app.exportDictionary)
                }
                .fixedSize()
            }
            if let error {
                Text(error).foregroundStyle(.red).font(.callout)
            } else if let message {
                Text(message).foregroundStyle(.secondary).font(.callout)
            }
        }
        .padding(16)
        .task { load(page: 0) }
        .onChange(of: query) { load(page: 0) }
        .onChange(of: profileName) { load(page: 0) }
        .onChange(of: showDisabled) { load(page: 0) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if notification.object as? NSWindow === app.dictionaryWindow { load(page: page) }
        }
    }

    private func profileTitle(_ name: String) -> String {
        name == "global" ? L10n.text("共通 (global)", "Shared (global)") : name
    }

    private func clean(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func load(page requestedPage: Int) {
        do {
            profiles = try store.profiles()
            var targetPage = requestedPage
            var results: [DictionaryStore.Term]
            repeat {
                results = try store.search(query: clean(query), profile: profileName, limit: pageSize + 1,
                                           includeDisabled: showDisabled, includeGlobal: false, offset: targetPage * pageSize)
                if !results.isEmpty || targetPage == 0 { break }
                targetPage -= 1
            } while true
            terms = Array(results.prefix(pageSize))
            if !terms.contains(where: { $0.id == selection }) { selection = nil }
            page = targetPage
            hasNextPage = results.count > pageSize
            loadError = false
        } catch {
            terms = []
            selection = nil
            page = 0
            hasNextPage = false
            loadError = true
        }
    }

    private func addTerm() {
        let canonical = clean(word)
        let kana = clean(reading)
        guard !canonical.isEmpty, !loadError else { return }
        do {
            let added = try store.createTerm(.init(canonical: canonical, profile: registrationProfile,
                                                   reading: kana.isEmpty ? nil : kana)).term
            app.scheduleLexicon()
            word = ""
            reading = ""
            wordFocused = true
            error = nil
            message = L10n.text("「\(added.canonical)」を登録しました。", "Added “\(added.canonical)”.")
            load(page: 0)
            if terms.contains(where: { $0.id == added.id }) { selection = added.id }
        } catch DictionaryError.termAlreadyExists {
            error = L10n.text("登録先に同じ表記があります。削除済みの場合は一覧から復元できます。", "The same spelling already exists in this profile. If it was deleted, restore it from the list.")
        } catch DictionaryError.invalidArgument {
            error = L10n.text("表記と読みはそれぞれ1,024バイト以内で入力してください。", "Spelling and reading must each be within 1,024 bytes.")
        } catch {
            self.error = L10n.text("単語を登録できませんでした。", "Could not add the word.")
        }
    }

    private func editSelectedTerm() {
        guard let term = selectedTerm else { return }
        Task {
            do {
                try await app.editTerm(term, store: store)
                load(page: page)
            } catch {
                await app.presentError(error)
            }
        }
    }

    private func deleteTerm(_ term: DictionaryStore.Term) {
        Task {
            guard await app.showAlert(title: L10n.text("単語を削除しますか", "Delete Word?"),
                                      detail: L10n.text("「\(term.canonical)」を認識や補正に使わなくします。「削除済みを表示」から復元できます。", "“\(term.canonical)” will no longer be used for recognition or correction. You can restore it from Show Deleted."),
                                      buttons: [L10n.text("削除", "Delete"), L10n.text("キャンセル", "Cancel")]) == 0 else { return }
            setEnabled(false, for: term)
        }
    }

    private func setEnabled(_ enabled: Bool, for term: DictionaryStore.Term) {
        do {
            try store.setTermEnabled(id: term.id, enabled: enabled)
            app.scheduleLexicon()
            error = nil
            message = enabled ? L10n.text("「\(term.canonical)」を復元しました。", "Restored “\(term.canonical)”.") : L10n.text("「\(term.canonical)」を削除しました。", "Deleted “\(term.canonical)”.")
            load(page: page)
        } catch {
            self.error = enabled ? L10n.text("単語を復元できませんでした。", "Could not restore the word.") : L10n.text("単語を削除できませんでした。", "Could not delete the word.")
        }
    }
}
