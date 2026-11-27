// Command gen writes the protocol v2 golden vectors.
//
// It is the only writer of protocol/vectors/*.json. The Swift and the Rust test
// suites both load the files this command produces; if a value here changes
// without a protocol change, one side fails, which is the point. The Rust
// implementation stays independent, so the vectors remain a cross-language
// contract rather than a round trip through one language.
//
// The output is byte-for-byte identical to the Go generator it replaced: the
// key order, two-space indentation and trailing newline are part of the check
// (`scripts/gen-vectors.sh` then `git diff --exit-code`).
import CryptoKit
import Foundation

// MARK: - Ordered JSON

/// Ordered JSON so key order is fixed by the writer, not by a dictionary.
/// Encodes like Go's encoding/json with MarshalIndent("", "  "): two spaces,
/// raw UTF-8 for non-ASCII, and `<`, `>` and `&` escaped as `<`, `>`
/// and `&`.
indirect enum JSON {
    case string(String)
    case int(Int)
    case bool(Bool)
    case array([JSON])
    case object([(String, JSON)])
}

func escape(_ text: String) -> String {
    var out = "\""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        case "<": out += "\\u003c"
        case ">": out += "\\u003e"
        case "&": out += "\\u0026"
        case "\u{2028}": out += "\\u2028"
        case "\u{2029}": out += "\\u2029"
        default:
            if scalar.value < 0x20 {
                out += String(format: "\\u%04x", scalar.value)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
    }
    return out + "\""
}

func render(_ value: JSON, indent: Int, pretty: Bool) -> String {
    let pad = String(repeating: "  ", count: indent)
    let childPad = String(repeating: "  ", count: indent + 1)
    switch value {
    case .string(let text):
        return escape(text)
    case .int(let number):
        return String(number)
    case .bool(let flag):
        return flag ? "true" : "false"
    case .array(let items):
        if items.isEmpty { return "[]" }
        if !pretty {
            return "[" + items.map { render($0, indent: indent, pretty: false) }.joined(separator: ",") + "]"
        }
        let body = items.map { childPad + render($0, indent: indent + 1, pretty: true) }
        return "[\n" + body.joined(separator: ",\n") + "\n" + pad + "]"
    case .object(let pairs):
        if pairs.isEmpty { return "{}" }
        if !pretty {
            let body = pairs.map { escape($0.0) + ":" + render($0.1, indent: indent, pretty: false) }
            return "{" + body.joined(separator: ",") + "}"
        }
        let body = pairs.map { childPad + escape($0.0) + ": " + render($0.1, indent: indent + 1, pretty: true) }
        return "{\n" + body.joined(separator: ",\n") + "\n" + pad + "}"
    }
}

func compact(_ value: JSON) -> String { render(value, indent: 0, pretty: false) }

func document(_ value: JSON) -> Data {
    Data((render(value, indent: 0, pretty: true) + "\n").utf8)
}

// MARK: - Bytes and crypto

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("gen: \(message)\n".utf8))
    exit(1)
}

func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

func bytes(_ text: String) -> Data {
    guard text.count % 2 == 0 else { fail("hex \(text): odd length") }
    var out = Data()
    var index = text.startIndex
    while index < text.endIndex {
        let next = text.index(index, offsetBy: 2)
        guard let byte = UInt8(text[index..<next], radix: 16) else { fail("hex \(text): bad digits") }
        out.append(byte)
        index = next
    }
    return out
}

func concat(_ parts: [Data]) -> Data {
    var out = Data()
    for part in parts { out.append(part) }
    return out
}

/// lp(x) = uint32_be(len(x)) || x, the transcript length prefix.
func lp(_ part: Data) -> Data {
    var length = UInt32(part.count).bigEndian
    return concat([Data(bytes: &length, count: 4), part])
}

func sha256(_ data: Data) -> Data {
    Data(SHA256.hash(data: data))
}

func hmacSHA256(key: Data, message: Data) -> Data {
    var mac = HMAC<SHA256>(key: SymmetricKey(data: key))
    mac.update(data: message)
    return Data(mac.finalize())
}

func hkdfExtract(salt: Data, ikm: Data) -> Data {
    hmacSHA256(key: salt, message: ikm)
}

