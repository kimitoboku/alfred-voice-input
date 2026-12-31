import AppKit
import Foundation
import UniformTypeIdentifiers
import VoiceCore
import VoiceCorrection
import VoiceDictionary

@available(macOS 26, *)
extension VoiceApp {
    func routeData(_ request: Request) async throws -> JSON {
        guard let store else { throw RPCError("NOT_READY", L10n.text("辞書データベースを開けません。", "Could not open the dictionary database.")) }
        let p = request.params
        let limit = min(50, max(1, Int(p["limit"] ?? "") ?? 30))
        switch request.method {
        case "dictionary.search":
            let terms = try store.search(query: p["query"] ?? "", profile: p["profile"], limit: limit, includeDisabled: true)
            return .object(["terms": .array(terms.map {
                .object(["id": .string(String($0.id)), "canonical": .string($0.canonical),
                         "reading": $0.reading.map(JSON.string) ?? .null, "profile": .string($0.profile.name),
                         "status": .string($0.enabled ? L10n.text("承認 \($0.confirmedCount) 件", "Approved: \($0.confirmedCount)") : L10n.text("無効", "Disabled"))])
            })])
        case "dictionary.upsert":
            let canonical = try required(p["word"], L10n.text("単語", "Word"))
            let profile = p["profile"] ?? "global"
            let kinds = [("alias", DictionaryStore.VariantKind.alias), ("misrecognition", .misrecognition)]
            let variants: [DictionaryStore.VariantDraft] = kinds.compactMap { key, kind in
                guard let text = p[key], !text.isEmpty else { return nil }
                return .init(text: text, kind: kind)
            }
            let result = try store.upsert(.init(canonical: canonical, profile: profile, reading: p["reading"]), adding: variants)
            return .object(["id": .string(String(result.term.id)), "revision": .number(Double(result.revision))])
        case "dictionary.disable":
            let id = try dataID(p["id"])
            guard let term = try store.term(id: id) else { throw notFound() }
            return scheduleUI { try await self.disable(term, store: store) }
        case "dictionary.confirm":
            let id = try dataID(p["id"])
            let text = try required(p["changes"], L10n.text("候補", "Candidates"))
            guard let changes = try? JSONDecoder().decode([DictionaryStore.CorrectionChange].self, from: Data(text.utf8)) else {
                throw invalid(L10n.text("辞書候補の形式が不正です。", "Invalid dictionary candidate format."))
            }
            return scheduleUI { try await self.approve(id, changes: changes, store: store) }
        case "profile.list":
            let query = p["query"] ?? ""
            let profiles = try store.profiles().filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
            return .object(["profiles": .array(profiles.map { .string($0.name) }),
                            "selected": manualProfile.map(JSON.string) ?? .null])
        case "profile.select":
            if let name = p["profile"], !name.isEmpty {
                guard try store.profiles().contains(where: { $0.name == name }) else { throw notFound() }
                defaults.set(name, forKey: "profile")
            } else {
                defaults.removeObject(forKey: "profile")
            }
            return .object(["selected": manualProfile.map(JSON.string) ?? .null])
        case "history.list":
            pruneHistory()
            let query = p["query"] ?? ""
            let before = p["cursor"].flatMap { ISO8601DateFormatter().date(from: $0) }
            let entries = retainHistory ? try store.history(limit: query.isEmpty ? limit : 1_000, before: before) : []
            return .object(["sessions": .array(entries.filter {
                query.isEmpty || $0.finalText?.localizedCaseInsensitiveContains(query) == true
            }.prefix(limit).map {
                .object(["session_id": .string($0.id), "text": .string($0.finalText ?? ""),
                         "created_at": .string(ISO8601DateFormatter().string(from: $0.createdAt))])
            })])
        case "history.get":
            return try JSON(encoding: historyEntry(p["session_id"], store: store))
        case "history.copy":
            let entry = try historyEntry(p["session_id"], store: store)
            guard let text = entry.finalText else { throw notFound() }
            try InputTarget.copy(text)
            return .object(["delivery": .string("clipboard")])
        case "correction.submit":
            let entry = try historyEntry(p["session_id"], store: store)
            guard let kind = DictionaryStore.CorrectionKind(rawValue: p["kind"] ?? "asr") else { throw invalid(L10n.text("訂正種別が不正です。", "Invalid correction kind.")) }
            let text = try required(p["corrected_text"], L10n.text("訂正文", "Corrected text"))
            return try JSON(encoding: store.submitCorrection(sessionID: entry.id, correctedText: text, kind: kind))
        case "correction.revert":
            let id = try dataID(p["id"])
            return scheduleUI { try await self.revert(id, store: store) }
        case "ui.settings":
            showSettings()
            return .object(["opened": .bool(true)])
        case "ui.dictionary":
            let id = try dataID(p["id"])
            guard let term = try store.term(id: id) else { throw notFound() }
            return scheduleUI { _ = try await self.editTerm(term, store: store) }
        case "ui.add":
            return scheduleUI { _ = try await self.editTerm(nil, store: store, initialWord: p["word"] ?? "") }
        case "ui.correction":
            let entry = try historyEntry(p["id"], store: store)
            return scheduleUI { try await self.editCorrection(entry, store: store) }
        default:
            throw invalid(L10n.text("未知の IPC メソッドです。", "Unknown IPC method."))
        }
    }

