// swift-tools-version: 6.2
import Foundation
import PackageDescription

// The earlier deployment target lets model-independent tests run on macOS 15.
let deployment: SupportedPlatform.MacOSVersion = ProcessInfo.processInfo.environment["VOICE_INPUT_RELEASE_BUILD"] == "1" ? .v26 : .v15

let package = Package(
    name: "VoiceInput",
    platforms: [.macOS(deployment)],
    products: [
        .executable(name: "VoiceInput", targets: ["VoiceInput"]),
        .executable(name: "voice-cli", targets: ["VoiceCLI"]),
    ],
    targets: [
        .target(name: "VoiceCore"),
        .target(name: "VoiceIPC", dependencies: ["VoiceCore"]),
        .target(name: "VoiceSpeech", dependencies: ["VoiceCore"], swiftSettings: [.enableExperimentalFeature("NonescapableTypes")]),
        .target(name: "VoiceDictionary", dependencies: ["VoiceCore"], linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "VoiceCorrection", dependencies: ["VoiceDictionary", "VoiceCore"]),
        .executableTarget(name: "VoiceCLI", dependencies: ["VoiceCore", "VoiceIPC"]),
        .executableTarget(name: "VoiceInput", dependencies: ["VoiceCore", "VoiceIPC", "VoiceSpeech", "VoiceDictionary", "VoiceCorrection"], path: "App/VoiceInput"),
        .testTarget(name: "VoiceCoreTests", dependencies: ["VoiceCore"]),
        .testTarget(name: "VoiceSpeechTests", dependencies: ["VoiceSpeech", "VoiceCore"]),
        .testTarget(name: "VoiceCorrectionTests", dependencies: ["VoiceCorrection", "VoiceDictionary", "VoiceCore"]),
        .testTarget(name: "VoiceIPCTests", dependencies: ["VoiceCore", "VoiceIPC"]),
        .testTarget(name: "VoiceDictionaryTests", dependencies: ["VoiceDictionary"]),
    ]
)