/// HKDF-Expand over an existing PRK (no second extract), as RFC 5869 §2.3.
func hkdfExpand(prk: Data, info: Data, length: Int) -> Data {
    var out = Data()
    var block = Data()
    var counter: UInt8 = 1
    while out.count < length {
        block = hmacSHA256(key: prk, message: concat([block, info, Data([counter])]))
        out.append(block)
        counter += 1
    }
    return out.prefix(length)
}

/// HKDF-SHA256(salt, ikm, info, L) as defined in protocol/v2.md §6.2: the salt
/// is the ASCII label, the info is the field name.
func hkdfLabel(ikm: Data, salt: String, info: String, length: Int) -> Data {
    let prk = hkdfExtract(salt: Data(salt.utf8), ikm: ikm)
    return hkdfExpand(prk: prk, info: Data(info.utf8), length: length)
}

func x25519PrivateKey(_ raw: Data) -> Curve25519.KeyAgreement.PrivateKey {
    do {
        return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
    } catch {
        fail("x25519 private key: \(error)")
    }
}

func x25519PublicKey(_ privateKey: Data) -> Data {
    x25519PrivateKey(privateKey).publicKey.rawRepresentation
}

func x25519(priv: Data, pub: Data) -> Data {
    do {
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: priv)
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: pub)
        let shared = try key.sharedSecretFromKeyAgreement(with: peer)
        return shared.withUnsafeBytes { Data($0) }
    } catch {
        fail("x25519: \(error)")
    }
}

func seal(key: Data, nonce: Data, plaintext: Data, aad: Data) -> (ciphertext: Data, tag: Data) {
    do {
        let box = try ChaChaPoly.seal(
            plaintext,
            using: SymmetricKey(data: key),
            nonce: try ChaChaPoly.Nonce(data: nonce),
            authenticating: aad
        )
        return (Data(box.ciphertext), Data(box.tag))
    } catch {
        fail("chacha20poly1305: \(error)")
    }
}

// MARK: - Replay window

struct ReplayWindow {
    var max: UInt64 = 0
    var bits: UInt64 = 0

    mutating func accept(_ seq: UInt64) -> Bool {
        if seq == 0 { return false }
        if seq > max {
            let shift = seq - max
            bits = shift >= 64 ? 1 : (bits << shift) | 1
            max = seq
            return true
        }
        let diff = max - seq
        if diff >= 64 { return false }
        let bit = UInt64(1) << diff
        if bits & bit != 0 { return false }
        bits |= bit
        return true
    }
}

// MARK: - Vectors

let chunkSize = 65536

func aeadCase(name: String, key: Data, room: String, sender: String, seq: Int, plaintext: String, nonce: String) -> JSON {
    let nonceBytes = bytes(nonce)
    let aad = "bnote|v2|\(room)|\(sender)|\(seq)"
    let sealed = seal(
        key: key,
        nonce: nonceBytes,
        plaintext: Data(plaintext.utf8),
        aad: Data(aad.utf8)
    )
    return .object([
        ("name", .string(name)),
        ("key", .string(hex(key))),
        ("nonce", .string(nonce)),
        ("aad", .string(aad)),
        ("plaintextHex", .string(hex(Data(plaintext.utf8)))),
        ("sealedHex", .string(hex(concat([nonceBytes, sealed.ciphertext, sealed.tag])))),
        ("ciphertextHex", .string(hex(sealed.ciphertext))),
        ("tagHex", .string(hex(sealed.tag))),
    ])
}

func frame(name: String, fields: [(String, JSON)]) -> JSON {
    .object([("name", .string(name)), ("json", .string(compact(.object(fields))))])
}

