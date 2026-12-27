import AppKit
import VoiceCore

@available(macOS 26, *)
extension VoiceApp {
    func refreshMenu() {
        let label = active?.state.label ?? (setupInProgress ? L10n.text("モデル準備中", "Preparing model") : lastFailure == nil ? L10n.text("待機中", "Idle") : L10n.text("エラー", "Error"))
        let title = active?.state == .recording ? "mic.fill" : active != nil || setupInProgress ? "waveform" : "mic"
        statusItem.button?.image = NSImage(systemSymbolName: title, accessibilityDescription: "VoiceInput \(label)")
        statusItem.button?.contentTintColor = active?.state == .recording ? .systemRed : nil
        statusItem.button?.toolTip = lastFailure?.message ?? "VoiceInput · \(label)"
        let menu = NSMenu()
        if active != nil || setupInProgress || lastFailure != nil {
            menu.addItem(NSMenuItem(title: label, action: nil, keyEquivalent: ""))
        }
        if let active {
            if active.state == .recording || active.state == .initializing {
                addMenuItem(L10n.text("録音を停止", "Stop Recording"), #selector(menuStop), to: menu)
            }
            if active.state != .cancelling { addMenuItem(L10n.text("キャンセル", "Cancel"), #selector(menuCancel), to: menu) }
        } else if !setupInProgress {
            addMenuItem(L10n.text("録音を開始", "Start Recording"), #selector(menuStart), to: menu)
        }
        if active == nil, !setupInProgress, recent.contains(where: { $0.state == .ready }) {
            addMenuItem(L10n.text("最後の結果をコピー", "Copy Last Result"), #selector(menuCopy), to: menu)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        addMenuItem(L10n.text("ユーザー辞書", "User Dictionary"), #selector(menuDictionary), to: menu)
        addMenuItem(L10n.text("認識履歴", "Recognition History"), #selector(menuHistory), to: menu)
        menu.addItem(.separator())
        addMenuItem(L10n.text("設定", "Settings"), #selector(menuSettings), to: menu)
        let quit = menu.addItem(withTitle: L10n.text("終了", "Quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        statusItem.menu = menu
    }

    private func addMenuItem(_ title: String, _ action: Selector, to menu: NSMenu) {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = self
    }

    func presentError(_ error: Error) async {
        _ = await showAlert(title: "VoiceInput", detail: (error as? RPCError)?.message ?? L10n.text("操作に失敗しました。権限や設定を確認してください。", "The operation failed. Check permissions and settings."))
    }

    func scheduleUI(_ work: @escaping @MainActor () async throws -> Void) -> JSON {
        Task { @MainActor in
            do { try await work() } catch { await presentError(error) }
        }
        return .object(["opened": .bool(true)])
    }

    @objc func menuStart() {
        do { _ = try start(bundleID: nil, profile: nil) } catch { Task { await presentError(error) } }
    }

    @objc func menuStop() {
        do { _ = try stop(findActive(nil)) } catch { Task { await presentError(error) } }
    }

    @objc func menuCancel() {
        if let active { cancel(active) }
    }

    @objc func menuCopy() {
        do {
            guard let text = try findRecent(nil).transcript else { throw notFound() }
            try InputTarget.copy(text)
        } catch { Task { await presentError(error) } }
    }

    @objc func menuDictionary() {
        showDictionaryManager()
    }

    @objc func menuHistory() {
        showHistory()
    }

    @objc func menuSettings() {
        showSettings()
    }

    func makeStack(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        return stack
    }
}
