import AppKit
import VoiceCore

private final class RecordingPanelWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@available(macOS 26, *)
@MainActor
final class RecordingPanel {
    private let panel: RecordingPanelWindow
    private let stateField = NSTextField(labelWithString: "")
    private let previewField = NSTextField(wrappingLabelWithString: "")
    private var state = ""

    init() {
        panel = RecordingPanelWindow(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 68),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = true

        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 10
        panel.contentView = effect

        stateField.font = .systemFont(ofSize: 11, weight: .medium)
        stateField.textColor = .secondaryLabelColor
        stateField.lineBreakMode = .byTruncatingTail
        previewField.font = .systemFont(ofSize: 14)
        previewField.textColor = .labelColor
        previewField.maximumNumberOfLines = 2
        previewField.lineBreakMode = .byTruncatingHead

        let stack = NSStackView(views: [stateField, previewField])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: effect.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -10),
        ])
    }

    func show(state: String, preview: String = "") {
        self.state = state
        stateField.stringValue = state
        previewField.stringValue = Self.tail(preview)
        previewField.isHidden = preview.isEmpty
        position()
        panel.orderFrontRegardless()
    }

    func update(preview: String) {
        previewField.stringValue = Self.tail(preview)
        previewField.isHidden = preview.isEmpty
    }

    func hide() {
        panel.orderOut(nil)
    }

    private func position() {
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.minY + 80
        ))
    }

    private static func tail(_ text: String) -> String {
        String(text.suffix(120))
    }
}
