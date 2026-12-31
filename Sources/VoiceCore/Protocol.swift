import Foundation

public enum RecordingMode: String, Codable, Sendable, CaseIterable {
    case dictation
    case edit
    case ask
}

public struct Request: Codable, Sendable, Equatable {
    public let version: Int
    public let request_id: UUID
    public let method: String
    public let params: [String: String]

    public init(_ method: String, params: [String: String] = [:], id: UUID = UUID()) {
        self.version = 1
        self.request_id = id
        self.method = method
        self.params = params
    }
}

public struct RPCError: LocalizedError, Codable, Sendable {
    public let code: String
    public let message: String
    public var errorDescription: String? { "\(code): \(message)" }

    public init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }
}

public enum JSON: Codable, Sendable {
    case object([String: JSON]), array([JSON]), string(String), number(Double), bool(Bool), null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode([Self].self) { self = .array(value) }
        else { self = .object(try container.decode([String: Self].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    public init<T: Encodable>(encoding value: T) throws {
        self = try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(value))
    }

    public subscript(_ key: String) -> JSON {
        if case .object(let value) = self { return value[key] ?? .null }
        return .null
    }

    public var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var array: [JSON] {
        if case .array(let value) = self { return value }
        return []
    }
}

public struct Response: Codable, Sendable {
    public let version: Int
    public let request_id: UUID?
    public let ok: Bool
    public let result: JSON?
    public let error: RPCError?

    public init(id: UUID?, result: JSON) {
        version = 1
        request_id = id
        ok = true
        self.result = result
        error = nil
    }

    public init(id: UUID?, error: RPCError) {
        version = 1
        request_id = id
        ok = false
        result = nil
        self.error = error
    }
}
