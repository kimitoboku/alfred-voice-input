import CryptoKit
import Foundation
import Speech
import VoiceDictionary

@available(macOS 26, *)
@MainActor
final class CustomLexicon {
    struct Snapshot {
        let key: String
        let localeIdentifier: String
        let terms: [DictionaryStore.Term]

        init(profile: String, revision: Int, localeIdentifier: String, terms: [DictionaryStore.Term]) {
            self.localeIdentifier = Locale(identifier: localeIdentifier).identifier(.bcp47)
            let data = Data("1|\(self.localeIdentifier)|\(revision)|\(profile)|\(ProcessInfo.processInfo.operatingSystemVersionString)".utf8)
            key = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            self.terms = terms
        }
    }

    private let directory: URL
    private var build: Task<Void, Never>?
    private var pending: Snapshot?
    private var buildingKey: String?
    private var failedKey: String?

    init(directory: URL) {
        self.directory = directory
    }

    var status: String {
        if build != nil { return "building" }
        if failedKey != nil { return "failed" }
        return "idle"
    }

    func ready(_ snapshot: Snapshot) -> SFSpeechLanguageModel.Configuration? {
        let url = directory.appendingPathComponent(snapshot.key, isDirectory: true)
        let configuration = Self.configuration(url)
        guard let main = try? configuration.languageModel.resourceValues(forKeys: [.isRegularFileKey]), main.isRegularFile == true else { return nil }
        return configuration
    }

    func schedule(_ snapshot: Snapshot) {
        guard !snapshot.terms.isEmpty, ready(snapshot) == nil, failedKey != snapshot.key,
              buildingKey != snapshot.key else { return }
        pending = snapshot
        if build != nil { return }
        buildingKey = snapshot.key
        build = Task {
            defer {
                build = nil
                buildingKey = nil
                if let next = pending {
                    pending = nil
                    schedule(next)
                }
            }
            try? await Task.sleep(for: .seconds(3))
            guard let next = pending else { return }
            pending = nil
            buildingKey = next.key
            do {
                try await compile(next)
                failedKey = nil
            } catch {
                failedKey = next.key
            }
        }
    }

    private func compile(_ snapshot: Snapshot) async throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stage = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: stage) }
        let locale = Locale(identifier: snapshot.localeIdentifier)
        let phonemes = Set(SFCustomLanguageModelData.supportedPhonemes(locale: locale))
        let model = SFCustomLanguageModelData(locale: locale, identifier: "com.kimitoboku.VoiceInput", version: snapshot.key)
        var seen: Set<String> = []
        for term in snapshot.terms where seen.insert(term.canonical).inserted && term.canonical.count <= 80 {
            let score = Int(max(0, min(term.priority, 20))) + min(term.confirmedCount, 20)
            model.insert(phraseCount: .init(phrase: term.canonical, count: 1 + score))
            if let data = term.xsampaJSON?.data(using: .utf8),
               let byLocale = try? JSONDecoder().decode([String: [String]].self, from: data),
               let pronunciation = byLocale.first(where: {
                   Locale(identifier: $0.key).identifier(.bcp47) == snapshot.localeIdentifier
               })?.value, !pronunciation.isEmpty, pronunciation.count <= 64,
               pronunciation.allSatisfy(phonemes.contains) {
                model.insert(term: .init(grapheme: term.canonical, phonemes: [pronunciation.joined(separator: " ")]))
            }
        }
        let trainingData = stage.appendingPathComponent("training.bin")
        try await model.export(to: trainingData)
        try await SFSpeechLanguageModel.prepareCustomLanguageModel(for: trainingData, configuration: Self.configuration(stage), ignoresCache: true)
        try files.removeItem(at: trainingData)
        try files.moveItem(at: stage, to: directory.appendingPathComponent(snapshot.key, isDirectory: true))
    }

    private static func configuration(_ directory: URL) -> SFSpeechLanguageModel.Configuration {
        .init(languageModel: directory.appendingPathComponent("model.bin"),
              vocabulary: directory.appendingPathComponent("vocabulary.bin"), weight: 0.35)
    }
}
