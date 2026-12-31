import AppKit
import ApplicationServices
import Carbon
import IOKit.hidsystem
import VoiceCore

enum RecordingShortcut: String, CaseIterable {
    case alfred, rightOption, leftOption, rightCommand, rightControl, rightShift

    var title: String {
        switch self {
        case .alfred: L10n.text("Alfred で設定", "Set in Alfred")
        case .rightOption: L10n.text("右 Option を2回押す", "Double-tap Right Option")
        case .leftOption: L10n.text("左 Option を2回押す", "Double-tap Left Option")
        case .rightCommand: L10n.text("右 Command を2回押す", "Double-tap Right Command")
        case .rightControl: L10n.text("右 Control を2回押す", "Double-tap Right Control")
        case .rightShift: L10n.text("右 Shift を2回押す", "Double-tap Right Shift")
        }
    }

    var modifier: (code: UInt16, mask: UInt, opposite: UInt, flag: NSEvent.ModifierFlags)? {
        switch self {
        case .alfred: return nil
        case .rightOption: return (UInt16(kVK_RightOption), UInt(NX_DEVICERALTKEYMASK), UInt(NX_DEVICELALTKEYMASK), .option)
        case .leftOption: return (UInt16(kVK_Option), UInt(NX_DEVICELALTKEYMASK), UInt(NX_DEVICERALTKEYMASK), .option)
        case .rightCommand: return (UInt16(kVK_RightCommand), UInt(NX_DEVICERCMDKEYMASK), UInt(NX_DEVICELCMDKEYMASK), .command)
        case .rightControl: return (UInt16(kVK_RightControl), UInt(NX_DEVICERCTLKEYMASK), UInt(NX_DEVICELCTLKEYMASK), .control)
        case .rightShift: return (UInt16(kVK_RightShift), UInt(NX_DEVICERSHIFTKEYMASK), UInt(NX_DEVICELSHIFTKEYMASK), .shift)
        }
    }
}

@MainActor
final class ShortcutMonitor {
    private var token: Any?
    private var listening: RecordingShortcut = .alfred
    private var gesture = DoubleTapGesture()
    private let ordinaryModifiers: NSEvent.ModifierFlags = [.option, .command, .control, .shift, .function]

    func configure(_ shortcut: RecordingShortcut, action: @escaping @MainActor () -> Void) {
        reset()
        guard let modifier = shortcut.modifier, AXIsProcessTrusted() else {
            stop()
            return
        }
        if listening == shortcut, token != nil { return }
        stop()
        listening = shortcut
        token = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            // AppKit delivers event-monitor callbacks on the main thread.
            MainActor.assumeIsolated {
                guard let self, self.listening == shortcut else { return }
                let rawFlags = event.modifierFlags.rawValue
                guard event.keyCode == modifier.code, rawFlags & modifier.opposite == 0,
                      event.modifierFlags.intersection(self.ordinaryModifiers).subtracting(modifier.flag).isEmpty,
                      !IsSecureEventInputEnabled() else {
                    self.reset()
                    return
                }
                let keyDownCount = CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown)
                if self.gesture.update(isDown: rawFlags & modifier.mask != 0, at: event.timestamp, keyDownCount: keyDownCount) {
                    // Leave AppKit's input event handler before changing the session or opening the microphone.
                    let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
                    Task { @MainActor [weak self] in
                        guard self?.listening == shortcut, AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
                              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                        action()
                    }
                }
            }
        }
    }

    func reset() {
        gesture.reset()
    }

    func stop() {
        if let token { NSEvent.removeMonitor(token) }
        token = nil
        listening = .alfred
        reset()
    }
}

@available(macOS 26, *)
extension VoiceApp {
    var recordingShortcut: RecordingShortcut {
        RecordingShortcut(rawValue: defaults.string(forKey: "recordingShortcut") ?? "") ?? .alfred
    }

    func configureShortcut() {
        shortcutMonitor.configure(recordingShortcut) { [weak self] in
            self?.toggleFromShortcut()
        }
    }

    private func toggleFromShortcut() {
        do {
            if let active {
                guard active.state == .initializing || active.state == .recording else { return }
                _ = try stop(active)
                active.deliverOnReady = true
            } else {
                let selection = try? SelectionSnapshot.capture(expectedBundle: nil, allowNonText: false)
                _ = try start(bundleID: nil, profile: nil, mode: selection == nil ? .dictation : .edit,
                              capturedSelection: selection)
            }
        } catch let error as RPCError {
            lastFailure = error
            refreshMenu()
        } catch {
            lastFailure = RPCError("INTERNAL_ERROR", L10n.text("ショートカットから録音を切り替えられませんでした。", "Could not toggle recording from the shortcut."))
            refreshMenu()
        }
    }
}
