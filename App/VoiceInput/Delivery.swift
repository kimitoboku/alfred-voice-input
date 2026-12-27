import AppKit
import ApplicationServices
import Carbon
import Foundation
import VoiceCore

@MainActor
struct InputTarget {
    let bundleID: String
    let pid: pid_t
    private let originalField: Field?
    private let startedInSecureInput: Bool

    private struct Field {
        let element: AXUIElement
        let role: String
    }

    enum Failure: String {
        case disabled, focusChanged, appUnavailable, fieldUnavailable
        case secureInput, terminal, unsupportedField, writeFailed

        var message: String {
            switch self {
            case .disabled: L10n.text("自動貼り付けが無効です", "Automatic pasting is disabled")
            case .focusChanged: L10n.text("録音開始時の入力先から移動しました", "Focus moved from the original input field")
            case .appUnavailable: L10n.text("録音開始時のアプリを確認できませんでした", "Could not find the app where recording started")
            case .fieldUnavailable: L10n.text("録音開始時の入力欄を確認できませんでした", "Could not find the input field where recording started")
            case .secureInput: L10n.text("セキュア入力中は直接挿入できません", "Direct insertion is unavailable during secure input")
            case .terminal: L10n.text("ターミナルではクリップボードへコピーします", "Copied to the clipboard for terminals")
            case .unsupportedField: L10n.text("この入力欄は直接挿入に対応していません", "This input field does not support direct insertion")
            case .writeFailed: L10n.text("入力欄が文字の挿入を受け付けませんでした", "The input field rejected the text insertion")
            }
        }
    }

    private static let terminalIDs: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty",
        "org.alacritty", "com.mitchellh.ghostty", "com.github.wez.wezterm", "co.zeit.hyper",
    ]
    private static let singleLineRoles: Set<String> = ["AXTextField", "AXComboBox", "AXSearchField"]

    static func isAlfred(_ bundleID: String?) -> Bool {
        bundleID?.hasPrefix("com.runningwithcrayons.Alfred") == true
    }

    static func capture(expectedBundle: String?, checkFocusedField: Bool) -> InputTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
              app.processIdentifier != getpid(), !isAlfred(bundle),
              expectedBundle == nil || expectedBundle == bundle else { return nil }
        let pid = app.processIdentifier
        let secureInput = IsSecureEventInputEnabled()
        let field = checkFocusedField && !secureInput && !terminalIDs.contains(bundle) ? focusedField(pid: pid) : nil
        return InputTarget(bundleID: bundle, pid: pid, originalField: field, startedInSecureInput: secureInput)
    }

    private static func focusedField(pid: pid_t) -> Field? {
        guard !IsSecureEventInputEnabled() else { return nil }
        if #unavailable(macOS 27.3), !AXIsProcessTrusted() { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let value = attribute(kAXFocusedUIElementAttribute, of: app),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = unsafeDowncast(value, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.25)

        var subrole: CFTypeRef?
        let subroleStatus = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        guard let role = attribute(kAXRoleAttribute, of: element) as? String,
              singleLineRoles.contains(role) || role == "AXTextArea",
              [.success, .noValue, .attributeUnsupported].contains(subroleStatus),
              subrole as? String != "AXSecureTextField" else { return nil }
        return Field(element: element, role: role)
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func writable(_ name: String, of element: AXUIElement) -> Bool {
        var writable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, name as CFString, &writable) == .success && writable.boolValue
    }

    static func copy(_ text: String) throws {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        let board = NSPasteboard.general
        board.clearContents()
        guard board.writeObjects([item]) else {
            throw RPCError("INTERNAL_ERROR", L10n.text("クリップボードへコピーできませんでした。", "Could not copy to the clipboard."))
        }
    }

    func applicationPasteFailure() -> Failure? {
        if Self.terminalIDs.contains(bundleID) { return .terminal }
        if startedInSecureInput || IsSecureEventInputEnabled() { return .secureInput }
        return frontmostMatches() ? nil : .focusChanged
    }

    /// Returns a reason to copy instead. A nil result means the AX write succeeded.
    func insertIfSafe(_ text: String) -> Failure? {
        if let reason = applicationPasteFailure() { return reason }
        guard let originalField else { return .fieldUnavailable }
        guard let current = Self.focusedField(pid: pid), CFEqual(originalField.element, current.element),
              frontmostMatches(), !IsSecureEventInputEnabled() else { return .focusChanged }
        let element = current.element

        if Self.writable(kAXSelectedTextAttribute, of: element) {
            let result = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
            if result == .success { return nil }
            // A timeout could mean the request was applied. Do not retry as another write.
            if result != .attributeUnsupported && result != .notImplemented { return .writeFailed }
        }
        return replaceTextValue(in: current, with: text)
    }

    private func frontmostMatches() -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        return app.processIdentifier == pid && app.bundleIdentifier == bundleID
    }

    private func replaceTextValue(in field: Field, with text: String) -> Failure? {
        let element = field.element
        guard Self.writable(kAXValueAttribute, of: element),
              let value = Self.attribute(kAXValueAttribute, of: element) as? String,
              // Avoid replacing a nonempty rich text document through a plain-string setter.
              Self.singleLineRoles.contains(field.role) || value.isEmpty,
              let selection = Self.attribute(kAXSelectedTextRangeAttribute, of: element),
              CFGetTypeID(selection) == AXValueGetTypeID() else { return .unsupportedField }
        var range = CFRange()
        guard AXValueGetValue(unsafeDowncast(selection, to: AXValue.self), .cfRange, &range),
              let edit = TextInsertion.replacing(NSRange(location: range.location, length: range.length), in: value, with: text) else {
            return .unsupportedField
        }
        guard frontmostMatches(), !IsSecureEventInputEnabled(),
              let current = Self.focusedField(pid: pid), CFEqual(element, current.element),
              Self.attribute(kAXValueAttribute, of: element) as? String == value,
              let currentSelection = Self.attribute(kAXSelectedTextRangeAttribute, of: element),
              CFEqual(selection, currentSelection), frontmostMatches(), !IsSecureEventInputEnabled() else {
            return .focusChanged
        }
        guard AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, edit.value as CFString) == .success else {
            return .writeFailed
        }
        var caret = CFRange(location: edit.caret.location, length: 0)
        if let caretValue = AXValueCreate(.cfRange, &caret) {
            _ = AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, caretValue)
        }
        return nil
    }
}
