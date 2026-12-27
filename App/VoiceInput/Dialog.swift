import AppKit
import SwiftUI

@MainActor
final class VoiceDialog: NSObject, NSWindowDelegate {
    private let window = NSWindow()
    private var response: CheckedContinuation<Int, Never>?

    init(title: String, detail: String, buttons: [String], accessory: NSView?) {
        super.init()
        accessory?.layoutSubtreeIfNeeded()
        let size = accessory.map {
            NSSize(width: ceil(max($0.frame.width, $0.fittingSize.width)),
                   height: ceil(max($0.frame.height, $0.fittingSize.height)))
        } ?? .zero

        window.title = title
        window.styleMask = [.titled, .closable, .resizable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentViewController = NSHostingController(
            rootView: DialogContent(detail: detail, buttons: buttons, accessory: accessory, accessorySize: size) { [weak self] index in
                self?.finish(index)
            }
        )
        let width = max(440, size.width + 48)
        let detailLabel = NSTextField(wrappingLabelWithString: detail)
        let detailHeight = detailLabel.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width - 48, height: 1_000)).height ?? 56
        let height = min(650, max(145, detailHeight + size.height + 115))
        window.contentMinSize = NSSize(width: width, height: 140)
        window.setContentSize(NSSize(width: width, height: height))
        window.center()
    }

    func run() async -> Int {
        await withCheckedContinuation { continuation in
            response = continuation
            show()
        }
    }

    func show() {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func finish(_ index: Int) {
        let continuation = response
        response = nil
        window.close()
        continuation?.resume(returning: index)
    }

    func windowWillClose(_ notification: Notification) {
        response?.resume(returning: -1)
        response = nil
    }
}

private struct DialogAccessory: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

private struct DialogContent: View {
    let detail: String
    let buttons: [String]
    let accessory: NSView?
    let accessorySize: NSSize
    let select: (Int) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !detail.isEmpty {
                        Text(detail).frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let accessory {
                        DialogAccessory(view: accessory)
                            .frame(width: accessorySize.width, height: accessorySize.height)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(24)
            }
            Divider()
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                ForEach(Array(buttons.indices.reversed()), id: \.self) { index in
                    if index == 0 {
                        Button(buttons[index]) { select(index) }
                            .keyboardShortcut(.defaultAction)
                    } else if ["キャンセル", "Cancel", "戻る", "Back", "見送る", "Skip"].contains(buttons[index]) {
                        Button(buttons[index], role: .cancel) { select(index) }
                            .keyboardShortcut(.cancelAction)
                    } else {
                        Button(buttons[index]) { select(index) }
                    }
                }
            }
            .padding(14)
        }
        .background(.background)
    }
}

@available(macOS 26, *)
extension VoiceApp {
    func showAlert(title: String, detail: String, buttons: [String] = ["OK"], accessory: NSView? = nil) async -> Int {
        if let currentDialog {
            currentDialog.show()
            return -1
        }
        let returnWindow = NSApp.keyWindow
        let dialog = VoiceDialog(title: title, detail: detail, buttons: buttons, accessory: accessory)
        currentDialog = dialog
        defer {
            currentDialog = nil
            if let returnWindow, returnWindow.isVisible {
                returnWindow.makeKeyAndOrderFront(nil)
            }
        }
        return await dialog.run()
    }
}
