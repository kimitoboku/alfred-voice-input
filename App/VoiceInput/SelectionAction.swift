import AppKit
import ApplicationServices
import Carbon
import Foundation
import VoiceCore

@MainActor
final class SelectionSnapshot {
    let bundleID: String
    let pid: pid_t
    let element: AXUIElement
    let range: CFRange?
    let selectedText: String

    private init(bundleID: String, pid: pid_t, element: AXUIElement, range: CFRange?, selectedText: String) {
        self.bundleID = bundleID
        self.pid = pid
        self.element = element
        self.range = range
        self.selectedText = selectedText
    }

    static func capture(expectedBundle: String?, allowNonText: Bool) throws -> SelectionSnapshot {
        guard AXIsProcessTrusted() else {
            throw RPCError("ACCESSIBILITY_REQUIRED", L10n.text(
                "選択テキストの編集にはアクセシビリティの許可が必要です。設定画面の「権限」で許可してください。",
                "Accessibility permission is required for selection commands. Allow it under Permissions in Settings."
            ))
        }
        guard let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
              app.processIdentifier != getpid(), !InputTarget.isAlfred(bundle),
              expectedBundle == nil || expectedBundle == bundle else {
            throw RPCError("SELECTION_UNAVAILABLE", L10n.text(
                "前面のアプリから選択テキストを取得できませんでした。",
                "Could not read the selection from the frontmost app."
            ))
        }
        guard !IsSecureEventInputEnabled() else {
            throw RPCError("SECURE_INPUT", L10n.text(
                "セキュア入力中は選択テキストを使えません。",
                "Selection commands are unavailable during secure input."
            ))
        }
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        guard let focusedValue = attribute(kAXFocusedUIElementAttribute, of: appElement),
              CFGetTypeID(focusedValue) == AXUIElementGetTypeID() else {
            throw RPCError("SELECTION_UNAVAILABLE", L10n.text(
                "選択テキストを取得できませんでした。",
                "Could not read the selected text."
            ))
        }
        let element = unsafeDowncast(focusedValue, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.25)
        var subrole: CFTypeRef?
        let subroleStatus = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        guard subroleStatus != .success || subrole as? String != "AXSecureTextField" else {
            throw RPCError("SECURE_INPUT", L10n.text(
                "セキュア入力欄では選択テキストを使えません。",
                "Selection commands are unavailable in secure text fields."
            ))
        }
        if !allowNonText, let role = attribute(kAXRoleAttribute, of: element) as? String {
            let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
            guard textRoles.contains(role) else {
                throw RPCError("SELECTION_UNAVAILABLE", L10n.text(
                    "この要素の選択テキストは編集できません。",
                    "The selection in this element cannot be edited."
                ))
            }
        }
        var textValue: CFTypeRef?
        let textStatus = AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &textValue)
        guard textStatus == .success, let selected = textValue as? String, !selected.isEmpty else {
            let message = textStatus == .success
                ? L10n.text("テキストを選択してから録音を開始してください。", "Select text before starting the recording.")
                : L10n.text("選択テキストを取得できませんでした。", "Could not read the selected text.")
            throw RPCError(textStatus == .success ? "NO_SELECTION" : "SELECTION_UNAVAILABLE", message)
        }
        guard !selected.contains("\0"), selected.utf8.count <= 1_600 else {
            throw RPCError("SELECTION_TOO_LONG", L10n.text(
                "選択テキストが長すぎます（1,600 バイト以内）。",
                "The selected text is too long (maximum 1,600 bytes)."
            ))
        }
        var rangeValue: CFRange?
        if let selection = attribute(kAXSelectedTextRangeAttribute, of: element),
           CFGetTypeID(selection) == AXValueGetTypeID() {
            var parsed = CFRange()
            if AXValueGetValue(unsafeDowncast(selection, to: AXValue.self), .cfRange, &parsed) {
                rangeValue = parsed
            }
        }
        return SelectionSnapshot(bundleID: bundle, pid: pid, element: element, range: rangeValue, selectedText: selected)
    }

    /// Writes only when the original element, selection range, and text still match.
    func writeIfSafe(_ text: String) -> Bool {
        guard let range, !IsSecureEventInputEnabled() else { return false }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier == pid, app.bundleIdentifier == bundleID else { return false }
        guard let focusedValue = Self.attribute(kAXFocusedUIElementAttribute, of: AXUIElementCreateApplication(pid)),
              CFGetTypeID(focusedValue) == AXUIElementGetTypeID() else { return false }
        let current = unsafeDowncast(focusedValue, to: AXUIElement.self)
        guard CFEqual(element, current),
              let currentText = Self.attribute(kAXSelectedTextAttribute, of: element) as? String,
              currentText == selectedText,
              let currentRangeValue = Self.attribute(kAXSelectedTextRangeAttribute, of: element),
              CFGetTypeID(currentRangeValue) == AXValueGetTypeID() else { return false }
        var currentRange = CFRange()
        guard AXValueGetValue(unsafeDowncast(currentRangeValue, to: AXValue.self), .cfRange, &currentRange),
              currentRange.location == range.location, currentRange.length == range.length else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
