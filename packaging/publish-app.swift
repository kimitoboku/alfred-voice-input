// Publish a signed bundle from a staging directory on the same volume.
import Darwin
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

guard CommandLine.arguments.count == 3 else { fail("Usage: publish-app.swift <staged app> <destination app>") }
let source = CommandLine.arguments[1]
let destination = CommandLine.arguments[2]
let expectedID = "com.kimitoboku.VoiceInput"
guard Bundle(path: source)?.bundleIdentifier == expectedID else {
    fail("Unexpected app identifier: \(source)")
}

var status = stat()
let options: UInt32
if lstat(destination, &status) == 0 {
    guard status.st_mode & S_IFMT == S_IFDIR, Bundle(path: destination)?.bundleIdentifier == expectedID else {
        fail("Refusing to replace an unrelated item: \(destination)")
    }
    options = UInt32(RENAME_SWAP)
} else if errno == ENOENT {
    options = UInt32(RENAME_EXCL)
} else {
    fail("Could not inspect \(destination): \(String(cString: strerror(errno)))")
}

guard renameatx_np(AT_FDCWD, source, AT_FDCWD, destination, options) == 0 else {
    fail("Could not publish \(destination): \(String(cString: strerror(errno)))")
}
