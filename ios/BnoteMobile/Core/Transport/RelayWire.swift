import Foundation

/// A JSON value that survives a round trip without a static schema.
///
/// RPC params/results are defined per method in `protocol/v1.md` §6.3 and the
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

/// One relay-visible frame (`protocol/v1.md` §3). `payload` and `hostToken`
/// stay base64 strings here; only the E2E layer turns payloads into bytes.
struct RelayFrame: Codable, Sendable {
    var v: Int = 1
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
}

/// The QR payload (`protocol/v1.md` §8). The code is one-time; the room and
/// the Mac keys are long-lived until the next pairing.
struct PairInvite: Sendable, Equatable {
    let relayURL: URL
    let room: String
    let macEd: Data
    let macX: Data
    let code: Data
    let expiresAt: Date

    enum ParseError: Error, CustomStringConvertible {
        case malformed(String)
        var description: String {
            switch self {
            case .malformed(let detail): return "invalid pairing code: \(detail)"
            }
        }
    }

    static func parse(_ text: String) throws -> PairInvite {
        guard let components = URLComponents(string: text),
              components.scheme == "bnote-mobile",
              components.host == "pair"
        else {
            throw ParseError.malformed("not a bnote pairing link")
        }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            if let value = item.value { query[item.name] = value }
        }
        guard query["v"] == "1" else { throw ParseError.malformed("unsupported version") }
        guard let relayText = query["relay"],
              let relay = URL(string: relayText),
              relay.scheme == "wss",
              relay.host != nil
        else {
            throw ParseError.malformed("relay must be a wss URL")
        }
        guard let room = query["room"], room.count == 32, room.allSatisfy(isLowerHex) else {
            throw ParseError.malformed("room must be 32 lowercase hex")
        }
        func key(_ name: String) throws -> Data {
            guard let text = query[name], text.count == 64 else {
                throw ParseError.malformed("\(name) must be 64 hex")
            }
            return try ProtocolCrypto.hexDecode(text)
        }
        let macEd = try key("mac_ed")
        let macX = try key("mac_x")
        guard let codeText = query["code"], codeText.count == 32 else {
            throw ParseError.malformed("code must be 32 hex")
        }
        let code = try ProtocolCrypto.hexDecode(codeText)
        guard let expText = query["exp"], let exp = Double(expText) else {
            throw ParseError.malformed("missing expiry")
        }
        return PairInvite(
            relayURL: relay,
            room: room,
            macEd: macEd,
            macX: macX,
            code: code,
            expiresAt: Date(timeIntervalSince1970: exp)
        )
    }

    private static func isLowerHex(_ character: Character) -> Bool {
        character.isNumber || ("a"..."f").contains(character)
    }
}

/// Reassembles a logical message from 64 KiB chunks (`protocol/v1.md` §3.2).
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
