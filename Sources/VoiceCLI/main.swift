import Darwin
import Foundation
import VoiceCore
import VoiceIPC

struct AlfredItem: Encodable {
    let uid: String?
    let title: String
    let subtitle: String
    let arg: String?
    var valid: Bool { arg != nil }

    enum CodingKeys: String, CodingKey { case uid, title, subtitle, arg, valid }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(uid, forKey: .uid)
        try values.encode(title, forKey: .title)
        try values.encode(subtitle, forKey: .subtitle)
        try values.encodeIfPresent(arg, forKey: .arg)
        try values.encode(valid, forKey: .valid)
    }
}

struct AlfredItems: Encodable { let items: [AlfredItem] }

struct AlfredAction: Encodable {
    struct Payload: Encodable {
        let arg: String
        let variables: [String: String]
    }

    let alfredworkflow: Payload

    init(_ route: String, _ argument: String = "") {
        alfredworkflow = Payload(arg: argument, variables: ["voice_input_delivery": route])
    }
}

let usage = L10n.text("""
voice-cli health
voice-cli record start|stop|toggle|cancel|status|deliver [--id UUID] [--bundle-id ID] [--mode dictation|edit|ask] [--no-delivery]
voice-cli session get|wait|claim-result --id UUID [--timeout 20s]
voice-cli backend list|select [--backend-id ID]
voice-cli dictionary search|add|disable [--query TEXT] [--word WORD] [--reading READING] [--id ID] [--profile NAME]
voice-cli history list|copy [--id UUID]
voice-cli profile list|select [--profile NAME]
voice-cli correction submit --session UUID --kind asr|style|rewrite --stdin
voice-cli dictionary confirm --id ID --stdin
voice-cli correction revert --id ID
voice-cli ui settings|dictionary|add|correction [--id ID]
スクリプトフィルター: --format alfred
""", """
voice-cli health
voice-cli record start|stop|toggle|cancel|status|deliver [--id UUID] [--bundle-id ID] [--mode dictation|edit|ask] [--no-delivery]
voice-cli session get|wait|claim-result --id UUID [--timeout 20s]
voice-cli backend list|select [--backend-id ID]
voice-cli dictionary search|add|disable [--query TEXT] [--word WORD] [--reading READING] [--id ID] [--profile NAME]
voice-cli history list|copy [--id UUID]
voice-cli profile list|select [--profile NAME]
voice-cli correction submit --session UUID --kind asr|style|rewrite --stdin
voice-cli dictionary confirm --id ID --stdin
voice-cli correction revert --id ID
voice-cli ui settings|dictionary|add|correction [--id ID]
Script Filters: --format alfred
""")

func output<T: Encodable>(_ value: T) throws {
    var data = try JSONEncoder().encode(value)
    data.append(10)
    FileHandle.standardOutput.write(data)
}

func invoke(_ method: String, _ params: [String: String], launchIfNeeded: Bool = false) throws -> JSON {
    let request = Request(method, params: params)
    do {
        return try Socket.request(request)
    } catch is Socket.DaemonUnavailable where launchIfNeeded {
        try launchApp()
    }

    let deadline = ContinuousClock.now + .seconds(5)
    repeat {
        do {
            return try Socket.request(request)
        } catch is Socket.DaemonUnavailable {
            Thread.sleep(forTimeInterval: 0.10)
        }
    } while ContinuousClock.now < deadline
    throw RPCError("NOT_READY", L10n.text("AlfredVoiceInput.app の起動を確認できませんでした。", "Could not confirm that AlfredVoiceInput.app started."))
}