    func pruneHistory() {
        guard let store else { return }
        let cutoff = retainHistory ? historyCutoff : .distantFuture
        let deleted = (try? store.deleteHistory(olderThan: cutoff)) ?? 0
        if retainHistory { recent.removeAll { $0.created < cutoff } }
        if deleted > 0 { notifyHistoryChanged() }
    }

    func clearHistory() throws {
        _ = try store?.deleteHistory(olderThan: .distantFuture)
        recent.removeAll()
        notifyHistoryChanged()
    }

    private func historyEntry(_ id: String?, store: DictionaryStore) throws -> DictionaryStore.Session {
        guard retainHistory else { throw RPCError("NOT_FOUND", L10n.text("認識履歴の保存は無効です。", "Recognition history is disabled.")) }
        pruneHistory()
        if let id {
            guard let uuid = UUID(uuidString: id), let session = try store.session(id: uuid.uuidString) else { throw notFound() }
            return session
        }
        guard let session = try store.history(limit: 1).first else { throw notFound() }
        return session
    }

    private func dataID(_ text: String?) throws -> Int64 {
        guard let text, let value = Int64(text), value > 0 else { throw invalid(L10n.text("ID が不正です。", "Invalid ID.")) }
        return value
    }

    private func required(_ value: String?, _ label: String) throws -> String {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw invalid(L10n.text("\(label)を入力してください。", "\(label) is required."))
        }
        return value
    }

    private func labeledField(_ label: String, value: String = "") -> (stack: NSStackView, field: NSTextField) {
        let title = NSTextField(labelWithString: label)
        let field = NSTextField(string: value)
        field.widthAnchor.constraint(equalToConstant: 340).isActive = true
        return (makeStack([title, field]), field)
    }

    private func textField(_ label: String, value: String = "") -> NSStackView {
        labeledField(label, value: value).stack
    }

    @discardableResult
    func editTerm(
        _ term: DictionaryStore.Term?,
        store: DictionaryStore,
        initialWord: String = "",
        initialReading: String = "",
        initialProfile: String = ""
    ) async throws -> DictionaryStore.Term? {
        let separator: Character = L10n.isJapanese ? "、" : ","
        let defaultProfile = term?.profile.name ?? (initialProfile.isEmpty ? manualProfile ?? "global" : initialProfile)
        let spelling = labeledField(L10n.text("正しい表記", "Correct Spelling"), value: term?.canonical ?? initialWord)
        let reading = labeledField(L10n.text("読み（かな）", "Reading (kana)"), value: term?.reading ?? initialReading)
        let profile = labeledField(L10n.text("プロファイル", "Profile"), value: defaultProfile)
        let aliases = labeledField(L10n.text("別表記（、区切り）", "Aliases (comma-separated)"), value: term?.variants.filter { $0.kind == .alias && $0.enabled }.map(\.text).joined(separator: String(separator)) ?? "")
        let mistakes = labeledField(L10n.text("誤認識例（、区切り）", "Misrecognitions (comma-separated)"), value: term?.variants.filter { $0.kind == .misrecognition && $0.enabled }.map(\.text).joined(separator: String(separator)) ?? "")
        let autoAliases = NSButton(checkboxWithTitle: L10n.text("別表記の完全一致を自動補正する", "Automatically correct exact alias matches"), target: nil, action: nil)
        let enabled = NSButton(checkboxWithTitle: L10n.text("この単語を有効にする", "Enable this word"), target: nil, action: nil)
        enabled.state = term?.enabled == false ? .off : .on
        autoAliases.state = term?.variants.contains { $0.kind == .alias && $0.mode == .scopedAuto && $0.enabled } == true ? .on : .off
        let generate = NSButton(title: L10n.text("候補を生成", "Generate Candidates"), target: nil, action: nil)
        generate.bezelStyle = .rounded
        let generationStatus = NSTextField(wrappingLabelWithString: L10n.text("オンデバイスモデルで表記揺れの候補を生成できます。", "Generate spelling variant candidates with the on-device model."))
        generationStatus.textColor = .secondaryLabelColor
        generationStatus.widthAnchor.constraint(equalToConstant: 420).isActive = true
        generationStatus.heightAnchor.constraint(equalToConstant: 36).isActive = true
        let form = DictionaryVariantFormController(
            spelling: spelling.field, reading: reading.field, profile: profile.field,
            aliases: aliases.field, misrecognitions: mistakes.field,
            generateButton: generate, status: generationStatus,
            separator: separator, localeIdentifier: recognitionLocale
        )
        variantFormController = form
        defer {
            form.cancel()
            if variantFormController === form { variantFormController = nil }
        }
        let accessory = makeStack([spelling.stack, reading.stack, profile.stack,
                                   aliases.stack, mistakes.stack, generate, generationStatus,
                                   autoAliases, enabled])
        guard await showAlert(title: term == nil ? L10n.text("単語登録", "Add Word") : L10n.text("辞書を編集", "Edit Dictionary Entry"),
                        detail: L10n.text("誤認識例は補正候補として使います。生成した候補は保存前に編集できます。", "Misrecognitions are used as correction candidates. Generated candidates can be edited before saving."),
                        buttons: [L10n.text("保存", "Save"), L10n.text("キャンセル", "Cancel")],
                        accessory: accessory) == 0 else { return nil }
        func variants(_ field: NSTextField, kind: DictionaryStore.VariantKind, mode: (String) -> DictionaryStore.VariantMode) -> [DictionaryStore.VariantDraft] {
            var seen: Set<String> = []
            return field.stringValue.split(separator: separator).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seen.insert($0).inserted }.map { .init(text: $0, kind: kind, mode: mode($0)) }
        }
        let word = try required(spelling.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), L10n.text("正しい表記", "Correct Spelling"))
        let scope = try required(profile.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), L10n.text("プロファイル", "Profile"))
        let kana = reading.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let aliasMode: DictionaryStore.VariantMode = autoAliases.state == .on ? .scopedAuto : .suggest
        var drafts = variants(aliases.field, kind: .alias) { form.generatedAliases.contains($0) ? .suggest : aliasMode }
            + variants(mistakes.field, kind: .misrecognition) { _ in .suggest }
        let existing = try term ?? store.search(query: word, profile: scope, limit: 100, includeDisabled: true)
            .first { $0.canonical == word && $0.profile.name == scope }
        if let existing, enabled.state == .off, existing.enabled,
           await showAlert(title: L10n.text("単語を無効化しますか", "Disable Word?"), detail: existing.canonical,
                     buttons: [L10n.text("無効化", "Disable"), L10n.text("キャンセル", "Cancel")]) != 0 { return nil }
        if let existing {
            drafts += existing.variants.filter { existingVariant in
                existingVariant.kind == .reading || !existingVariant.enabled && !drafts.contains { draft in
                    draft.kind == existingVariant.kind && draft.text == existingVariant.text
                }
            }.map { .init(text: $0.text, kind: $0.kind, mode: $0.mode, enabled: $0.enabled) }
        }
        let draft = DictionaryStore.TermEdit(canonical: word, profile: scope, reading: kana.isEmpty ? nil : kana, xsampaJSON: existing?.xsampaJSON,
                                            priority: existing?.priority ?? 0, pinned: existing?.pinned ?? false,
                                            enabled: enabled.state == .on, variants: drafts)
        let saved: DictionaryStore.UpsertResult
        if let existing {
            saved = try store.updateTerm(id: existing.id, edit: draft)
        } else {
            saved = try store.upsertEdit(draft)
        }
        scheduleLexicon()
        return saved.term
    }

    private func disable(_ term: DictionaryStore.Term, store: DictionaryStore) async throws {
        guard await showAlert(title: L10n.text("単語を無効化しますか", "Disable Word?"), detail: term.canonical, buttons: [L10n.text("無効化", "Disable"), L10n.text("キャンセル", "Cancel")]) == 0 else { return }
        _ = try store.disableTerm(id: term.id)
        scheduleLexicon()
    }

    private func editCorrection(_ entry: DictionaryStore.Session, store: DictionaryStore) async throws {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 155))
        scroll.widthAnchor.constraint(equalToConstant: 400).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 155).isActive = true
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let field = NSTextView(frame: scroll.bounds)
        field.isRichText = false
        field.isVerticallyResizable = true
        field.autoresizingMask = .width
        field.textContainer?.widthTracksTextView = true
        field.textContainerInset = NSSize(width: 6, height: 6)
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.string = entry.finalText ?? ""
        scroll.documentView = field
        let kinds: [DictionaryStore.CorrectionKind] = [.asr, .style, .rewrite, .overcorrection]
        let picker = NSPopUpButton(frame: .zero)
        picker.addItems(withTitles: [L10n.text("認識の訂正", "Transcription Correction"), L10n.text("表記の好み", "Style Preference"), L10n.text("文章の推敲", "Rewriting"), L10n.text("誤補正の訂正", "Overcorrection Fix")])
        guard await showAlert(title: L10n.text("認識結果の訂正", "Correct Transcription"),
                        detail: L10n.text("訂正文を入力して種別を選びます。", "Enter the corrected text and choose a kind."),
                        buttons: [L10n.text("差分を確認", "Review Changes"), L10n.text("キャンセル", "Cancel")],
                        accessory: makeStack([scroll, picker])) == 0 else { return }
        guard let original = entry.finalText, field.string != original else { return }
        let kind = kinds[picker.indexOfSelectedItem]
        let submission = try store.submitCorrection(sessionID: entry.id, correctedText: field.string, kind: kind)
        let profile = manualProfile ?? entry.bundleID.flatMap { try? store.appProfile(bundleID: $0) } ?? "global"
        let changes = submission.proposals.filter { !$0.before.isEmpty && !$0.after.isEmpty }.map {
            DictionaryStore.CorrectionChange(canonical: $0.after.trimmingCharacters(in: .whitespacesAndNewlines),
                                             variant: $0.before.trimmingCharacters(in: .whitespacesAndNewlines),
                                             kind: kind == .style ? .alias : .misrecognition, profile: profile)
        }
        if kind == .rewrite {
            if await showAlert(title: L10n.text("訂正を記録しました", "Correction Recorded"),
                               detail: L10n.text("この訂正から文体の好みを抽出できます。", "You can extract a style preference from this correction."),
                               buttons: [L10n.text("文体の好みを抽出…", "Extract Style Preference…"), L10n.text("閉じる", "Close")]) == 0 {
                await extractStyle(before: original, after: field.string, profile: profile, bundleID: entry.bundleID)
            }
        } else if kind == .overcorrection || changes.isEmpty {
            _ = await showAlert(title: L10n.text("訂正を記録しました", "Correction Recorded"), detail: L10n.text("今回の差分から登録できる辞書候補はありません。", "There are no dictionary candidates to register from this change."))
        } else if shouldAutoLearn(kind: kind, profile: profile, changes: changes) {
            let change = changes[0]
            switch try store.autoApproveCorrection(id: submission.id, change: change) {
            case .approved:
                finishApproval(submission.id, store: store)
                _ = await showAlert(title: L10n.text("辞書に自動登録しました", "Added to Dictionary Automatically"),
                                    detail: L10n.text("「\(change.variant)」→「\(change.canonical)」を辞書に登録しました。取り消すには「履歴を管理」→「最後に承認した訂正を取り消す…」を使います。", "Added “\(change.variant)” → “\(change.canonical)” to the dictionary. To undo, use Manage History → Revert Last Approved Correction…"))
            case .insufficientEvidence:
                try await approveWithHold(submission.id, changes: changes, store: store)
            case .manual:
                try await approve(submission.id, changes: changes, store: store)
            }
        } else {
            try await approve(submission.id, changes: changes, store: store)
        }
    }

    private func shouldAutoLearn(kind: DictionaryStore.CorrectionKind, profile: String,
                                 changes: [DictionaryStore.CorrectionChange]) -> Bool {
        guard autoLearnCorrections, kind == .asr, profile == "global", changes.count == 1 else { return false }
        let change = changes[0]
        return change.variant.count >= 2 && change.canonical.count >= 2
            && EditValidator.isSafeVariant(change.variant) && EditValidator.isSafeVariant(change.canonical)
    }

    private func finishApproval(_ id: Int64, store: DictionaryStore) {
        scheduleLexicon()
        defaults.set(String(id), forKey: "lastCorrection")
        refreshMenu()
    }

    private func approveWithHold(_ id: Int64, changes: [DictionaryStore.CorrectionChange], store: DictionaryStore) async throws {
        guard (1...16).contains(changes.count) else { throw invalid(L10n.text("候補数が範囲外です。", "The number of candidates is out of range.")) }
        let summary = changes.map { "\($0.variant) → \($0.canonical) (\($0.profile))" }.joined(separator: "\n")
        let choice = await showAlert(title: L10n.text("辞書に登録しますか", "Add to Dictionary?"), detail: summary,
                                     buttons: [L10n.text("承認", "Approve"), L10n.text("保留", "Hold"), L10n.text("見送る", "Skip")])
        switch choice {
        case 0:
            _ = try store.confirmCorrection(id: id, changes: changes)
            finishApproval(id, store: store)
        case 1:
            return
        default:
            _ = try store.rejectCorrection(id: id)
        }
    }

    private func approve(_ id: Int64, changes: [DictionaryStore.CorrectionChange], store: DictionaryStore) async throws {
        guard (1...16).contains(changes.count) else { throw invalid(L10n.text("候補数が範囲外です。", "The number of candidates is out of range.")) }
        let summary = changes.map { "\($0.variant) → \($0.canonical) (\($0.profile))" }.joined(separator: "\n")
        guard await showAlert(title: L10n.text("辞書に登録しますか", "Add to Dictionary?"), detail: summary, buttons: [L10n.text("承認", "Approve"), L10n.text("見送る", "Skip")]) == 0 else {
            _ = try store.rejectCorrection(id: id)
            return
        }
        _ = try store.confirmCorrection(id: id, changes: changes)
        finishApproval(id, store: store)
    }

    private func extractStyle(before: String, after: String, profile: String, bundleID: String?) async {
        let limitedBefore = Self.utf8Prefix(before, limit: 1_200)
        let limitedAfter = Self.utf8Prefix(after, limit: 1_200)
        let allowed = !memoryPressure && allows("foundationModels", for: bundleID)
        guard let extracted = await corrector.extractStyle(before: limitedBefore, after: limitedAfter,
                                                            allowed: allowed, localeIdentifier: recognitionLocale) else {
            _ = await showAlert(title: L10n.text("文体の好みを抽出できませんでした", "Could Not Extract Style Preference"),
                                detail: L10n.text("モデルが利用できないか、有効な抽出結果が得られませんでした。", "The model is unavailable or did not return a usable style preference."))
            return
        }
        var detail = L10n.text("対象プロファイル: \(profile)\n\n抽出した文体の補足:\n\(extracted)", "Target profile: \(profile)\n\nExtracted style instruction:\n\(extracted)")
        if let existing = learnedStyleByProfile[profile], !existing.isEmpty {
            detail += L10n.text("\n\n現在の保存済み補足（採用すると置き換えます）:\n\(existing)", "\n\nCurrent saved instruction (adopting replaces it):\n\(existing)")
        }
        guard await showAlert(title: L10n.text("文体の補足を採用しますか", "Adopt Style Instruction?"),
                              detail: detail, buttons: [L10n.text("採用", "Adopt"), L10n.text("キャンセル", "Cancel")]) == 0 else { return }
        var styles = learnedStyleByProfile
        styles[profile] = extracted
        learnedStyleByProfile = styles
    }

    private static func utf8Prefix(_ text: String, limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var result = ""
        var bytes = 0
        for character in text {
            let count = String(character).utf8.count
            if bytes + count > limit { break }
            result.append(character)
            bytes += count
        }
        return result
    }

    private func revert(_ id: Int64, store: DictionaryStore) async throws {
        guard await showAlert(title: L10n.text("承認した辞書登録を取り消しますか", "Revert Approved Dictionary Change?"),
                        detail: L10n.text("訂正 ID \(id)", "Correction ID \(id)"),
                        buttons: [L10n.text("取り消す", "Revert"), L10n.text("戻る", "Back")]) == 0 else { return }
        _ = try store.revertCorrection(id: id)
        scheduleLexicon()
        if defaults.string(forKey: "lastCorrection") == String(id) { defaults.removeObject(forKey: "lastCorrection") }
        refreshMenu()
    }

    func correctLatestTranscript() {
        guard let store else { return }
        _ = scheduleUI { try await self.editCorrection(self.historyEntry(nil, store: store), store: store) }
    }

    func correctHistoryEntry(_ entry: DictionaryStore.Session) {
        guard let store else { return }
        _ = scheduleUI { try await self.editCorrection(entry, store: store) }
    }

    func undoLastCorrection() {
        if let store, let id = defaults.string(forKey: "lastCorrection").flatMap(Int64.init) {
            _ = scheduleUI { try await self.revert(id, store: store) }
        }
    }

    func confirmClearHistory() {
        Task {
            guard await showAlert(title: L10n.text("認識履歴を削除しますか", "Delete Recognition History?"),
                            detail: L10n.text("保存済みの発話本文と訂正文を削除します。", "Deletes stored transcripts and corrections."),
                            buttons: [L10n.text("削除", "Delete"), L10n.text("キャンセル", "Cancel")]) == 0 else { return }
            do { try clearHistory() } catch { await presentError(error) }
        }
    }

    func editAppProfileBinding() {
        Task {
            guard let store else { return }
            let bundle = textField(L10n.text("アプリの Bundle ID", "App Bundle ID"), value: recent.first?.bundleID ?? "")
            let profile = textField(L10n.text("プロファイル（空欄で解除）", "Profile (empty to clear)"), value: manualProfile ?? "")
            guard await showAlert(title: L10n.text("アプリ別プロファイル", "Per-App Profile"),
                            detail: L10n.text("手動選択を解除したときにこの設定が使われます。", "This assignment is used when manual profile selection is cleared."),
                            buttons: [L10n.text("保存", "Save"), L10n.text("キャンセル", "Cancel")],
                            accessory: makeStack([bundle, profile])) == 0 else { return }
            guard let id = (bundle.arrangedSubviews.last as? NSTextField)?.stringValue, !id.isEmpty else { return }
            let selected = (profile.arrangedSubviews.last as? NSTextField)?.stringValue ?? ""
            do { _ = try store.setAppProfile(bundleID: id, profile: selected.isEmpty ? nil : selected) } catch { await presentError(error) }
        }
    }

    func editAppPrivacy() {
        Task {
            let bundle = textField(L10n.text("アプリの Bundle ID", "App Bundle ID"), value: recent.first?.bundleID ?? "")
            guard await showAlert(title: L10n.text("アプリ別プライバシー", "Per-App Privacy"),
                            detail: L10n.text("設定するアプリを指定します。", "Specify the app to configure."),
                            buttons: [L10n.text("続ける", "Continue"), L10n.text("キャンセル", "Cancel")], accessory: bundle) == 0,
                  let field = bundle.arrangedSubviews.last as? NSTextField else { return }
            let id = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !id.isEmpty, id.utf8.count <= 255 else { return }
            var policies = defaults.dictionary(forKey: "appPolicies") as? [String: [String]] ?? [:]
            let controls = [("history", L10n.text("このアプリの認識履歴を保存しない", "Do not save recognition history for this app")),
                            ("paste", L10n.text("このアプリへ自動貼り付けしない", "Do not paste automatically into this app")),
                            ("foundationModels", L10n.text("このアプリで Foundation Models を使用しない", "Do not use Foundation Models in this app"))].map { key, title in
                let button = NSButton(checkboxWithTitle: title, target: nil, action: nil)
                button.state = policies[id]?.contains(key) == true ? .on : .off
                return (key, button)
            }
            guard await showAlert(title: L10n.text("アプリ別プライバシー", "Per-App Privacy"), detail: id, buttons: [L10n.text("保存", "Save"), L10n.text("キャンセル", "Cancel")],
                            accessory: makeStack(controls.map { $0.1 })) == 0 else { return }
            let blocked = controls.filter { $0.1.state == .on }.map { $0.0 }
            policies[id] = blocked.isEmpty ? nil : blocked
            defaults.set(policies, forKey: "appPolicies")
        }
    }

    func exportDictionary() {
        Task {
            guard let store else { return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "voice-input-dictionary.json"
            panel.allowedContentTypes = [.json]
            NSApp.activate()
            guard await panel.begin() == .OK, let url = panel.url else { return }
            do { try store.exportJSON().write(to: url, options: .atomic) } catch { await presentError(error) }
        }
    }

    func importDictionary() {
        Task {
            guard let store else { return }
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.json]
            NSApp.activate()
            guard await panel.begin() == .OK, let url = panel.url else { return }
            do {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                let limit = 8 * 1_024 * 1_024
                guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? limit + 1) <= limit else {
                    throw invalid(L10n.text("8 MiB 以下の辞書 JSON ファイルを選んでください。", "Choose a dictionary JSON file of 8 MiB or smaller."))
                }
                let file = try FileHandle(forReadingFrom: url)
                let data = try file.read(upToCount: limit + 1) ?? Data()
                try file.close()
                guard data.count <= limit else { throw invalid(L10n.text("辞書ファイルが大きすぎます。", "The dictionary file is too large.")) }
                let preview = try JSONDecoder().decode(DictionaryStore.Export.self, from: data)
                let names = preview.terms.prefix(8).map { "\($0.canonical) (\($0.profile))" }.joined(separator: L10n.text("、", ", "))
                let choice = await showAlert(title: L10n.text("辞書のインポート", "Import Dictionary"),
                                       detail: L10n.text("\(preview.terms.count) 件\n\(names)", "\(preview.terms.count) entries\n\(names)"),
                                       buttons: [L10n.text("統合", "Merge"), L10n.text("衝突をスキップ", "Skip Conflicts"),
                                                 L10n.text("衝突を置換", "Replace Conflicts"), L10n.text("キャンセル", "Cancel")])
                let strategies: [DictionaryStore.ImportStrategy] = [.merge, .skip, .replace]
                guard strategies.indices.contains(choice) else { return }
                guard active == nil else { throw busy() }
                let result = try store.importJSON(data, strategy: strategies[choice])
                scheduleLexicon()
                _ = await showAlert(title: L10n.text("辞書をインポートしました", "Dictionary Imported"), detail: L10n.text("\(result.importedTerms) 件を反映しました。", "Imported \(result.importedTerms) entries."))
            } catch { await presentError(error) }
        }
    }
}
