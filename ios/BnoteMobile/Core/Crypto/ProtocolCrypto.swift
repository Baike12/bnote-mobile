import CryptoKit
import Foundation

/// Every byte-level rule here is fixed by `protocol/v2.md` §6 and locked by
/// the golden vectors in `BnoteMobileTests/Vectors`.
enum ProtocolCrypto {
    static let roomSalt = Data("bnote-relay-v2".utf8)
    static let pskSalt = Data("bnote-e2e-v2".utf8)
    static let chunkSize = 64 * 1024
    static let maxMessage = 8 * 1024 * 1024

    // MARK: - Hex

    static func hexEncode(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func hexDecode(_ text: String) throws -> Data {
        guard text.count.isMultiple(of: 2) else { throw CryptoError("odd hex length") }
        var out = Data(capacity: text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else {
                throw CryptoError("bad hex")
            }
            out.append(byte)
            index = next
        }
        return out
    }

    /// User-entered keys are trimmed and lowercased before decoding.
    static func parseKey(_ text: String) throws -> Data {
        let key = try hexDecode(text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        guard key.count == 32 else { throw CryptoError("key must be 32 bytes") }
        return key
    }

    // MARK: - Derived credentials

    /// `room = HKDF-SHA256(salt "bnote-relay-v2", ikm = key, info "room", 16)`.
    static func deriveRoom(remoteKey: Data) -> Data {
        hkdf(ikm: remoteKey, salt: roomSalt, info: "room", count: 16)
    }

    /// `PSK = HKDF-SHA256(salt "bnote-e2e-v2", ikm = key, info "psk", 32)`.
    static func derivePSK(remoteKey: Data) -> Data {
        hkdf(ikm: remoteKey, salt: pskSalt, info: "psk", count: 32)
    }

    private static func hkdf(ikm: Data, salt: Data, info: String, count: Int) -> Data {
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: salt,
            info: Data(info.utf8),
            outputByteCount: count
        )
        return key.withUnsafeBytes { Data($0) }
    }

    // MARK: - Transcript

    /// `uint32_be(len) || bytes`.
    static func lp(_ value: Data) -> Data {
        var length = UInt32(value.count).bigEndian
        var out = Data(bytes: &length, count: 4)
        out.append(value)
        return out
    }

    /// `TH = SHA256(lp("v2") || lp("handshake") || lp(room) || lp(deviceId) ||
    /// lp(name) || lp(phoneEphPub) || lp(hostEphPub))`. `room` and `deviceId`
    /// enter as their raw bytes, not as hex text.
    static func handshakeTranscript(
        room: String,
        deviceId: String,
        name: String,
        phoneEph: Data,
        hostEph: Data
    ) throws -> Data {
        let roomBytes = try hexDecode(room)
        let device = try hexDecode(deviceId)
        var input = lp(Data("v2".utf8))
        input.append(lp(Data("handshake".utf8)))
        for field in [roomBytes, device, Data(name.utf8), phoneEph, hostEph] {
            input.append(lp(field))
        }
        return Data(SHA256.hash(data: input))
    }

    // MARK: - Keys

    static func x25519Public(secret: Data) throws -> Data {
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secret)
        return key.publicKey.rawRepresentation
    }

    static func newX25519() -> (secret: Data, publicKey: Data) {
        let key = Curve25519.KeyAgreement.PrivateKey()
        return (key.rawRepresentation, key.publicKey.rawRepresentation)
    }

    static func sharedSecret(secret: Data, peerPublic: Data) throws -> Data {
        let privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secret)
        let publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublic)
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
        return shared.withUnsafeBytes { Data($0) }
    }

    static func hmac(key: Data, data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    static func handshakePRK(psk: Data, sharedSecret: Data) -> Data {
        let prk = HKDF<SHA256>.extract(
            inputKeyMaterial: SymmetricKey(data: psk + sharedSecret),
            salt: pskSalt
        )
        return Data(prk)
    }

    /// PRK → the two direction keys and the tag key, all bound to `TH`.
    static func deriveKeys(
        psk: Data,
        sharedSecret: Data,
        transcript: Data
    ) -> (h2t: Data, t2h: Data, kAuth: Data) {
        let prk = handshakePRK(psk: psk, sharedSecret: sharedSecret)
        return (
            expand(prk: prk, info: "bnote|v2|h2t", transcript: transcript),
            expand(prk: prk, info: "bnote|v2|t2h", transcript: transcript),
            expand(prk: prk, info: "bnote|v2|auth", transcript: transcript)
        )
    }

    private static func expand(prk: Data, info: String, transcript: Data) -> Data {
        hmac(key: prk, data: Data(info.utf8) + transcript + Data([0x01]))
    }

    static func hostTag(kAuth: Data, transcript: Data) -> Data {
        tag(kAuth: kAuth, side: "host", transcript: transcript)
    }

    static func phoneTag(kAuth: Data, transcript: Data) -> Data {
        tag(kAuth: kAuth, side: "phone", transcript: transcript)
    }

    private static func tag(kAuth: Data, side: String, transcript: Data) -> Data {
        var input = lp(Data("v2".utf8))
        input.append(lp(Data(side.utf8)))
        input.append(transcript)
        return hmac(key: kAuth, data: input)
    }

    // MARK: - AEAD

    static func aad(room: String, sender: String, seq: UInt64) -> Data {
        Data("bnote|v2|\(room)|\(sender)|\(seq)".utf8)
    }

    static func seal(
        key: Data,
        room: String,
        sender: String,
        seq: UInt64,
        plaintext: Data,
        nonce: ChaChaPoly.Nonce? = nil
    ) throws -> Data {
        let box = try ChaChaPoly.seal(
            plaintext,
            using: SymmetricKey(data: key),
            nonce: nonce ?? ChaChaPoly.Nonce(),
            authenticating: aad(room: room, sender: sender, seq: seq)
        )
        return box.combined
    }

    static func open(
        key: Data,
        room: String,
        sender: String,
        seq: UInt64,
        message: Data
    ) throws -> Data {
        let box = try ChaChaPoly.SealedBox(combined: message)
        return try ChaChaPoly.open(
            box,
            using: SymmetricKey(data: key),
            authenticating: aad(room: room, sender: sender, seq: seq)
        )
    }

    // MARK: - Fragmentation

    static func chunkCount(total: Int) -> Int {
        (total + chunkSize - 1) / chunkSize
    }

    static func chunkLength(total: Int, index: Int) -> Int {
        let chunks = chunkCount(total: total)
        if index + 1 == chunks {
            return total - chunkSize * (chunks - 1)
        }
        return chunkSize
    }
}

struct CryptoError: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

/// The replay window from protocol/v2.md §6.6.
struct ReplayWindow {
    private var max: UInt64 = 0
    private var bits: UInt64 = 0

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
        let bit = UInt64(1) << UInt64(diff)
        if bits & bit != 0 { return false }
        bits |= bit
        return true
    }
}