private func launchApp() throws {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let containingBundle = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let fileManager = FileManager.default
    let locations = [
        containingBundle,
        URL(fileURLWithPath: "/Applications/AlfredVoiceInput.app"),
        fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Applications/AlfredVoiceInput.app"),
    ]
    guard let app = locations.first(where: {
        $0.pathExtension == "app" && Bundle(url: $0)?.bundleIdentifier == "com.kimitoboku.VoiceInput"
    }) else {
        throw RPCError("NOT_READY", L10n.text("AlfredVoiceInput.app をアプリケーションフォルダにインストールしてください。", "Install AlfredVoiceInput.app in the Applications folder."))
    }
    guard #available(macOS 26, *) else {
        throw RPCError("NOT_READY", L10n.text("AlfredVoiceInput.app の起動には macOS 26 以降が必要です。", "AlfredVoiceInput.app requires macOS 26 or later."))
    }

    let launcher = Process()
    launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    launcher.arguments = ["-g", "-a", app.path]
    launcher.standardOutput = FileHandle.nullDevice
    launcher.standardError = FileHandle.nullDevice
    try launcher.run()
    launcher.waitUntilExit()
    guard launcher.terminationStatus == 0 else {
        throw RPCError("NOT_READY", L10n.text("AlfredVoiceInput.app を起動できませんでした。", "Could not launch AlfredVoiceInput.app."))
    }
}

func waitForSession(_ id: String, timeout: Double) throws -> JSON {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(timeout)
    repeat {
        let result = try invoke("session.get", ["session_id": id])
        switch result["state"].string {
        case "ready": return result
        case "cancelled": throw RPCError("CANCELLED", L10n.text("録音をキャンセルしました。", "Recording was cancelled."))
        case "error":
            throw RPCError(result["error"]["code"].string ?? "MODEL_ERROR",
                           result["error"]["message"].string ?? L10n.text("音声認識に失敗しました。", "Speech recognition failed."))
        default: Thread.sleep(forTimeInterval: 0.15)
        }
    } while clock.now < deadline
    throw RPCError("TIMEOUT", L10n.text("認識結果の待機時間を超過しました。", "Timed out waiting for the transcription."))
}

func waitForRecording(_ id: String, timeout: Double) throws -> JSON {
    let deadline = ContinuousClock.now + .seconds(timeout)
    while ContinuousClock.now < deadline {
        let state = try invoke("session.get", ["session_id": id])
        switch state["state"].string {
        case "initializing", "cancelling":
            Thread.sleep(forTimeInterval: 0.1)
        case "error":
            throw RPCError(state["error"]["code"].string ?? "MODEL_ERROR",
                           state["error"]["message"].string ?? L10n.text("録音を開始できませんでした。", "Could not start recording."))
        case "cancelled":
            throw RPCError("CANCELLED", L10n.text("録音をキャンセルしました。", "Recording was cancelled."))
        default:
            return .object(["session_id": .string(id), "action": .string("start"), "state": state["state"]])
        }
    }
    throw RPCError("TIMEOUT", L10n.text("録音の開始を確認できませんでした。", "Could not confirm that recording started."))
}

func alfredItems(_ method: String, _ result: JSON) -> [AlfredItem] {
    switch method {
    case "record.status":
        let state = result["state"].string ?? ""
        var items: [AlfredItem]
        switch state {
        case "recording":
            items = [.init(uid: "stop", title: L10n.text("録音を停止", "Stop Recording"), subtitle: L10n.text("認識を確定します", "Finalize the transcription"), arg: "stop")]
        case "initializing", "transcribing", "correcting", "cancelling", "setting_up":
            items = [.init(uid: nil, title: result["label"].string ?? state, subtitle: "", arg: nil)]
        default:
            items = [.init(uid: "start", title: L10n.text("録音を開始", "Start Recording"), subtitle: L10n.text("日本語音声入力", "Voice input"), arg: "start")]
        }
        if ["initializing", "recording", "transcribing", "correcting"].contains(state) {
            items.append(.init(uid: "cancel", title: L10n.text("キャンセル", "Cancel"), subtitle: L10n.text("今回の録音を破棄します", "Discard this recording"), arg: "cancel"))
        }
        if result["can_deliver"].string == "true" {
            items.append(.init(uid: "deliver", title: L10n.text("最後の認識結果を取得", "Get Last Transcription"), subtitle: L10n.text("クリップボードへコピー", "Copy to clipboard"), arg: "deliver"))
        }
        if let note = result["delivery_note"].string {
            items.append(.init(uid: nil, title: L10n.text("前回の入力結果", "Last Delivery"), subtitle: note, arg: nil))
        }
        items.append(.init(uid: "settings", title: L10n.text("設定と診断", "Settings and Diagnostics"), subtitle: L10n.text("モデルと権限を確認", "Check models and permissions"), arg: "settings"))
        return items
    case "dictionary.search":
        return result["terms"].array.compactMap { term in
            guard let id = term["id"].string, let title = term["canonical"].string else { return nil }
            let subtitle = [term["reading"].string, term["profile"].string, term["status"].string].compactMap { $0 }.joined(separator: " / ")
            return .init(uid: "term-\(id)", title: title, subtitle: subtitle, arg: id)
        }
    case "history.list":
        return result["sessions"].array.compactMap { session in
            guard let id = session["session_id"].string, let text = session["text"].string else { return nil }
            return .init(uid: id, title: text, subtitle: session["created_at"].string ?? "", arg: id)
        }
    case "profile.list":
        var items = [AlfredItem(uid: "auto", title: L10n.text("自動選択", "Automatic"), subtitle: L10n.text("アプリに応じた辞書を使います", "Use the dictionary for each app"), arg: "__auto__")]
        items += result["profiles"].array.compactMap { profile in
            guard let name = profile.string else { return nil }
            return .init(uid: name, title: name, subtitle: L10n.text("辞書プロファイル", "Dictionary profile"), arg: name)
        }
        return items
    default: return []
    }
}

