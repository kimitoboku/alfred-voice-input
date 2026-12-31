import Foundation
import NaturalLanguage
import SQLite3
import VoiceCore

/// Persistent local dictionary, session history, and explicit correction store.
///
/// The store owns a single SQLite connection and serializes access internally. It
/// is therefore safe to share between the daemon actor and short-lived CLI
/// requests without exposing the database to Alfred directly.
public final class DictionaryStore: @unchecked Sendable {
    private var database: OpaquePointer?
    private let lock = NSLock()
    /// Statements are finalized at the end of each serialized operation. Keeping
    /// this list here avoids accidentally leaking a statement on an early throw.
    private var preparedStatements: [OpaquePointer] = []

    public init(path: URL) throws {
        let sqlitePath = path.lastPathComponent == ":memory:" ? ":memory:" : path.path
        if sqlitePath != ":memory:" {
            try FileManager.default.createDirectory(
                at: path.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        }
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(sqlitePath, &database, flags, nil) == SQLITE_OK else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "unable to open database"
            if let database { sqlite3_close(database) }
            self.database = nil
            throw DictionaryError.openFailed(message)
        }

        do {
            try withLock { try migrate() }
        } catch {
            sqlite3_close(database)
            database = nil
            throw error
        }
    }

    public convenience init(inMemory: Bool) throws {
        try self.init(path: URL(fileURLWithPath: inMemory ? ":memory:" : Self.defaultDatabaseURL.path))
    }

