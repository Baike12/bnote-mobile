import CryptoKit
import Foundation

/// Every byte-level rule here is fixed by `protocol/v1.md` §5 and locked by
/// the golden vectors in `BnoteMobileTests/Vectors`.
enum ProtocolCrypto {
    static let salt = Data("bnote-e2e-v1".utf8)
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

    // MARK: - Transcript

    /// `uint32_be(len) || bytes`.
    static func lp(_ value: Data) -> Data {
        var length = UInt32(value.count).bigEndian
        var out = Data(bytes: &length, count: 4)
        out.append(value)
        return out
    }

    static func transcript(tag: String, fields: [Data]) -> Data {
        var input = lp(Data("v1".utf8))
        input.append(lp(Data(tag.utf8)))
        for field in fields {
            input.append(lp(field))
        }
        return Data(SHA256.hash(data: input))
    }

    static func pairTranscript(
        room: String,
        deviceId: String,
        macEd: Data,
        macX: Data,
        phoneEph: Data,
        macEph: Data
    ) -> Data {
        transcript(
            tag: "pair",
            fields: [
                Data(room.utf8), Data(deviceId.utf8), macEd, macX, phoneEph, macEph
            ]
        )
    }

    static func authTranscript(
        room: String,
        deviceId: String,
        macEd: Data,
        macX: Data,
        phoneStatic: Data,
        phoneEph: Data,
        macEph: Data
    ) -> Data {
        transcript(
            tag: "auth",
            fields: [
                Data(room.utf8), Data(deviceId.utf8), macEd, macX,
                phoneStatic, phoneEph, macEph
            ]
        )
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

    /// HKDF-SHA256(salt = "bnote-e2e-v1", ikm = ss, info = th), then the two
    /// direction labels via HKDF-Expand.
    static func deriveKeys(sharedSecret: Data, transcript: Data) throws -> (h2t: Data, t2h: Data) {
        let master = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: sharedSecret),
            salt: salt,
            info: transcript,
            outputByteCount: 32
        )
        let masterData = master.withUnsafeBytes { Data($0) }
        return (
            expand(prk: masterData, label: "bnote|v1|h2t"),
            expand(prk: masterData, label: "bnote|v1|t2h")
        )
    }

    private static func expand(prk: Data, label: String) -> Data {
        hmac(key: prk, data: Data(label.utf8) + Data([0x01]))
    }

    static func pairingProof(code: Data, transcript: Data) -> Data {
        hmac(key: code, data: transcript)
    }

    static func verifySignature(publicKey: Data, message: Data, signature: Data) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else {
            return false
        }
        return key.isValidSignature(signature, for: message)
    }

    // MARK: - AEAD

    static func aad(room: String, sender: String, seq: UInt64) -> Data {
        Data("bnote|v1|\(room)|\(sender)|\(seq)".utf8)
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

/// The replay window from protocol/v1.md §5.7.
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
