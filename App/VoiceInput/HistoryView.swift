import AppKit
import SwiftUI
import VoiceDictionary
import VoiceCore

@available(macOS 26, *)
extension VoiceApp {
    static let historyDidChange = Notification.Name("VoiceInput.historyDidChange")

    var historyCutoff: Date { Date().addingTimeInterval(-7 * 24 * 3_600) }

    func notifyHistoryChanged() {
        NotificationCenter.default.post(name: Self.historyDidChange, object: self)
    }

    func showHistory() {
        guard let store else {
            Task { _ = await showAlert(title: L10n.text("認識履歴を開けません", "Couldn't Open Recognition History"), detail: L10n.text("履歴データベースを開けませんでした。", "Could not open the history database.")) }
            return
        }
        if historyWindow?.isVisible != true, historyWindow?.isMiniaturized != true {
            let window = NSWindow()
            window.title = L10n.text("認識履歴", "Recognition History")
            window.styleMask = [.titled, .closable, .resizable]
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: HistoryView(app: self, store: store))
            window.contentMinSize = NSSize(width: 590, height: 340)
            window.setContentSize(NSSize(width: 760, height: 500))
            window.center()
            historyWindow = window
        }
        NSApp.activate()
        if historyWindow?.isMiniaturized == true { historyWindow?.deminiaturize(nil) }
        historyWindow?.makeKeyAndOrderFront(nil)
    }
}

@available(macOS 26, *)
@MainActor
private struct HistoryView: View {
    unowned let app: VoiceApp
    let store: DictionaryStore

    @AppStorage("retainHistory") private var retainHistory = true
    @State private var query = ""
    @State private var entries: [DictionaryStore.Session] = []
    @State private var selection: String?
    @State private var page = 0
    @State private var hasNextPage = false
    @State private var loadError = false
    @State private var copyMessage: String?

    private let pageSize = 50
    private var searchText: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var selectedEntry: DictionaryStore.Session? { entries.first { $0.id == selection } }

    var body: some View {
        VStack(spacing: 0) {
            TextField(L10n.text("文字起こしを検索", "Search transcriptions"), text: $query, prompt: Text(L10n.text("文字起こしを検索", "Search transcriptions")))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .disabled(!retainHistory)
                .padding(12)

            Divider()
            if entries.isEmpty {
                Text(emptyMessage)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    List(selection: $selection) {
                        ForEach(entries, id: \.id) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.finalText ?? "")
                                    .lineLimit(2)
                                Text(entry.createdAt, format: .dateTime.month().day().hour().minute())
                                    .font(.caption)
                            }
                            .padding(.vertical, 3)
                            .tag(entry.id)
                        }
                    }
                    .listStyle(.inset)
                    .accessibilityLabel(L10n.text("文字起こし一覧", "Transcription List"))
                    .frame(minWidth: 220, idealWidth: 280)
                    if let entry = selectedEntry {
                        transcriptDetail(entry)
                            .id(entry.id)
                            .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Text(L10n.text("履歴を選択してください。", "Select a history entry."))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }

            Divider()
            HStack(spacing: 10) {
                if page > 0 || hasNextPage {
                    Button(L10n.text("前へ", "Previous")) { load(page: page - 1) }.disabled(page == 0)
                    Text(L10n.text("\(page + 1) ページ", "Page \(page + 1)")).foregroundStyle(.secondary)
                    Button(L10n.text("次へ", "Next")) { load(page: page + 1) }.disabled(!hasNextPage)
                }
                Spacer()
                if let copyMessage { Text(copyMessage).foregroundStyle(.secondary) }
                Button(L10n.text("認識結果を訂正…", "Correct Transcription…")) {
                    if let entry = selectedEntry { app.correctHistoryEntry(entry) }
                }
                .disabled(selectedEntry == nil)
                Button(L10n.text("全文をコピー", "Copy Full Text"), action: copyTranscript)
                    .disabled(selectedEntry == nil)
            }
            .padding(12)
        }
        .task { load(page: 0) }
        .onChange(of: query) { load(page: 0) }
        .onChange(of: retainHistory) { load(page: 0) }
        .onChange(of: selection) { copyMessage = nil }
        .onReceive(NotificationCenter.default.publisher(for: VoiceApp.historyDidChange, object: app)) { _ in
            load(page: page)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if notification.object as? NSWindow === app.historyWindow { load(page: page) }
        }
    }

    private var emptyMessage: String {
        if !retainHistory { return L10n.text("認識履歴の保存は無効です。", "Recognition history is disabled.") }
        if loadError { return L10n.text("認識履歴を読み込めませんでした。", "Could not load recognition history.") }
        return searchText.isEmpty ? L10n.text("まだ認識履歴がありません。", "No recognition history yet.") : L10n.text("一致する文字起こしがありません。", "No matching transcriptions.")
    }

    private func transcriptDetail(_ entry: DictionaryStore.Session) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(entry.createdAt, format: .dateTime.year().month().day().hour().minute())
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(entry.finalText ?? "")
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(16)
        }
        .accessibilityLabel(L10n.text("文字起こしの全文", "Full Transcription"))
    }

    private func load(page requestedPage: Int) {
        var targetPage = requestedPage
        var loaded: [DictionaryStore.Session] = []
        loadError = false
        if app.retainHistory {
            do {
                let cutoff = app.historyCutoff
                repeat {
                    loaded = try store.history(limit: pageSize + 1, since: cutoff, matching: searchText,
                                               offset: targetPage * pageSize)
                    if !loaded.isEmpty || targetPage == 0 { break }
                    targetPage -= 1
                } while true
            } catch {
                loadError = true
            }
        }
        page = loaded.isEmpty ? 0 : targetPage
        hasNextPage = loaded.count > pageSize
        entries = Array(loaded.prefix(pageSize))
        if !entries.contains(where: { $0.id == selection }) { selection = entries.first?.id }
    }

    private func copyTranscript() {
        guard app.retainHistory, let entry = selectedEntry,
              entry.createdAt >= app.historyCutoff else { return }
        do {
            guard let text = try store.session(id: entry.id)?.finalText else {
                load(page: page)
                return
            }
            try InputTarget.copy(text)
            copyMessage = L10n.text("コピーしました", "Copied")
        } catch {
            copyMessage = L10n.text("コピーできませんでした", "Could not copy")
        }
    }
}
