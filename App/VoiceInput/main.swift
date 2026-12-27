import AppKit
import Darwin
import Foundation

if #available(macOS 26, *) {
    let app = NSApplication.shared
    let delegate = VoiceApp()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
} else {
    FileHandle.standardError.write(Data("AlfredVoiceInput requires macOS 26 or later.\n".utf8))
    exit(1)
}