    private static var defaultDatabaseURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return support.appendingPathComponent("VoiceInput/dictionary.sqlite3")
    }

    deinit {
        if let database { sqlite3_close(database) }
    }

    // MARK: - Public models

    public struct Profile: Codable, Equatable, Sendable {
        public let id: Int64
        public let name: String
        public let enabled: Bool

        public init(id: Int64, name: String, enabled: Bool) {
            self.id = id
            self.name = name
            self.enabled = enabled
        }
    }

    public enum VariantKind: String, Codable, Sendable, CaseIterable {
        case reading
        case alias
        case misrecognition
    }

    public enum VariantMode: String, Codable, Sendable, CaseIterable {
        case suggest
        case scopedAuto = "scoped_auto"
    }

    public struct Variant: Codable, Equatable, Sendable {
        public let id: Int64
        public let termID: Int64
        public let text: String
        public let kind: VariantKind
        public let mode: VariantMode
        public let confirmedCount: Int
        public let enabled: Bool

        public init(
            id: Int64,
            termID: Int64,
            text: String,
            kind: VariantKind,
            mode: VariantMode,
            confirmedCount: Int,
            enabled: Bool
        ) {
            self.id = id
            self.termID = termID
            self.text = text
            self.kind = kind
            self.mode = mode
            self.confirmedCount = confirmedCount
            self.enabled = enabled
        }
    }

    public struct VariantDraft: Codable, Equatable, Sendable {
        public var text: String
        public var kind: VariantKind
        public var mode: VariantMode
        public var enabled: Bool

        public init(text: String, kind: VariantKind = .misrecognition, mode: VariantMode = .suggest, enabled: Bool = true) {
            self.text = text
            self.kind = kind
            self.mode = mode
            self.enabled = enabled
        }
    }

    public struct TermEdit: Codable, Equatable, Sendable {
        public var canonical: String
        public var profile: String
        public var reading: String?
        public var xsampaJSON: String?
        public var priority: Double
        public var pinned: Bool
        public var enabled: Bool
        public var variants: [VariantDraft]

        public init(
            canonical: String,
            profile: String,
            reading: String? = nil,
            xsampaJSON: String? = nil,
            priority: Double = 0,
            pinned: Bool = false,
            enabled: Bool = true,
            variants: [VariantDraft] = []
        ) {
            self.canonical = canonical
            self.profile = profile
            self.reading = reading
            self.xsampaJSON = xsampaJSON
            self.priority = priority
            self.pinned = pinned
            self.enabled = enabled
            self.variants = variants
        }
    }

    public struct Term: Codable, Equatable, Identifiable, Sendable {
        public let id: Int64
        public let canonical: String
        public let lookupKey: String
        public let reading: String?
        public let xsampaJSON: String?
        public let profile: Profile
        public let priority: Double
        public let pinned: Bool
        public let enabled: Bool
        public let confirmedCount: Int
        public let lastConfirmedAt: Date?
        public let variants: [Variant]

        public init(
            id: Int64,
            canonical: String,
            lookupKey: String,
            reading: String?,
            xsampaJSON: String?,
            profile: Profile,
            priority: Double,
            pinned: Bool,
            enabled: Bool,
            confirmedCount: Int,
            lastConfirmedAt: Date?,
            variants: [Variant] = []
        ) {
            self.id = id
            self.canonical = canonical
            self.lookupKey = lookupKey
            self.reading = reading
            self.xsampaJSON = xsampaJSON
            self.profile = profile
            self.priority = priority
            self.pinned = pinned
            self.enabled = enabled
            self.confirmedCount = confirmedCount
            self.lastConfirmedAt = lastConfirmedAt
            self.variants = variants
        }
    }

    public struct TermDraft: Codable, Equatable, Sendable {
        public var canonical: String
        public var profile: String
        public var lookupKey: String?
        public var reading: String?
        public var xsampaJSON: String?
        public var priority: Double
        public var pinned: Bool
        public var enabled: Bool

        public init(
            canonical: String,
            profile: String = "global",
            lookupKey: String? = nil,
            reading: String? = nil,
            xsampaJSON: String? = nil,
            priority: Double = 0,
            pinned: Bool = false,
            enabled: Bool = true
        ) {
            self.canonical = canonical
            self.profile = profile
            self.lookupKey = lookupKey
            self.reading = reading
            self.xsampaJSON = xsampaJSON
            self.priority = priority
            self.pinned = pinned
            self.enabled = enabled
        }
    }

    public struct UpsertResult: Codable, Equatable, Sendable {
        public let term: Term
        public let revision: Int
    }

    public struct CorrectionChange: Codable, Equatable, Sendable {
        public var canonical: String
        public var variant: String
        public var kind: VariantKind
        public var mode: VariantMode
        public var profile: String

        public init(
            canonical: String,
            variant: String,
            kind: VariantKind = .misrecognition,
            mode: VariantMode = .suggest,
            profile: String = "global"
        ) {
            self.canonical = canonical
            self.variant = variant
            self.kind = kind
            self.mode = mode
            self.profile = profile
        }
    }

    public enum CorrectionAutoApproval: Equatable, Sendable {
        case approved(correctionID: Int64, revision: Int)
        case insufficientEvidence
        case manual
    }

    public struct CorrectionProposal: Codable, Equatable, Sendable {
        public let before: String
        public let after: String
        /// UTF-16 offset in the previous transcript.
        public let location: Int
        /// UTF-16 length in the previous transcript.
        public let length: Int

        public init(before: String, after: String, location: Int, length: Int) {
            self.before = before
            self.after = after
            self.location = location
            self.length = length
        }
    }

    public enum CorrectionKind: String, Codable, Sendable, CaseIterable {
        case asr
        case style
        case rewrite
        case overcorrection
    }

    public struct CorrectionSubmission: Codable, Equatable, Sendable {
        public let id: Int64
        public let sessionID: String
        public let beforeText: String
        public let afterText: String
        public let kind: CorrectionKind
        public let proposals: [CorrectionProposal]
        public let status: String

        public init(
            id: Int64,
            sessionID: String,
            beforeText: String,
            afterText: String,
            kind: CorrectionKind,
            proposals: [CorrectionProposal],
            status: String
        ) {
            self.id = id
            self.sessionID = sessionID
            self.beforeText = beforeText
            self.afterText = afterText
            self.kind = kind
            self.proposals = proposals
            self.status = status
        }
    }

    public struct Correction: Codable, Equatable, Sendable {
        public let id: Int64
        public let sessionID: String?
        public let kind: CorrectionKind
        public let beforeText: String
        public let afterText: String
        public let status: String
        public let proposals: [CorrectionProposal]
        public let createdAt: Date

        public init(id: Int64, sessionID: String?, kind: CorrectionKind, beforeText: String, afterText: String, status: String, proposals: [CorrectionProposal], createdAt: Date) {
            self.id = id
            self.sessionID = sessionID
            self.kind = kind
            self.beforeText = beforeText
            self.afterText = afterText
            self.status = status
            self.proposals = proposals
            self.createdAt = createdAt
        }
    }

    public struct SessionDraft: Codable, Equatable, Sendable {
        public var id: String
        public var createdAt: Date
        public var bundleID: String?
        public var backendID: String
        public var modelID: String
        public var osBuild: String?
        public var compiledLexiconID: String?
        public var dictionaryVersion: Int
        public var audioMilliseconds: Int
        public var rawText: String?
        public var finalText: String?
        public var editsJSON: String?
        public var timingsJSON: String?

        public init(
            id: String = UUID().uuidString,
            createdAt: Date = Date(),
            bundleID: String? = nil,
            backendID: String,
            modelID: String,
            osBuild: String? = nil,
            compiledLexiconID: String? = nil,
            dictionaryVersion: Int? = nil,
            audioMilliseconds: Int = 0,
            rawText: String? = nil,
            finalText: String? = nil,
            editsJSON: String? = nil,
            timingsJSON: String? = nil
        ) {
            self.id = id
            self.createdAt = createdAt
            self.bundleID = bundleID
            self.backendID = backendID
            self.modelID = modelID
            self.osBuild = osBuild
            self.compiledLexiconID = compiledLexiconID
            self.dictionaryVersion = dictionaryVersion ?? 0
            self.audioMilliseconds = audioMilliseconds
            self.rawText = rawText
            self.finalText = finalText
            self.editsJSON = editsJSON
            self.timingsJSON = timingsJSON
        }
    }

    public struct Session: Codable, Equatable, Sendable {
        public let id: String
        public let createdAt: Date
        public let bundleID: String?
        public let backendID: String
        public let modelID: String
        public let osBuild: String?
        public let compiledLexiconID: String?
        public let dictionaryVersion: Int
        public let audioMilliseconds: Int
        public let rawText: String?
        public let finalText: String?
        public let editsJSON: String?
        public let timingsJSON: String?

        public init(
            id: String,
            createdAt: Date,
            bundleID: String?,
            backendID: String,
            modelID: String,
            osBuild: String?,
            compiledLexiconID: String?,
            dictionaryVersion: Int,
            audioMilliseconds: Int,
            rawText: String?,
            finalText: String?,
            editsJSON: String?,
            timingsJSON: String?
        ) {
            self.id = id
            self.createdAt = createdAt
            self.bundleID = bundleID
            self.backendID = backendID
            self.modelID = modelID
            self.osBuild = osBuild
            self.compiledLexiconID = compiledLexiconID
            self.dictionaryVersion = dictionaryVersion
            self.audioMilliseconds = audioMilliseconds
            self.rawText = rawText
            self.finalText = finalText
            self.editsJSON = editsJSON
            self.timingsJSON = timingsJSON
        }
    }

    public struct Candidate: Codable, Equatable, Sendable {
        public let termID: Int64
        public let source: String
        public let replacement: String
        public let kind: VariantKind
        public let mode: VariantMode
        public let location: Int
        public let length: Int
        public let profile: String

        public init(
            termID: Int64,
            source: String,
            replacement: String,
            kind: VariantKind,
            mode: VariantMode,
            location: Int,
            length: Int,
            profile: String
        ) {
            self.termID = termID
            self.source = source
            self.replacement = replacement
            self.kind = kind
            self.mode = mode
            self.location = location
            self.length = length
            self.profile = profile
        }
    }

    public struct Export: Codable, Equatable, Sendable {
        public let schemaVersion: Int
        public let terms: [ExportTerm]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case terms
        }

        public init(schemaVersion: Int = 1, terms: [ExportTerm]) {
            self.schemaVersion = schemaVersion
            self.terms = terms
        }
    }

    public struct ExportTerm: Codable, Equatable, Sendable {
        public let canonical: String
        public let readings: [String]
        public let xsampaJSON: String?
        public let profile: String
        public let variants: [ExportVariant]
        public let priority: Double
        public let pinned: Bool
        public let enabled: Bool

        enum CodingKeys: String, CodingKey {
            case canonical, readings, profile, variants, priority, pinned, enabled
            case xsampaJSON = "xsampa_json"
        }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            canonical = try fields.decode(String.self, forKey: .canonical)
            readings = try fields.decodeIfPresent([String].self, forKey: .readings) ?? []
            xsampaJSON = try fields.decodeIfPresent(String.self, forKey: .xsampaJSON)
            profile = try fields.decodeIfPresent(String.self, forKey: .profile) ?? "global"
            variants = try fields.decodeIfPresent([ExportVariant].self, forKey: .variants) ?? []
            priority = try fields.decodeIfPresent(Double.self, forKey: .priority) ?? 0
            pinned = try fields.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
            enabled = try fields.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        }

        public init(
            canonical: String,
            readings: [String],
            xsampaJSON: String?,
            profile: String,
            variants: [ExportVariant],
            priority: Double,
            pinned: Bool,
            enabled: Bool
        ) {
            self.canonical = canonical
            self.readings = readings
            self.xsampaJSON = xsampaJSON
            self.profile = profile
            self.variants = variants
            self.priority = priority
            self.pinned = pinned
            self.enabled = enabled
        }
    }

    public struct ExportVariant: Codable, Equatable, Sendable {
        public let text: String
        public let kind: VariantKind
        public let mode: VariantMode
        public let enabled: Bool

        public init(text: String, kind: VariantKind, mode: VariantMode, enabled: Bool = true) {
            self.text = text
            self.kind = kind
            self.mode = mode
            self.enabled = enabled
        }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            text = try fields.decode(String.self, forKey: .text)
            kind = try fields.decode(VariantKind.self, forKey: .kind)
            mode = try fields.decodeIfPresent(VariantMode.self, forKey: .mode) ?? .suggest
            enabled = try fields.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        }
    }

    public enum ImportStrategy: Sendable {
        case merge
        case skip
        case replace
    }

    public struct ImportResult: Codable, Equatable, Sendable {
        public let importedTerms: Int
        public let importedVariants: Int
        public let revision: Int
    }

    // MARK: - Profiles and terms

    public func profiles(includeDisabled: Bool = false) throws -> [Profile] {
        try withLock {
            let sql = includeDisabled
                ? "SELECT id, name, enabled FROM profiles ORDER BY name COLLATE NOCASE"
                : "SELECT id, name, enabled FROM profiles WHERE enabled = 1 ORDER BY name COLLATE NOCASE"
            let statement = try prepare(sql)
            var result: [Profile] = []
            while try step(statement) {
                result.append(Profile(
                    id: sqlite3_column_int64(statement, 0),
                    name: text(statement, 1),
                    enabled: sqlite3_column_int(statement, 2) != 0
                ))
            }
            return result
        }
    }

    @discardableResult
    public func ensureProfile(name: String, enabled: Bool = true) throws -> Profile {
        try withLock {
            try transaction {
                let profile = try ensureProfileUnlocked(name: name, enabled: enabled)
                return profile
            }
        }
    }

    @discardableResult
    public func upsert(_ draft: TermDraft, adding variants: [VariantDraft] = []) throws -> UpsertResult {
        try withLock {
            try transaction {
                let term = try upsertUnlocked(draft, appendRevision: false).term
                for variant in variants {
                    try validateText(variant.text, field: "variant")
                    try insertVariantUnlocked(termID: term.id, text: variant.text, kind: variant.kind,
                                              mode: variant.mode, sourceCorrectionID: nil, enabled: variant.enabled)
                }
                let revision = try appendRevisionUnlocked(reason: ["action": "term.upsert", "term_id": term.id])
                guard let saved = try termUnlocked(id: term.id) else { throw DictionaryError.notFound("term") }
                return UpsertResult(term: saved, revision: revision)
            }
        }
    }

    @discardableResult
    public func createTerm(_ draft: TermDraft) throws -> UpsertResult {
        try withLock {
            try transaction { try upsertUnlocked(draft, insertOnly: true) }
        }
    }

    /// Atomically creates or replaces a term and all of its editable variants.
    /// This is convenient for Alfred's add screen, where a word and its aliases
    /// are submitted together.
    @discardableResult
    public func upsertEdit(_ edit: TermEdit) throws -> UpsertResult {
        try withLock {
            try transaction { try upsertEditUnlocked(edit) }
        }
    }

    @discardableResult
    public func disableTerm(id: Int64) throws -> Int {
        try setTermEnabled(id: id, enabled: false)
    }

    @discardableResult
    public func setTermEnabled(id: Int64, enabled: Bool) throws -> Int {
        try withLock {
            try transaction {
                guard try scalarInt64("SELECT id FROM terms WHERE id = ?", bindings: [.int(id)]) != nil else {
                    throw DictionaryError.notFound("term \(id)")
                }
                let statement = try prepare("UPDATE terms SET enabled = ?, source_correction_id = NULL WHERE id = ?")
                try bind([.int(enabled ? 1 : 0), .int(id)], to: statement)
                try stepDone(statement)
                return try appendRevisionUnlocked(reason: ["action": enabled ? "term.enable" : "term.disable", "term_id": id])
            }
        }
    }

    @discardableResult
    public func addVariant(
        termID: Int64,
        text: String,
        kind: VariantKind = .misrecognition,
        mode: VariantMode = .suggest
    ) throws -> Int {
        try withLock {
            try transaction {
                try validateText(text, field: "variant")
                guard try scalarInt64("SELECT id FROM terms WHERE id = ?", bindings: [.int(termID)]) != nil else {
                    throw DictionaryError.notFound("term \(termID)")
                }
                let statement = try prepare("""
                    INSERT INTO variants(term_id, variant, kind, mode)
                    VALUES(?, ?, ?, ?)
                    ON CONFLICT(term_id, variant, kind) DO UPDATE SET mode = excluded.mode, enabled = 1
                    """)
                try bind([.int(termID), .text(text), .text(kind.rawValue), .text(mode.rawValue)], to: statement)
                try stepDone(statement)
                return try appendRevisionUnlocked(reason: ["action": "variant.upsert", "term_id": termID])
            }
        }
    }

    public func search(query: String, profile: String? = nil, limit: Int = 40, includeDisabled: Bool = false,
                       includeGlobal: Bool = true, offset: Int = 0) throws -> [Term] {
        try withLock {
            let boundedLimit = max(1, min(limit, 1_000))
            let queryPattern = "%\(escapeLike(query))%"
            var sql = """
                SELECT DISTINCT t.id
                FROM terms t JOIN profiles p ON p.id = t.profile_id
                LEFT JOIN variants v ON v.term_id = t.id AND v.enabled = 1
                WHERE p.enabled = 1
                  AND (lower(t.canonical) LIKE lower(?) ESCAPE '\\'
                    OR lower(t.lookup_key) LIKE lower(?) ESCAPE '\\'
                    OR lower(COALESCE(t.reading, '')) LIKE lower(?) ESCAPE '\\'
                    OR lower(COALESCE(v.variant, '')) LIKE lower(?) ESCAPE '\\')
                """
            var bindings: [Binding] = Array(repeating: .text(queryPattern), count: 4)
            if !includeDisabled { sql += " AND t.enabled = 1" }
            if let profile = profile?.trimmingCharacters(in: .whitespacesAndNewlines), !profile.isEmpty {
                sql += includeGlobal ? " AND lower(p.name) IN (lower(?), 'global')" : " AND p.name = ?"
                bindings.append(.text(profile))
            }
            sql += " ORDER BY t.pinned DESC, t.priority DESC, t.confirmed_count DESC, t.last_confirmed_at DESC, t.canonical COLLATE NOCASE, t.id LIMIT ? OFFSET ?"
            bindings += [.int(Int64(boundedLimit)), .int(Int64(max(0, offset)))]
            let statement = try prepare(sql)
            try bind(bindings, to: statement)
            var result: [Term] = []
            while try step(statement) {
                if let term = try termUnlocked(id: sqlite3_column_int64(statement, 0)) { result.append(term) }
            }
            return result
        }
    }

    public func term(id: Int64) throws -> Term? {
        try withLock { try termUnlocked(id: id) }
    }

    /// Replaces the editable representation of one term in one transaction.
    /// Existing variants are replaced by the supplied list, which makes the
    /// Alfred edit screen deterministic and also permits removing a variant.
    @discardableResult
    public func updateTerm(id: Int64, edit: TermEdit) throws -> UpsertResult {
        try withLock {
            try transaction {
                guard try scalarInt64("SELECT id FROM terms WHERE id = ?", bindings: [.int(id)]) != nil else { throw DictionaryError.notFound("term \(id)") }
                try validateText(edit.canonical, field: "canonical")
                let profile = try ensureProfileUnlocked(name: edit.profile, enabled: true)
                let statement = try prepare("UPDATE terms SET canonical = ?, lookup_key = ?, reading = ?, xsampa_json = ?, profile_id = ?, priority = ?, pinned = ?, enabled = ?, source_correction_id = NULL WHERE id = ?")
                try bind([.text(edit.canonical), .text(normalize(edit.canonical)), .optionalText(edit.reading), .optionalText(edit.xsampaJSON), .int(profile.id), .double(edit.priority), .int(edit.pinned ? 1 : 0), .int(edit.enabled ? 1 : 0), .int(id)], to: statement)
                try stepDone(statement)
                var desired = edit.variants
                if let reading = edit.reading, !reading.isEmpty,
                   !desired.contains(where: { $0.kind == .reading && $0.text == reading }) {
                    desired.append(.init(text: reading, kind: .reading))
                }
                let existing = try variantsUnlocked(termID: id)
                for old in existing where !desired.contains(where: { $0.text == old.text && $0.kind == old.kind }) {
                    let disable = try prepare("UPDATE variants SET enabled = 0 WHERE id = ?")
                    try bind([.int(old.id)], to: disable)
                    try stepDone(disable)
                }
                for variant in desired {
                    try validateText(variant.text, field: "variant")
                    try insertVariantUnlocked(termID: id, text: variant.text, kind: variant.kind, mode: variant.mode, sourceCorrectionID: nil, enabled: variant.enabled)
                }
                let revision = try appendRevisionUnlocked(reason: ["action": "term.edit", "term_id": id])
                guard let term = try termUnlocked(id: id) else { throw DictionaryError.notFound("term \(id)") }
                return UpsertResult(term: term, revision: revision)
            }
        }
    }

    public func setAppProfile(bundleID: String, profile: String?) throws -> Int {
        try withLock {
            try transaction {
                try validateText(bundleID, field: "bundle id")
                if let profile {
                    let record = try ensureProfileUnlocked(name: profile, enabled: true)
                    let clear = try prepare("DELETE FROM app_profiles WHERE bundle_id = ?")
                    try bind([.text(bundleID)], to: clear)
                    try stepDone(clear)
                    let statement = try prepare("INSERT INTO app_profiles(bundle_id, profile_id) VALUES(?, ?) ON CONFLICT(bundle_id, profile_id) DO NOTHING")
                    try bind([.text(bundleID), .int(record.id)], to: statement)
                    try stepDone(statement)
                } else {
                    let statement = try prepare("DELETE FROM app_profiles WHERE bundle_id = ?")
                    try bind([.text(bundleID)], to: statement)
                    try stepDone(statement)
                }
                return try appendRevisionUnlocked(reason: ["action": "app_profile.set", "bundle_id": bundleID])
            }
        }
    }

    public func appProfile(bundleID: String) throws -> String? {
        try withLock {
            let statement = try prepare("SELECT p.name FROM app_profiles a JOIN profiles p ON p.id = a.profile_id WHERE a.bundle_id = ? AND p.enabled = 1 ORDER BY p.name LIMIT 1")
            try bind([.text(bundleID)], to: statement)
            return try step(statement) ? text(statement, 0) : nil
        }
    }

    public func contextTerms(profile: String, limit: Int = 40) throws -> [Term] {
        try withLock {
            try allTermsUnlocked(profile: profile, limit: max(1, min(limit, 200)))
        }
    }

    /// Finds known variants occurring literally in a transcript. Ranges use
    /// UTF-16 offsets, which match NSString and the offsets used by Speech APIs.
    public func candidates(in text: String, profile: String? = nil) throws -> [Candidate] {
        try withLock {
            let terms = try allTermsUnlocked(profile: profile)
            let nsText = text as NSString
            var candidates: [Candidate] = []
            for term in terms {
                for variant in term.variants where variant.enabled && variant.text != term.canonical {
                    var searchRange = NSRange(location: 0, length: nsText.length)
                    while searchRange.length > 0 {
                        let found = nsText.range(of: variant.text, options: [.caseInsensitive], range: searchRange)
                        if found.location == NSNotFound { break }
                        candidates.append(Candidate(termID: term.id, source: variant.text, replacement: term.canonical, kind: variant.kind, mode: variant.mode, location: found.location, length: found.length, profile: term.profile.name))
                        let next = found.location + max(found.length, 1)
                        if next >= nsText.length { break }
                        searchRange = NSRange(location: next, length: nsText.length - next)
                    }
                }
            }
            return candidates.sorted { ($0.location, $0.length) < ($1.location, $1.length) }
        }
    }

    // MARK: - Sessions and history

    @discardableResult
    public func createSession(_ draft: SessionDraft) throws -> Session {
        try withLock {
            try transaction {
                try validateText(draft.id, field: "session id")
                let version = draft.dictionaryVersion == 0 ? try currentRevisionUnlocked() : draft.dictionaryVersion
                let statement = try prepare("""
                    INSERT INTO sessions(id, created_at, bundle_id, backend_id, model_id, os_build, compiled_lexicon_id, dictionary_version, audio_ms, raw_text, final_text, edits_json, timings_json)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """)
                try bind([.text(draft.id), .text(dateString(draft.createdAt)), .optionalText(draft.bundleID), .text(draft.backendID), .text(draft.modelID), .optionalText(draft.osBuild), .optionalText(draft.compiledLexiconID), .int(Int64(version)), .int(Int64(max(0, draft.audioMilliseconds))), .optionalText(draft.rawText), .optionalText(draft.finalText), .optionalText(draft.editsJSON), .optionalText(draft.timingsJSON)], to: statement)
                try stepDone(statement)
                guard let session = try sessionUnlocked(id: draft.id) else { throw DictionaryError.notFound("session \(draft.id)") }
                return session
            }
        }
    }

    @discardableResult
    public func updateSession(
        id: String,
        rawText: String? = nil,
        finalText: String? = nil,
        audioMilliseconds: Int? = nil,
        editsJSON: String? = nil,
        timingsJSON: String? = nil
    ) throws -> Session {
        try withLock {
            try transaction {
                guard let old = try sessionUnlocked(id: id) else { throw DictionaryError.notFound("session \(id)") }
                let statement = try prepare("""
                    UPDATE sessions SET raw_text = ?, final_text = ?, audio_ms = ?, edits_json = ?, timings_json = ? WHERE id = ?
                    """)
                try bind([.optionalText(rawText ?? old.rawText), .optionalText(finalText ?? old.finalText), .int(Int64(max(0, audioMilliseconds ?? old.audioMilliseconds))), .optionalText(editsJSON ?? old.editsJSON), .optionalText(timingsJSON ?? old.timingsJSON), .text(id)], to: statement)
                try stepDone(statement)
                guard let session = try sessionUnlocked(id: id) else { throw DictionaryError.notFound("session \(id)") }
                return session
            }
        }
    }

    public func session(id: String) throws -> Session? {
        try withLock { try sessionUnlocked(id: id) }
    }

    public func history(limit: Int = 50, before: Date? = nil, since: Date? = nil,
                        matching query: String? = nil, offset: Int = 0) throws -> [Session] {
        try withLock {
            var sql = "SELECT id FROM sessions WHERE 1 = 1"
            var bindings: [Binding] = []
            if let before {
                sql += " AND created_at < ?"
                bindings.append(.text(dateString(before)))
            }
            if let since {
                sql += " AND created_at >= ?"
                bindings.append(.text(dateString(since)))
            }
            if let query {
                sql += " AND final_text != '' AND lower(final_text) LIKE lower(?) ESCAPE '\\'"
                bindings.append(.text("%\(escapeLike(query))%"))
            }
            sql += " ORDER BY created_at DESC, id DESC LIMIT ? OFFSET ?"
            bindings += [.int(Int64(max(1, min(limit, 1_000)))), .int(Int64(max(0, offset)))]
            let statement = try prepare(sql)
            try bind(bindings, to: statement)
            var result: [Session] = []
            while try step(statement) {
                if let session = try sessionUnlocked(id: text(statement, 0)) { result.append(session) }
            }
            return result
        }
    }

    public func deleteSession(id: String) throws {
        let deleted = try withLock {
            try transaction {
                let scrub = try prepare("""
                    UPDATE corrections SET before_text = '', after_text = '', proposed_changes_json = '[]', session_id = NULL
                    WHERE session_id = ?
                    """)
                try bind([.text(id)], to: scrub)
                try stepDone(scrub)
                let statement = try prepare("DELETE FROM sessions WHERE id = ?")
                try bind([.text(id)], to: statement)
                try stepDone(statement)
                return sqlite3_changes(database)
            }
        }
        checkpointAfterDeletion(deleted)
    }

    @discardableResult
    public func deleteHistory(olderThan date: Date) throws -> Int {
        let deleted = try withLock {
            try transaction {
                let scrub = try prepare("""
                    UPDATE corrections SET before_text = '', after_text = '', proposed_changes_json = '[]', session_id = NULL
                    WHERE session_id IN (SELECT id FROM sessions WHERE created_at < ?)
                    """)
                try bind([.text(dateString(date))], to: scrub)
                try stepDone(scrub)
                let statement = try prepare("DELETE FROM sessions WHERE created_at < ?")
                try bind([.text(dateString(date))], to: statement)
                try stepDone(statement)
                return Int(sqlite3_changes(database))
            }
        }
        checkpointAfterDeletion(Int32(deleted))
        return deleted
    }

    private func checkpointAfterDeletion(_ deleted: Int32) {
        if deleted > 0 {
            _ = withLock { sqlite3_wal_checkpoint_v2(database, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil) }
        }
    }

    // MARK: - Explicit corrections and learning

    public func submitCorrection(
        sessionID: String,
        correctedText: String,
        kind: CorrectionKind = .asr
    ) throws -> CorrectionSubmission {
        try withLock {
            try transaction {
                guard !correctedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      correctedText.utf8.count <= 65_536, !correctedText.contains("\0") else {
                    throw DictionaryError.invalidArgument(L10n.text("訂正文が空か、長すぎます", "Corrected text is empty or too long"))
                }
                guard let session = try sessionUnlocked(id: sessionID) else { throw DictionaryError.notFound("session \(sessionID)") }
                let before = session.finalText ?? session.rawText ?? ""
                let proposals = kind == .asr || kind == .style ? diff(before: before, after: correctedText) : []
                let proposalsJSON = try encodeJSON(proposals)
                let statement = try prepare("""
                    INSERT INTO corrections(session_id, kind, before_text, after_text, status, proposed_changes_json, created_at)
                    VALUES(?, ?, ?, ?, 'pending', ?, ?)
                    """)
                try bind([.text(sessionID), .text(kind.rawValue), .text(before), .text(correctedText), .text(proposalsJSON), .text(dateString(Date()))], to: statement)
                try stepDone(statement)
                let id = sqlite3_last_insert_rowid(database)
                return CorrectionSubmission(id: id, sessionID: sessionID, beforeText: before, afterText: correctedText, kind: kind, proposals: proposals, status: "pending")
            }
        }
    }

    public func correction(id: Int64) throws -> Correction? {
        try withLock { try correctionRecordUnlocked(id: id) }
    }

    public func pendingCorrections(limit: Int = 50) throws -> [Correction] {
        try withLock {
            let statement = try prepare("SELECT id FROM corrections WHERE status = 'pending' ORDER BY created_at DESC LIMIT ?")
            try bind([.int(Int64(max(1, min(limit, 1_000))))], to: statement)
            var result: [Correction] = []
            while try step(statement) {
                if let correction = try correctionRecordUnlocked(id: sqlite3_column_int64(statement, 0)) { result.append(correction) }
            }
            return result
        }
    }

    @discardableResult
    public func confirmCorrection(id: Int64, changes: [CorrectionChange]) throws -> Int {
        try withLock {
            try transaction {
                try confirmCorrectionUnlocked(id: id, changes: changes)
            }
        }
    }

    public func autoApproveCorrection(id: Int64, change: CorrectionChange) throws -> CorrectionAutoApproval {
        try withLock {
            try transaction {
                guard let correction = try correctionRecordUnlocked(id: id) else { throw DictionaryError.notFound("correction \(id)") }
                if correction.status == "confirmed" {
                    return .approved(correctionID: id, revision: try currentRevisionUnlocked())
                }
                if correction.status == "reverted" || correction.status == "rejected" {
                    return .manual
                }
                guard correction.status == "pending" else { return .manual }
                guard change.mode == .suggest,
                      correction.proposals.contains(where: { $0.before == change.variant && $0.after == change.canonical }) else {
                    throw DictionaryError.invalidArgument(L10n.text("承認できる訂正候補がありません", "No correction candidates can be approved"))
                }
                guard let sessionID = correction.sessionID,
                      let session = try sessionUnlocked(id: sessionID),
                      let bundleID = session.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !bundleID.isEmpty else {
                    return .manual
                }
                let normalizedVariant = normalize(change.variant)
                let normalizedCanonical = normalize(change.canonical)
                guard try hasAutoApprovalEvidenceUnlocked(
                    correctionID: id,
                    sessionID: sessionID,
                    bundleID: bundleID,
                    normalizedVariant: normalizedVariant,
                    normalizedCanonical: normalizedCanonical
                ) else {
                    return .insufficientEvidence
                }
                let targetIDs = try scalarInt64s(
                    "SELECT t.id FROM terms t JOIN profiles p ON p.id = t.profile_id WHERE t.lookup_key = ? AND p.name = 'global' AND t.enabled = 1 AND p.enabled = 1",
                    bindings: [.text(normalizedCanonical)]
                )
                guard targetIDs.count == 1 else { return .manual }
                guard let target = try termUnlocked(id: targetIDs[0]) else { return .manual }
                let targetReadings = registeredReadings(for: target)
                guard !targetReadings.isEmpty else { return .manual }
                let activeTerms = try allTermsUnlocked(profile: nil)
                for other in activeTerms where other.id != target.id {
                    if !targetReadings.isDisjoint(with: registeredReadings(for: other)) {
                        return .manual
                    }
                }
                for other in activeTerms where other.id != target.id {
                    if normalize(other.canonical) == normalizedVariant { return .manual }
                    if other.variants.contains(where: { $0.enabled && normalize($0.text) == normalizedVariant }) {
                        return .manual
                    }
                }
                if target.variants.contains(where: { !$0.enabled && normalize($0.text) == normalizedVariant }) {
                    return .manual
                }
                var confirmedChange = change
                confirmedChange.kind = .misrecognition
                confirmedChange.mode = .suggest
                confirmedChange.profile = "global"
                let revision = try confirmCorrectionUnlocked(id: id, changes: [confirmedChange])
                return .approved(correctionID: id, revision: revision)
            }
        }
    }

    private func confirmCorrectionUnlocked(id: Int64, changes: [CorrectionChange]) throws -> Int {
        guard let correction = try correctionRecordUnlocked(id: id) else { throw DictionaryError.notFound("correction \(id)") }
        guard correction.status == "pending" else { throw DictionaryError.invalidArgument("correction is already \(correction.status)") }
        guard (1...16).contains(changes.count),
              changes.allSatisfy({ change in
                  change.mode == .suggest && correction.proposals.contains {
                      $0.before == change.variant && $0.after == change.canonical
                  }
              }) else {
            throw DictionaryError.invalidArgument(L10n.text("承認できる訂正候補がありません", "No correction candidates can be approved"))
        }
        var seen: Set<Int64> = []
        for change in changes {
            try validateText(change.canonical, field: "canonical")
            try validateText(change.variant, field: "variant")
            let profile = try ensureProfileUnlocked(name: change.profile, enabled: true)
            let termID = try learningTermID(change.canonical, profileID: profile.id, correctionID: id)
            let find = try prepare("SELECT id, enabled, confirmed_count FROM variants WHERE term_id = ? AND variant = ? AND kind = ?")
            try bind([.int(termID), .text(change.variant), .text(change.kind.rawValue)], to: find)
            let variantID: Int64
            let previousEnabled: Bool
            let previousCount: Int
            if try step(find) {
                variantID = sqlite3_column_int64(find, 0)
                previousEnabled = sqlite3_column_int64(find, 1) != 0
                previousCount = Int(sqlite3_column_int64(find, 2))
            } else {
                let insert = try prepare("INSERT INTO variants(term_id, variant, kind, mode, enabled, source_correction_id) VALUES(?, ?, ?, 'suggest', 0, ?)")
                try bind([.int(termID), .text(change.variant), .text(change.kind.rawValue), .int(id)], to: insert)
                try stepDone(insert)
                variantID = sqlite3_last_insert_rowid(database)
                previousEnabled = false
                previousCount = 0
            }
            guard seen.insert(variantID).inserted else { continue }
            try recordCorrectionVariantUnlocked(correctionID: id, variantID: variantID, previousEnabled: previousEnabled, previousCount: previousCount)
            let variant = try prepare("UPDATE variants SET enabled = 1, confirmed_count = confirmed_count + 1 WHERE id = ?")
            try bind([.int(variantID)], to: variant)
            try stepDone(variant)
            let term = try prepare("""
                UPDATE terms SET confirmed_count = confirmed_count + 1, last_confirmed_at = ?,
                    enabled = CASE WHEN source_correction_id IS NULL THEN enabled ELSE 1 END
                WHERE id = ?
                """)
            try bind([.text(dateString(Date())), .int(termID)], to: term)
            try stepDone(term)
        }
        let status = try prepare("UPDATE corrections SET status = 'confirmed' WHERE id = ?")
        try bind([.int(id)], to: status)
        try stepDone(status)
        return try appendRevisionUnlocked(reason: ["action": "correction.confirm", "correction_id": id])
    }

    private func hasAutoApprovalEvidenceUnlocked(
        correctionID: Int64,
        sessionID: String,
        bundleID: String,
        normalizedVariant: String,
        normalizedCanonical: String
    ) throws -> Bool {
        let statement = try prepare("""
            SELECT c.id FROM corrections c JOIN sessions s ON s.id = c.session_id
            WHERE s.bundle_id = ? AND c.id != ? AND c.kind = 'asr'
              AND c.status IN ('pending', 'confirmed') AND c.session_id != ?
            ORDER BY c.id
            """)
        try bind([.text(bundleID), .int(correctionID), .text(sessionID)], to: statement)
        var ids: [Int64] = []
        while try step(statement) { ids.append(sqlite3_column_int64(statement, 0)) }
        for candidateID in ids {
            guard let candidate = try correctionRecordUnlocked(id: candidateID) else { continue }
            if candidate.proposals.contains(where: {
                normalize($0.before) == normalizedVariant && normalize($0.after) == normalizedCanonical
            }) {
                return true
            }
        }
        return false
    }

    private func registeredReadings(for term: Term) -> Set<String> {
        var readings: Set<String> = []
        if let reading = term.reading {
            let normalized = normalize(reading)
            if !normalized.isEmpty { readings.insert(normalized) }
        }
        for variant in term.variants where variant.enabled && variant.kind == .reading {
            let normalized = normalize(variant.text)
            if !normalized.isEmpty { readings.insert(normalized) }
        }
        return readings
    }

    @discardableResult
    public func rejectCorrection(id: Int64) throws -> Int {
        try updateCorrectionStatus(id: id, status: "rejected", action: "correction.reject")
    }

    @discardableResult
    public func revertCorrection(id: Int64) throws -> Int {
        try withLock {
            try transaction {
                guard let correction = try correctionUnlocked(id: id) else { throw DictionaryError.notFound("correction \(id)") }
                guard correction.status == "confirmed" else { throw DictionaryError.invalidArgument("only confirmed corrections can be reverted") }
                let mapping = try prepare("""
                    SELECT v.id, v.term_id, (
                        SELECT previous_enabled FROM correction_variants
                        WHERE variant_id = v.id ORDER BY correction_id LIMIT 1
                    )
                    FROM variants v JOIN correction_variants cv ON cv.variant_id = v.id
                    WHERE cv.correction_id = ?
                    """)
                try bind([.int(id)], to: mapping)
                while try step(mapping) {
                    let variantID = sqlite3_column_int64(mapping, 0)
                    let termID = sqlite3_column_int64(mapping, 1)
                    let originallyEnabled = sqlite3_column_int64(mapping, 2)
                    let restore = try prepare("""
                        UPDATE variants SET confirmed_count = MAX(0, confirmed_count - 1),
                            enabled = CASE WHEN confirmed_count <= 1 THEN MIN(enabled, ?) ELSE enabled END
                        WHERE id = ?
                        """)
                    try bind([.int(originallyEnabled), .int(variantID)], to: restore)
                    try stepDone(restore)
                    let term = try prepare("""
                        UPDATE terms SET confirmed_count = MAX(0, confirmed_count - 1),
                            last_confirmed_at = CASE WHEN confirmed_count <= 1 THEN NULL ELSE last_confirmed_at END,
                            enabled = CASE WHEN confirmed_count <= 1 AND source_correction_id IS NOT NULL
                                AND NOT EXISTS(SELECT 1 FROM variants WHERE term_id = terms.id AND enabled = 1)
                                THEN 0 ELSE enabled END
                        WHERE id = ?
                        """)
                    try bind([.int(termID)], to: term)
                    try stepDone(term)
                }
                let statusStatement = try prepare("UPDATE corrections SET status = 'reverted' WHERE id = ?")
                try bind([.int(id)], to: statusStatement)
                try stepDone(statusStatement)
                return try appendRevisionUnlocked(reason: ["action": "correction.revert", "correction_id": id])
            }
        }
    }

    // MARK: - Import / export

    public func exportDictionary() throws -> Export {
        try withLock {
            let terms = try allTermsForExportUnlocked()
            return Export(terms: terms.map { term in
                let readings = (term.reading.map { [$0] } ?? []) + term.variants.filter { $0.kind == .reading && $0.enabled }.map(\.text)
                let uniqueReadings = Array(NSOrderedSet(array: readings)) as? [String] ?? readings
                let variants = term.variants.filter { $0.kind != .reading }.map { ExportVariant(text: $0.text, kind: $0.kind, mode: $0.mode, enabled: $0.enabled) }
                return ExportTerm(canonical: term.canonical, readings: uniqueReadings, xsampaJSON: term.xsampaJSON, profile: term.profile.name, variants: variants, priority: term.priority, pinned: term.pinned, enabled: term.enabled)
            })
        }
    }

    public func exportJSON(prettyPrinted: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        if prettyPrinted { encoder.outputFormatting = [.prettyPrinted, .sortedKeys] }
        return try encoder.encode(exportDictionary())
    }

    @discardableResult
    public func importJSON(_ data: Data, strategy: ImportStrategy = .merge) throws -> ImportResult {
        guard data.count <= 8 * 1024 * 1024 else { throw DictionaryError.invalidArgument("dictionary import is too large") }
        let decoder = JSONDecoder()
        let value: Export
        do { value = try decoder.decode(Export.self, from: data) }
        catch { throw DictionaryError.importFailed(error.localizedDescription) }
        guard value.schemaVersion == 1 else { throw DictionaryError.importFailed("unsupported schema_version") }
        guard value.terms.count <= 20_000 else { throw DictionaryError.invalidArgument("too many terms") }
        return try withLock {
            try transaction {
                var termCount = 0
                var variantCount = 0
                for item in value.terms {
                    try validateText(item.canonical, field: "canonical")
                    let existingID = try scalarInt64("SELECT t.id FROM terms t JOIN profiles p ON p.id = t.profile_id WHERE p.name = ? AND t.canonical = ?", bindings: [.text(item.profile), .text(item.canonical)])
                    if case .skip = strategy, existingID != nil {
                        continue
                    }
                    if case .replace = strategy, let existingID {
                        let delete = try prepare("DELETE FROM variants WHERE term_id = ?")
                        try bind([.int(existingID)], to: delete)
                        try stepDone(delete)
                    }
                    let termResult = try upsertUnlocked(TermDraft(canonical: item.canonical, profile: item.profile, reading: item.readings.first, xsampaJSON: item.xsampaJSON, priority: item.priority, pinned: item.pinned, enabled: item.enabled), appendRevision: false)
                    termCount += 1
                    for reading in item.readings.dropFirst() {
                        try validateText(reading, field: "reading")
                        try insertVariantUnlocked(termID: termResult.term.id, text: reading, kind: .reading, mode: .suggest, sourceCorrectionID: nil)
                        variantCount += 1
                    }
                    for variant in item.variants {
                        try validateText(variant.text, field: "variant")
                        try insertVariantUnlocked(termID: termResult.term.id, text: variant.text, kind: variant.kind, mode: variant.mode, sourceCorrectionID: nil, enabled: variant.enabled)
                        variantCount += 1
                    }
                }
                let revision = try appendRevisionUnlocked(reason: ["action": "dictionary.import", "terms": termCount, "variants": variantCount])
                return ImportResult(importedTerms: termCount, importedVariants: variantCount, revision: revision)
            }
        }
    }

    public func currentRevision() throws -> Int {
        try withLock { try currentRevisionUnlocked() }
    }

    // MARK: - SQLite implementation

    private enum Binding {
        case text(String)
        case optionalText(String?)
        case optionalInt(Int64?)
        case int(Int64)
        case double(Double)
        case null
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        preparedStatements.removeAll(keepingCapacity: true)
        defer {
            for statement in preparedStatements { sqlite3_finalize(statement) }
            preparedStatements.removeAll(keepingCapacity: true)
            lock.unlock()
        }
        return try body()
    }

    private func migrate() throws {
        try exec("PRAGMA foreign_keys = ON")
        try exec("PRAGMA busy_timeout = 5000")
        try exec("PRAGMA journal_mode = WAL")
        try exec("PRAGMA secure_delete = ON")
        try exec("""
            CREATE TABLE IF NOT EXISTS profiles (
              id INTEGER PRIMARY KEY,
              name TEXT NOT NULL UNIQUE COLLATE NOCASE,
              enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0, 1))
            );
            CREATE TABLE IF NOT EXISTS terms (
              id INTEGER PRIMARY KEY,
              canonical TEXT NOT NULL,
              lookup_key TEXT NOT NULL,
              reading TEXT,
              xsampa_json TEXT,
              profile_id INTEGER NOT NULL REFERENCES profiles(id),
              priority REAL NOT NULL DEFAULT 0,
              pinned INTEGER NOT NULL DEFAULT 0 CHECK(pinned IN (0, 1)),
              enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0, 1)),
              confirmed_count INTEGER NOT NULL DEFAULT 0,
              last_confirmed_at TEXT,
              UNIQUE(profile_id, canonical)
            );
            CREATE INDEX IF NOT EXISTS terms_lookup ON terms(profile_id, lookup_key);
            CREATE TABLE IF NOT EXISTS variants (
              id INTEGER PRIMARY KEY,
              term_id INTEGER NOT NULL REFERENCES terms(id) ON DELETE CASCADE,
              variant TEXT NOT NULL,
              kind TEXT NOT NULL CHECK(kind IN ('reading', 'alias', 'misrecognition')),
              mode TEXT NOT NULL DEFAULT 'suggest' CHECK(mode IN ('suggest', 'scoped_auto')),
              confirmed_count INTEGER NOT NULL DEFAULT 0,
              enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0, 1)),
              source_correction_id INTEGER REFERENCES corrections(id)
            );
            CREATE UNIQUE INDEX IF NOT EXISTS variants_unique ON variants(term_id, variant, kind);
            CREATE TABLE IF NOT EXISTS app_profiles (
              bundle_id TEXT NOT NULL,
              profile_id INTEGER NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
              PRIMARY KEY(bundle_id, profile_id)
            );
            CREATE TABLE IF NOT EXISTS sessions (
              id TEXT PRIMARY KEY,
              created_at TEXT NOT NULL,
              bundle_id TEXT,
              backend_id TEXT NOT NULL,
              model_id TEXT NOT NULL,
              os_build TEXT,
              compiled_lexicon_id TEXT,
              dictionary_version INTEGER NOT NULL,
              audio_ms INTEGER NOT NULL DEFAULT 0,
              raw_text TEXT,
              final_text TEXT,
              edits_json TEXT,
              timings_json TEXT
            );
            CREATE TABLE IF NOT EXISTS corrections (
              id INTEGER PRIMARY KEY,
              session_id TEXT REFERENCES sessions(id) ON DELETE SET NULL,
              kind TEXT NOT NULL CHECK(kind IN ('asr', 'style', 'rewrite', 'overcorrection')),
              before_text TEXT NOT NULL,
              after_text TEXT NOT NULL,
              status TEXT NOT NULL CHECK(status IN ('pending', 'confirmed', 'rejected', 'reverted')),
              proposed_changes_json TEXT,
              created_at TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS correction_variants (
              correction_id INTEGER NOT NULL REFERENCES corrections(id) ON DELETE CASCADE,
              variant_id INTEGER NOT NULL REFERENCES variants(id) ON DELETE CASCADE,
              previous_enabled INTEGER NOT NULL,
              previous_count INTEGER NOT NULL,
              PRIMARY KEY(correction_id, variant_id)
            );
            CREATE TABLE IF NOT EXISTS compiled_lexicons (
              id TEXT PRIMARY KEY,
              cache_key TEXT NOT NULL UNIQUE,
              locale TEXT NOT NULL,
              profile_ids_json TEXT NOT NULL,
              dictionary_version INTEGER NOT NULL,
              status TEXT NOT NULL CHECK(status IN ('building', 'ready', 'failed', 'stale')),
              artifact_directory TEXT,
              created_at TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS dictionary_revisions (
              version INTEGER PRIMARY KEY,
              created_at TEXT NOT NULL,
              change_json TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS metadata (
              key TEXT PRIMARY KEY,
              value TEXT NOT NULL
            );
            """)
        try exec("INSERT OR IGNORE INTO metadata(key, value) VALUES('schema_version', '1')")
        try transaction {
            let version = try scalarInt64("SELECT CAST(value AS INTEGER) FROM metadata WHERE key = 'schema_version'", bindings: [])
            if version == 1 {
                try exec("ALTER TABLE terms ADD COLUMN source_correction_id INTEGER REFERENCES corrections(id)")
                try exec("UPDATE metadata SET value = '2' WHERE key = 'schema_version'")
            } else if version != 2 {
                throw DictionaryError.sqlite("unsupported database schema")
            }
            try exec("INSERT OR IGNORE INTO profiles(name, enabled) VALUES('global', 1)")
        }
    }

    private func ensureProfileUnlocked(name: String, enabled: Bool) throws -> Profile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateText(trimmed, field: "profile")
        let insert = try prepare("INSERT INTO profiles(name, enabled) VALUES(?, ?) ON CONFLICT(name) DO UPDATE SET enabled = CASE WHEN excluded.enabled = 1 THEN 1 ELSE profiles.enabled END")
        try bind([.text(trimmed), .int(enabled ? 1 : 0)], to: insert)
        try stepDone(insert)
        let statement = try prepare("SELECT id, name, enabled FROM profiles WHERE name = ?")
        try bind([.text(trimmed)], to: statement)
        guard try step(statement) else { throw DictionaryError.notFound("profile \(trimmed)") }
        return Profile(id: sqlite3_column_int64(statement, 0), name: text(statement, 1), enabled: sqlite3_column_int(statement, 2) != 0)
    }

    private func upsertUnlocked(_ draft: TermDraft, appendRevision: Bool = true, insertOnly: Bool = false) throws -> UpsertResult {
        try validateText(draft.canonical, field: "canonical")
        if insertOnly, let reading = draft.reading { try validateText(reading, field: "reading") }
        let profile = try ensureProfileUnlocked(name: draft.profile, enabled: true)
        let key = normalize(draft.lookupKey ?? draft.canonical)
        let existingID = try scalarInt64("SELECT id FROM terms WHERE profile_id = ? AND canonical = ?", bindings: [.int(profile.id), .text(draft.canonical)])
        if let existingID {
            guard !insertOnly else { throw DictionaryError.termAlreadyExists }
            let statement = try prepare("UPDATE terms SET lookup_key = ?, reading = COALESCE(?, reading), xsampa_json = COALESCE(?, xsampa_json), priority = ?, pinned = ?, enabled = ?, source_correction_id = NULL WHERE id = ?")
            try bind([.text(key), .optionalText(draft.reading), .optionalText(draft.xsampaJSON), .double(draft.priority), .int(draft.pinned ? 1 : 0), .int(draft.enabled ? 1 : 0), .int(existingID)], to: statement)
            try stepDone(statement)
        } else {
            let statement = try prepare("INSERT INTO terms(canonical, lookup_key, reading, xsampa_json, profile_id, priority, pinned, enabled) VALUES(?, ?, ?, ?, ?, ?, ?, ?)")
            try bind([.text(draft.canonical), .text(key), .optionalText(draft.reading), .optionalText(draft.xsampaJSON), .int(profile.id), .double(draft.priority), .int(draft.pinned ? 1 : 0), .int(draft.enabled ? 1 : 0)], to: statement)
            try stepDone(statement)
        }
        let id = existingID ?? sqlite3_last_insert_rowid(database)
        if let reading = draft.reading, !reading.isEmpty {
            try syncReadingUnlocked(termID: id, reading: reading)
        }
        let revision = appendRevision ? try appendRevisionUnlocked(reason: ["action": "term.upsert", "term_id": id]) : (try currentRevisionUnlocked())
        guard let term = try termUnlocked(id: id) else { throw DictionaryError.notFound("term \(id)") }
        return UpsertResult(term: term, revision: revision)
    }

    private func upsertEditUnlocked(_ edit: TermEdit) throws -> UpsertResult {
        try validateText(edit.canonical, field: "canonical")
        let profile = try ensureProfileUnlocked(name: edit.profile, enabled: true)
        let existingID = try scalarInt64("SELECT id FROM terms WHERE profile_id = ? AND canonical = ?", bindings: [.int(profile.id), .text(edit.canonical)])
        if let existingID {
            let statement = try prepare("UPDATE terms SET lookup_key = ?, reading = ?, xsampa_json = ?, profile_id = ?, priority = ?, pinned = ?, enabled = ?, source_correction_id = NULL WHERE id = ?")
            try bind([.text(normalize(edit.canonical)), .optionalText(edit.reading), .optionalText(edit.xsampaJSON), .int(profile.id), .double(edit.priority), .int(edit.pinned ? 1 : 0), .int(edit.enabled ? 1 : 0), .int(existingID)], to: statement)
            try stepDone(statement)
        } else {
            let statement = try prepare("INSERT INTO terms(canonical, lookup_key, reading, xsampa_json, profile_id, priority, pinned, enabled) VALUES(?, ?, ?, ?, ?, ?, ?, ?)")
            try bind([.text(edit.canonical), .text(normalize(edit.canonical)), .optionalText(edit.reading), .optionalText(edit.xsampaJSON), .int(profile.id), .double(edit.priority), .int(edit.pinned ? 1 : 0), .int(edit.enabled ? 1 : 0)], to: statement)
            try stepDone(statement)
        }
        let id = existingID ?? sqlite3_last_insert_rowid(database)
        let delete = try prepare("DELETE FROM variants WHERE term_id = ?")
        try bind([.int(id)], to: delete)
        try stepDone(delete)
        for variant in edit.variants {
            try validateText(variant.text, field: "variant")
            try insertVariantUnlocked(termID: id, text: variant.text, kind: variant.kind, mode: variant.mode, sourceCorrectionID: nil, enabled: variant.enabled)
        }
        if let reading = edit.reading, !reading.isEmpty, !edit.variants.contains(where: { $0.kind == .reading && $0.text == reading }) {
            try insertVariantUnlocked(termID: id, text: reading, kind: .reading, mode: .suggest, sourceCorrectionID: nil)
        }
        let revision = try appendRevisionUnlocked(reason: ["action": "term.upsert_edit", "term_id": id])
        guard let term = try termUnlocked(id: id) else { throw DictionaryError.notFound("term \(id)") }
        return UpsertResult(term: term, revision: revision)
    }

    private func insertVariantUnlocked(termID: Int64, text: String, kind: VariantKind, mode: VariantMode, sourceCorrectionID: Int64?, enabled: Bool = true) throws {
        let statement = try prepare("INSERT INTO variants(term_id, variant, kind, mode, source_correction_id, enabled) VALUES(?, ?, ?, ?, ?, ?) ON CONFLICT(term_id, variant, kind) DO UPDATE SET mode = excluded.mode, enabled = excluded.enabled")
        try bind([.int(termID), .text(text), .text(kind.rawValue), .text(mode.rawValue), .optionalInt(sourceCorrectionID), .int(enabled ? 1 : 0)], to: statement)
        try stepDone(statement)
    }

    private func recordCorrectionVariantUnlocked(correctionID: Int64, variantID: Int64, previousEnabled: Bool, previousCount: Int) throws {
        let statement = try prepare("INSERT OR IGNORE INTO correction_variants(correction_id, variant_id, previous_enabled, previous_count) VALUES(?, ?, ?, ?)")
        try bind([.int(correctionID), .int(variantID), .int(previousEnabled ? 1 : 0), .int(Int64(previousCount))], to: statement)
        try stepDone(statement)
    }

    private func syncReadingUnlocked(termID: Int64, reading: String) throws {
        let delete = try prepare("DELETE FROM variants WHERE term_id = ? AND kind = 'reading'")
        try bind([.int(termID)], to: delete)
        try stepDone(delete)
        try insertVariantUnlocked(termID: termID, text: reading, kind: .reading, mode: .suggest, sourceCorrectionID: nil)
    }

    private func allTermsUnlocked(profile: String?, limit: Int? = nil) throws -> [Term] {
        var sql = "SELECT t.id FROM terms t JOIN profiles p ON p.id = t.profile_id WHERE t.enabled = 1 AND p.enabled = 1"
        var bindings: [Binding] = []
        if let profile, !profile.isEmpty {
            sql += " AND lower(p.name) IN (lower(?), 'global')"
            bindings.append(.text(profile))
        }
        sql += """
             ORDER BY (CASE WHEN p.name = 'global' THEN 0 ELSE 4 END + 3*t.pinned + t.priority) DESC,
               t.confirmed_count DESC, t.last_confirmed_at DESC, t.canonical COLLATE NOCASE
            """
        if let limit {
            sql += " LIMIT ?"
            bindings.append(.int(Int64(limit)))
        }
        let statement = try prepare(sql)
        try bind(bindings, to: statement)
        var result: [Term] = []
        while try step(statement) { if let term = try termUnlocked(id: sqlite3_column_int64(statement, 0)) { result.append(term) } }
        return result
    }

    private func allTermsForExportUnlocked() throws -> [Term] {
        let statement = try prepare("SELECT t.id FROM terms t JOIN profiles p ON p.id = t.profile_id WHERE p.enabled = 1 ORDER BY t.id")
        var result: [Term] = []
        while try step(statement) {
            if let term = try termUnlocked(id: sqlite3_column_int64(statement, 0)) { result.append(term) }
        }
        return result
    }

    private func termUnlocked(id: Int64) throws -> Term? {
        let statement = try prepare("""
            SELECT t.id, t.canonical, t.lookup_key, t.reading, t.xsampa_json, p.id, p.name, p.enabled,
                   t.priority, t.pinned, t.enabled, t.confirmed_count, t.last_confirmed_at
            FROM terms t JOIN profiles p ON p.id = t.profile_id WHERE t.id = ?
            """)
        try bind([.int(id)], to: statement)
        guard try step(statement) else { return nil }
        let profile = Profile(id: sqlite3_column_int64(statement, 5), name: text(statement, 6), enabled: sqlite3_column_int(statement, 7) != 0)
        let term = Term(id: sqlite3_column_int64(statement, 0), canonical: text(statement, 1), lookupKey: text(statement, 2), reading: optionalText(statement, 3), xsampaJSON: optionalText(statement, 4), profile: profile, priority: sqlite3_column_double(statement, 8), pinned: sqlite3_column_int(statement, 9) != 0, enabled: sqlite3_column_int(statement, 10) != 0, confirmedCount: Int(sqlite3_column_int64(statement, 11)), lastConfirmedAt: parseDate(optionalText(statement, 12)), variants: try variantsUnlocked(termID: id))
        return term
    }

    private func variantsUnlocked(termID: Int64) throws -> [Variant] {
        let statement = try prepare("SELECT id, term_id, variant, kind, mode, confirmed_count, enabled FROM variants WHERE term_id = ? ORDER BY id")
        try bind([.int(termID)], to: statement)
        var result: [Variant] = []
        while try step(statement) {
            guard let kind = VariantKind(rawValue: text(statement, 3)), let mode = VariantMode(rawValue: text(statement, 4)) else { continue }
            result.append(Variant(id: sqlite3_column_int64(statement, 0), termID: sqlite3_column_int64(statement, 1), text: text(statement, 2), kind: kind, mode: mode, confirmedCount: Int(sqlite3_column_int64(statement, 5)), enabled: sqlite3_column_int(statement, 6) != 0))
        }
        return result
    }

    private func sessionUnlocked(id: String) throws -> Session? {
        let statement = try prepare("SELECT id, created_at, bundle_id, backend_id, model_id, os_build, compiled_lexicon_id, dictionary_version, audio_ms, raw_text, final_text, edits_json, timings_json FROM sessions WHERE id = ?")
        try bind([.text(id)], to: statement)
        guard try step(statement) else { return nil }
        return Session(id: text(statement, 0), createdAt: parseDate(text(statement, 1)) ?? Date(timeIntervalSince1970: 0), bundleID: optionalText(statement, 2), backendID: text(statement, 3), modelID: text(statement, 4), osBuild: optionalText(statement, 5), compiledLexiconID: optionalText(statement, 6), dictionaryVersion: Int(sqlite3_column_int64(statement, 7)), audioMilliseconds: Int(sqlite3_column_int64(statement, 8)), rawText: optionalText(statement, 9), finalText: optionalText(statement, 10), editsJSON: optionalText(statement, 11), timingsJSON: optionalText(statement, 12))
    }

    private struct StoredCorrection {
        let status: String
    }

    private func correctionUnlocked(id: Int64) throws -> StoredCorrection? {
        let statement = try prepare("SELECT status FROM corrections WHERE id = ?")
        try bind([.int(id)], to: statement)
        guard try step(statement) else { return nil }
        return StoredCorrection(status: text(statement, 0))
    }

    private func correctionRecordUnlocked(id: Int64) throws -> Correction? {
        let statement = try prepare("SELECT id, session_id, kind, before_text, after_text, status, proposed_changes_json, created_at FROM corrections WHERE id = ?")
        try bind([.int(id)], to: statement)
        guard try step(statement) else { return nil }
        guard let kind = CorrectionKind(rawValue: text(statement, 2)) else { throw DictionaryError.sqlite("invalid correction kind") }
        let proposals: [CorrectionProposal]
        if let json = optionalText(statement, 6), let data = json.data(using: .utf8) {
            proposals = (try? JSONDecoder().decode([CorrectionProposal].self, from: data)) ?? []
        } else {
            proposals = []
        }
        return Correction(id: sqlite3_column_int64(statement, 0), sessionID: optionalText(statement, 1), kind: kind, beforeText: text(statement, 3), afterText: text(statement, 4), status: text(statement, 5), proposals: proposals, createdAt: parseDate(text(statement, 7)) ?? Date(timeIntervalSince1970: 0))
    }

    private func updateCorrectionStatus(id: Int64, status: String, action: String) throws -> Int {
        try withLock {
            try transaction {
                guard try correctionUnlocked(id: id) != nil else { throw DictionaryError.notFound("correction \(id)") }
                let statement = try prepare("UPDATE corrections SET status = ? WHERE id = ?")
                try bind([.text(status), .int(id)], to: statement)
                try stepDone(statement)
                return try appendRevisionUnlocked(reason: ["action": action, "correction_id": id])
            }
        }
    }

    private func currentRevisionUnlocked() throws -> Int {
        Int(try scalarInt64("SELECT CAST(value AS INTEGER) FROM metadata WHERE key = 'current_revision'", bindings: []) ?? 0)
    }

    private func appendRevisionUnlocked(reason: [String: Any]) throws -> Int {
        let current = try currentRevisionUnlocked()
        let next = current + 1
        let data = try JSONSerialization.data(withJSONObject: reason, options: [.sortedKeys])
        let json = String(decoding: data, as: UTF8.self)
        let statement = try prepare("INSERT INTO dictionary_revisions(version, created_at, change_json) VALUES(?, ?, ?)")
        try bind([.int(Int64(next)), .text(dateString(Date())), .text(json)], to: statement)
        try stepDone(statement)
        let metadata = try prepare("INSERT INTO metadata(key, value) VALUES('current_revision', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value")
        try bind([.text(String(next))], to: metadata)
        try stepDone(metadata)
        return next
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try exec("COMMIT")
            return value
        } catch {
            _ = try? exec("ROLLBACK")
            throw error
        }
    }

    private func exec(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorPointer)
        guard result == SQLITE_OK else {
            let message = errorPointer.map { pointer in let value = String(cString: pointer); sqlite3_free(pointer); return value } ?? sqliteErrorMessage()
            throw DictionaryError.sqlite(message)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw DictionaryError.sqlite(sqliteErrorMessage()) }
        preparedStatements.append(statement)
        return statement
    }

    private func step(_ statement: OpaquePointer) throws -> Bool {
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw DictionaryError.sqlite(sqliteErrorMessage())
        }
    }

    private func stepDone(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else { throw DictionaryError.sqlite(sqliteErrorMessage()) }
    }

    private func bind(_ values: [Binding], to statement: OpaquePointer) throws {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .text(let value): result = sqlite3_bind_text(statement, index, value, -1, sqliteTransient)
            case .optionalText(let value): result = value.map { sqlite3_bind_text(statement, index, $0, -1, sqliteTransient) } ?? sqlite3_bind_null(statement, index)
            case .optionalInt(let value): result = value.map { sqlite3_bind_int64(statement, index, $0) } ?? sqlite3_bind_null(statement, index)
            case .int(let value): result = sqlite3_bind_int64(statement, index, value)
            case .double(let value): result = sqlite3_bind_double(statement, index, value)
            case .null: result = sqlite3_bind_null(statement, index)
            }
            guard result == SQLITE_OK else { throw DictionaryError.sqlite(sqliteErrorMessage()) }
        }
    }

    private func scalarInt64(_ sql: String, bindings: [Binding]) throws -> Int64? {
        let statement = try prepare(sql)
        try bind(bindings, to: statement)
        guard try step(statement) else { return nil }
        return sqlite3_column_int64(statement, 0)
    }

    private func scalarInt64s(_ sql: String, bindings: [Binding]) throws -> [Int64] {
        let statement = try prepare(sql)
        try bind(bindings, to: statement)
        var result: [Int64] = []
        while try step(statement) { result.append(sqlite3_column_int64(statement, 0)) }
        return result
    }

    private func text(_ statement: OpaquePointer, _ index: Int32) -> String {
        guard let value = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: value)
    }

    private func optionalText(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return text(statement, index)
    }

    private func sqliteErrorMessage() -> String {
        guard let database else { return "sqlite error" }
        return String(cString: sqlite3_errmsg(database))
    }

    private func validateText(_ value: String, field: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !value.contains("\0"), value.utf8.count <= 1_024 else { throw DictionaryError.invalidArgument("invalid \(field)") }
    }

    private func normalize(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func escapeLike(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
    }

    private func dateString(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    private func parseDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        return ISO8601DateFormatter().date(from: value)
    }

    private func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    private func learningTermID(_ canonical: String, profileID: Int64, correctionID: Int64) throws -> Int64 {
        if let existing = try scalarInt64("SELECT id FROM terms WHERE profile_id = ? AND canonical = ?",
                                          bindings: [.int(profileID), .text(canonical)]) { return existing }
        let insert = try prepare("INSERT INTO terms(canonical, lookup_key, profile_id, source_correction_id) VALUES(?, ?, ?, ?)")
        try bind([.text(canonical), .text(normalize(canonical)), .int(profileID), .int(correctionID)], to: insert)
        try stepDone(insert)
        return sqlite3_last_insert_rowid(database)
    }

    private func tokenPieces(_ value: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = value
        tokenizer.setLanguage(.japanese)
        var pieces: [String] = []
        var previous = value.startIndex
        tokenizer.enumerateTokens(in: value.startIndex..<value.endIndex) { range, _ in
            if previous < range.lowerBound { pieces.append(String(value[previous..<range.lowerBound])) }
            pieces.append(String(value[range]))
            previous = range.upperBound
            return true
        }
        if previous < value.endIndex { pieces.append(String(value[previous...])) }
        return pieces
    }

    private func diff(before: String, after: String) -> [CorrectionProposal] {
        guard before.count <= 2_000, after.count <= 2_000 else { return [] }
        let old = tokenPieces(before)
        let new = tokenPieces(after)
        let difference = new.difference(from: old)
        var removed: Set<Int> = []
        var inserted: Set<Int> = []
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var proposals: [CorrectionProposal] = []
        var i = 0
        var j = 0
        var location = 0
        while i < old.count || j < new.count {
            let start = location
            var source = ""
            var target = ""
            while i < old.count && removed.contains(i) {
                source += old[i]
                location += old[i].utf16.count
                i += 1
            }
            while j < new.count && inserted.contains(j) {
                target += new[j]
                j += 1
            }
            if !source.isEmpty, !target.isEmpty, source.count <= 40, target.count <= 40,
               !source.contains(where: { "。！？!?\r\n".contains($0) }),
               !target.contains(where: { "。！？!?\r\n".contains($0) }),
               source == source.trimmingCharacters(in: .whitespacesAndNewlines),
               target == target.trimmingCharacters(in: .whitespacesAndNewlines) {
                proposals.append(.init(before: source, after: target, location: start, length: source.utf16.count))
            }
            if i < old.count, j < new.count {
                location += old[i].utf16.count
                i += 1
                j += 1
            } else {
                break
            }
        }
        return proposals.count <= 8 ? proposals : []
    }
}

public enum DictionaryError: Error, LocalizedError, Sendable, Equatable {
    case openFailed(String)
    case sqlite(String)
    case invalidArgument(String)
    case notFound(String)
    case importFailed(String)
    case termAlreadyExists

    public var errorDescription: String? {
        switch self {
        case .termAlreadyExists: return L10n.text("このプロファイルに同じ表記の単語が登録されています。", "A word with the same spelling already exists in this profile.")
        case .openFailed(let message), .sqlite(let message), .invalidArgument(let message), .notFound(let message), .importFailed(let message): return message
        }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