func run(outDirectory: String) {
    // Test-only values. They are fixed so the vectors are reproducible;
    // nothing here is used outside tests.
    let remoteKey = bytes("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")
    let deviceID = bytes("0123456789abcdef0123456789abcdef")
    let phoneEphPriv = bytes("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
    let hostEphPriv = bytes("1b27556473e985d462cd51197a9a46c76009549eac6474f206c4ee0844f68389")
    let name = Data("iPhone".utf8)

    let room = hkdfLabel(ikm: remoteKey, salt: "bnote-relay-v2", info: "room", length: 16)
    let psk = hkdfLabel(ikm: remoteKey, salt: "bnote-e2e-v2", info: "psk", length: 32)

    let phoneEphPub = x25519PublicKey(phoneEphPriv)
    let hostEphPub = x25519PublicKey(hostEphPriv)

    let th = sha256(concat([
        lp(Data("v2".utf8)), lp(Data("handshake".utf8)), lp(room),
        lp(deviceID), lp(name), lp(phoneEphPub), lp(hostEphPub),
    ]))
    let ss = x25519(priv: phoneEphPriv, pub: hostEphPub)
    let prk = hmacSHA256(key: Data("bnote-e2e-v2".utf8), message: concat([psk, ss]))
    let h2t = hkdfExpand(prk: prk, info: concat([Data("bnote|v2|h2t".utf8), th]), length: 32)
    let t2h = hkdfExpand(prk: prk, info: concat([Data("bnote|v2|t2h".utf8), th]), length: 32)
    let kAuth = hkdfExpand(prk: prk, info: concat([Data("bnote|v2|auth".utf8), th]), length: 32)
    let hostTag = hmacSHA256(
        key: kAuth,
        message: concat([lp(Data("v2".utf8)), lp(Data("host".utf8)), th])
    )
    let phoneTag = hmacSHA256(
        key: kAuth,
        message: concat([lp(Data("v2".utf8)), lp(Data("phone".utf8)), th])
    )

    let handshake = JSON.object([
        ("note", .string("Test-only values. All values are lowercase hex. lp(x)=uint32_be(len)||x.")),
        ("remoteKey", .string(hex(remoteKey))),
        ("room", .string(hex(room))),
        ("psk", .string(hex(psk))),
        ("deviceId", .string(hex(deviceID))),
        ("name", .string(String(decoding: name, as: UTF8.self))),
        ("phoneEphPriv", .string(hex(phoneEphPriv))),
        ("phoneEphPub", .string(hex(phoneEphPub))),
        ("hostEphPriv", .string(hex(hostEphPriv))),
        ("hostEphPub", .string(hex(hostEphPub))),
        ("th", .string(hex(th))),
        ("ss", .string(hex(ss))),
        ("prk", .string(hex(prk))),
        ("h2t", .string(hex(h2t))),
        ("t2h", .string(hex(t2h))),
        ("kAuth", .string(hex(kAuth))),
        ("hostTag", .string(hex(hostTag))),
        ("phoneTag", .string(hex(phoneTag))),
    ])

    let roomHex = hex(room)
    let deviceHex = hex(deviceID)
    let hostToken = Data(repeating: 0x2a, count: 32)

    let aead = JSON.object([
        ("note", .string("ChaCha20-Poly1305. sealedHex is nonce||ciphertext||tag, the bytes that are fragmented.")),
        ("cases", .array([
            aeadCase(
                name: "text-delta", key: h2t, room: roomHex, sender: "host", seq: 2,
                plaintext: #"{"t":"evt","name":"agent.event","data":{"sessionId":"0123456789abcdef0123456789abcdef","eventSeq":1,"event":{"type":"text_delta","text":"你好"}}}"#,
                nonce: "c0ffee000102030405060708"
            ),
            aeadCase(
                name: "rpc", key: t2h, room: roomHex, sender: "terminal", seq: 2,
                plaintext: #"{"t":"rpc","id":"00112233445566778899aabbccddeeff","method":"sessions.send","params":{"liveId":"fedcba98765432100123456789abcdef","text":"hi","clientId":"11112222333344445555666677778888"}}"#,
                nonce: "0badf00d0e0f101112131415"
            ),
            aeadCase(
                name: "empty-json-object", key: h2t, room: roomHex, sender: "host", seq: 7,
                plaintext: "{}",
                nonce: "deadbeefcafebabe00000001"
            ),
        ])),
    ])

    var fragments: [JSON] = []
    for total in [1, 65535, 65536, 65537, 131072, 196608, 8388608] {
        let chunks = (total + chunkSize - 1) / chunkSize
        let offsets = (0..<chunks).map { JSON.int($0 * chunkSize) }
        fragments.append(.object([
            ("total", .int(total)),
            ("chunks", .int(chunks)),
            ("lastLength", .int(total - chunkSize * (chunks - 1))),
            ("offsets", .array(offsets)),
        ]))
    }

    let fragment = JSON.object([
        ("note", .string("chunkSize is fixed; a message must never be split on another boundary.")),
        ("chunkSize", .int(chunkSize)),
        ("cases", .array(fragments)),
    ])

    let seqs: [UInt64] = [1, 3, 2, 2, 1, 0, 66, 2, 3, 3, 67, 130, 67, 68, 129, 130, 131]
    var window = ReplayWindow()
    var steps: [JSON] = []
    for seq in seqs {
        steps.append(.object([("seq", .int(Int(seq))), ("accept", .bool(window.accept(seq)))]))
    }
    let replay = JSON.object([
        ("note", .string("Fresh window (max=0, bitmap=0). Apply in order; reject means the frame must be discarded.")),
        ("steps", .array(steps)),
    ])

    let frames = JSON.object([
        ("note", .string("Each json is one WebSocket text frame. Decoders must accept every entry; encoders must emit present:false for the offline presence frame.")),
        ("frames", .array([
            frame(name: "hello-terminal", fields: [
                ("v", .int(2)), ("type", .string("hello")), ("room", .string(roomHex)),
                ("role", .string("terminal")), ("device", .string(deviceHex)),
            ]),
            frame(name: "hello-host", fields: [
                ("v", .int(2)), ("type", .string("hello")), ("room", .string(roomHex)),
                ("role", .string("host")), ("device", .string(deviceHex)),
                ("hostToken", .string(hostToken.base64EncodedString())),
            ]),
            frame(name: "ready-terminal", fields: [
                ("v", .int(2)), ("type", .string("ready")), ("room", .string(roomHex)),
                ("role", .string("terminal")), ("device", .string(deviceHex)),
            ]),
            frame(name: "presence-online", fields: [
                ("v", .int(2)), ("type", .string("presence")), ("present", .bool(true)), ("epoch", .int(3)),
            ]),
            frame(name: "presence-offline", fields: [
                ("v", .int(2)), ("type", .string("presence")), ("present", .bool(false)), ("epoch", .int(3)),
            ]),
            frame(name: "data-terminal", fields: [
                ("v", .int(2)), ("type", .string("data")), ("room", .string(roomHex)),
                ("role", .string("terminal")), ("device", .string(deviceHex)),
                ("seq", .int(2)), ("msgId", .string("00112233445566778899aabbccddeeff")),
                ("chunk", .int(0)), ("chunks", .int(1)), ("total", .int(3)),
                ("payload", .string(Data([1, 2, 3]).base64EncodedString())),
            ]),
            frame(name: "error-auth-failed", fields: [
                ("v", .int(2)), ("type", .string("error")),
                ("code", .string("AUTH_FAILED")), ("message", .string("host token mismatch")),
            ]),
        ])),
    ])

    let files: [(String, JSON)] = [
        ("aead.json", aead),
        ("fragment.json", fragment),
        ("frames.json", frames),
        ("handshake.json", handshake),
        ("replay.json", replay),
    ]

    var sums: [(String, String)] = []
    for (name, value) in files {
        let data = document(value)
        let path = outDirectory + "/" + name
        do {
            try data.write(to: URL(fileURLWithPath: path))
        } catch {
            fail("write \(path): \(error)")
        }
        sums.append((name, hex(sha256(data))))
    }

    let manifest = JSON.object([
        ("version", .int(2)),
        ("files", .object(sums.map { ($0.0, .string($0.1)) })),
    ])
    do {
        try document(manifest).write(to: URL(fileURLWithPath: outDirectory + "/manifest.json"))
    } catch {
        fail("write manifest: \(error)")
    }

    print("wrote \(files.count) vectors + manifest to \(outDirectory)")
    for (name, sum) in sums {
        print("  \(name.padding(toLength: 14, withPad: " ", startingAt: 0)) \(sum)")
    }
}

// MARK: - Entry

var outDirectory = ".."
var arguments = Array(CommandLine.arguments.dropFirst())
while let argument = arguments.first {
    arguments.removeFirst()
    switch argument {
    case "-out", "--out":
        guard let value = arguments.first else { fail("--out needs a directory") }
        arguments.removeFirst()
        outDirectory = value
    default:
        fail("unknown argument \(argument); usage: gen [--out DIR]")
    }
}

if !FileManager.default.fileExists(atPath: outDirectory) {
    fail("output directory \(outDirectory) does not exist")
}
run(outDirectory: outDirectory)