func run() throws {
    var args = Array(CommandLine.arguments.dropFirst())
    if args.isEmpty || args.contains("--help") {
        print(usage)
        return
    }
    let group = args.removeFirst()
    let command = group == "health" ? "" : (args.isEmpty ? "" : args.removeFirst())
    var method = command.isEmpty ? group : "\(group).\(command.replacingOccurrences(of: "-", with: "_"))"
    if method == "dictionary.add" { method = "dictionary.upsert" }
    let permitted = [
        "health", "record.start", "record.stop", "record.toggle", "record.cancel", "record.status", "record.deliver",
        "session.get", "session.wait", "session.claim_result", "backend.list", "backend.select", "lexicon.status",
        "dictionary.search", "dictionary.upsert", "dictionary.disable", "dictionary.confirm",
        "history.list", "history.get", "history.copy", "profile.list", "profile.select",
        "correction.submit", "correction.revert", "ui.settings", "ui.dictionary", "ui.add", "ui.correction",
    ]
    guard permitted.contains(method) else { throw RPCError("INVALID_ARGUMENT", L10n.text("不明なコマンドです。voice-cli --help を参照してください。", "Unknown command. See voice-cli --help.")) }

    var params: [String: String] = [:]
    var format = "json"
    var autoDelivery = true
    var timeout: Double = 20
    while !args.isEmpty {
        let option = args.removeFirst()
        switch option {
        case "--no-delivery": autoDelivery = false
        case "--stdin":
            var data = Data()
            while data.count < 65_537,
                  let chunk = try FileHandle.standardInput.read(upToCount: 65_537 - data.count), !chunk.isEmpty {
                data.append(chunk)
            }
            guard data.count <= 65_536, let text = String(data: data, encoding: .utf8) else {
                throw RPCError("INVALID_ARGUMENT", L10n.text("標準入力は 64 KiB 以内の UTF-8 で指定してください。", "Provide standard input as UTF-8 within 64 KiB."))
            }
            params[method == "dictionary.confirm" ? "changes" : "corrected_text"] = text
        case "--format", "--timeout", "--id", "--session", "--session-id", "--query", "--bundle-id",
             "--backend-id", "--profile", "--word", "--reading", "--alias", "--misrecognition", "--kind", "--limit", "--cursor", "--mode":
            guard !args.isEmpty else { throw RPCError("INVALID_ARGUMENT", L10n.text("オプションの値がありません。", "Missing option value.")) }
            let value = args.removeFirst()
            if option == "--format" {
                guard ["json", "alfred", "text", "alfred-action"].contains(value) else { throw RPCError("INVALID_ARGUMENT", L10n.text("不明な出力形式です。", "Unknown output format.")) }
                format = value
            } else if option == "--timeout" {
                let seconds = value.hasSuffix("s") ? String(value.dropLast()) : value
                guard let duration = Double(seconds), (0.1...120).contains(duration) else {
                    throw RPCError("INVALID_ARGUMENT", L10n.text("--timeout は 0.1〜120 秒で指定してください。", "--timeout must be between 0.1 and 120 seconds."))
                }
                timeout = duration
            } else {
                let key: String
                if option == "--session" || (option == "--id" && ["session", "record", "history"].contains(group)) {
                    key = "session_id"
                } else {
                    key = option.dropFirst(2).replacingOccurrences(of: "-", with: "_")
                }
                params[key] = value
            }
        default: throw RPCError("INVALID_ARGUMENT", L10n.text("不明なオプションです。", "Unknown option."))
        }
    }
    if params["profile"] == "__auto__" { params["profile"] = "" }
    let useAlfred = format == "alfred-action"
    if useAlfred, ["record.start", "record.toggle"].contains(method) {
        params["alfred_paste"] = "true"
    }
    var result: JSON
    if method == "session.wait" {
        guard let id = params["session_id"] else { throw RPCError("INVALID_ARGUMENT", L10n.text("セッション ID を指定してください。", "Specify a session ID.")) }
        result = try waitForSession(id, timeout: timeout)
    } else {
        let canLaunch = ["ui", "dictionary", "history", "profile"].contains(group)
            || ["record.start", "record.toggle", "record.status"].contains(method)
        result = try invoke(method, params, launchIfNeeded: canLaunch)
    }
    if autoDelivery, result["action"].string == "start", let id = result["session_id"].string {
        result = try waitForRecording(id, timeout: timeout)
    }
    if autoDelivery, ["record.toggle", "record.stop"].contains(method), result["action"].string == "stop",
       let id = result["session_id"].string {
        _ = try waitForSession(id, timeout: timeout)
        var delivery = ["session_id": id, "automatic": "true"]
        if useAlfred { delivery["alfred_paste"] = "true" }
        result = try invoke("record.deliver", delivery)
    }

    switch format {
    case "alfred-action":
        if result["action"].string == "permission_required", let message = result["message"].string {
            try output(AlfredAction("notice", message))
            return
        }
        switch result["delivery"].string {
        case "alfred_paste":
            guard let text = result["text"].string, !text.isEmpty else {
                throw RPCError("INTERNAL_ERROR", L10n.text("貼り付け用の文字起こしがありません。", "There is no transcription to paste."))
            }
            try output(AlfredAction("paste", text))
        case "clipboard":
            let note = result["delivery_note"].string.map { L10n.text("\($0)。", "\($0).") } ?? ""
            let message = note.isEmpty
                ? L10n.text("認識結果をクリップボードへコピーしました。", "Copied the transcription to the clipboard.")
                : L10n.text("認識結果をクリップボードへコピーしました。\(note)", "Copied the transcription to the clipboard. \(note)")
            try output(AlfredAction("notice", message))
        default:
            try output(AlfredAction("none"))
        }
    case "alfred":
        if !["record.status", "dictionary.search", "history.list", "profile.list"].contains(method) {
            throw RPCError("INVALID_ARGUMENT", L10n.text("このコマンドは Alfred の一覧形式に対応していません。", "This command does not support Alfred list format."))
        }
        let items = alfredItems(method, result)
        try output(AlfredItems(items: items.isEmpty ? [.init(uid: nil, title: L10n.text("該当する項目がありません", "No matching items"), subtitle: "", arg: nil)] : items))
    case "text":
        guard let text = result["text"].string else { throw RPCError("INVALID_ARGUMENT", L10n.text("テキスト結果がありません。", "No text result.")) }
        FileHandle.standardOutput.write(Data(text.utf8))
    default: try output(result)
    }
}

do {
    try run()
} catch {
    if let index = CommandLine.arguments.lastIndex(of: "--format") {
        switch CommandLine.arguments.dropFirst(index + 1).first {
        case "alfred":
            try? output(AlfredItems(items: [.init(uid: nil, title: L10n.text("VoiceInput を利用できません", "VoiceInput Is Unavailable"), subtitle: error.localizedDescription, arg: nil)]))
        case "alfred-action":
            try? output(AlfredAction("notice", error.localizedDescription))
        default: break
        }
    }
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
