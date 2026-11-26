import Foundation

/// A JSON value that survives a round trip without a static schema.
///
/// RPC params/results are defined per method in `protocol/v2.md` §7.3 and the
/// phone only needs a few fields from each; decoding into `Any` would lose
/// `Sendable`. Numbers decode as `Double` (all wire integers here are below
/// 2^53: timestamps, sequence numbers, byte lengths).
enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "unsupported JSON value"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let map) = self { return map[key] }
        return nil
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        if case .number(let value) = self { return Int(value) }
        return nil
    }

    var doubleValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    init(any value: Any) {
        switch value {
        case is NSNull:
            self = .null
        case let value as Bool:
            self = .bool(value)
        case let value as Int:
            self = .number(Double(value))
        case let value as Double:
            self = .number(value)
        case let value as String:
            self = .string(value)
        case let value as [Any]:
            self = .array(value.map(JSONValue.init(any:)))
        case let value as [String: Any]:
            self = .object(value.mapValues(JSONValue.init(any:)))
        default:
            self = .null
        }
    }
}

/// One relay-visible frame (`protocol/v2.md` §3). `payload` and `hostToken`
/// stay base64 strings here; only the E2E layer turns payloads into bytes.
struct RelayFrame: Codable, Sendable {
    var v: Int = 2
    var type: String
    var room: String?
    var role: String?
    var device: String?
    var hostToken: String?
    var seq: UInt64?
    var msgId: String?
    var chunk: Int?
    var chunks: Int?
    var total: Int?
    var payload: String?
    var code: String?
    var message: String?
    /// Presence only. `Optional(false)` must survive encoding as `false`; the
    /// synthesized encoder uses `encodeIfPresent`, which does exactly that.
    var present: Bool?
    var epoch: UInt64?
}

/// Reassembles a logical message from 64 KiB chunks (`protocol/v2.md` §5).
///
/// Chunks are not individually authenticated; the AEAD tag of the whole
/// message is what proves integrity, so a tampered `msgId`/`chunk` fails at
/// decrypt or here. Partial messages older than 30 s are dropped.
struct FragmentAssembler {
    private struct Partial {
        let total: Int
        let chunks: Int
        var parts: [Int: Data] = [:]
        var received = 0
        let startedAt = Date()
    }

    private var partials: [String: Partial] = [:]
    private let timeout: TimeInterval = 30

    mutating func push(msgId: String, chunk: Int, chunks: Int, total: Int, payload: Data) -> Data? {
        guard total > 0, total <= ProtocolCrypto.maxMessage,
              chunks >= 1, chunks <= 128,
              chunk >= 0, chunk < chunks
        else { return nil }

        sweep()

        var partial = partials[msgId] ?? Partial(total: total, chunks: chunks)
        guard partial.total == total, partial.chunks == chunks,
              partial.parts[chunk] == nil
        else {
            partials[msgId] = nil
            return nil
        }
        partial.parts[chunk] = payload
        partial.received += 1

        if partial.received == chunks {
            partials[msgId] = nil
            var message = Data()
            message.reserveCapacity(total)
            for index in 0..<chunks {
                guard let part = partial.parts[index] else { return nil }
                message.append(part)
            }
            return message.count == total ? message : nil
        }
        partials[msgId] = partial
        return nil
    }

    private mutating func sweep() {
        let now = Date()
        partials = partials.filter { now.timeIntervalSince($0.value.startedAt) < timeout }
    }
}
