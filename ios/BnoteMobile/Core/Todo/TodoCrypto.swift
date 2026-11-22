import CryptoKit
import Foundation

/// b-todo's end-to-end crypto, byte-compatible with the web page and the Go
/// server: HKDF-SHA256 for the two secrets and AES-256-GCM for day boxes.
///
/// The same user key derives both the Bearer token and the encryption key. It
/// is therefore trimmed exactly once, here, and the trimmed value is used for
/// both derivations — a key pasted with a trailing newline must not
/// authenticate while failing to decrypt.
enum TodoCrypto {
    static let kdfSalt = Data("b-todo-sync-v1".utf8)
    static let authInfo = Data("b-todo-auth-v1".utf8)
    static let encInfo = Data("b-todo-enc-v1".utf8)
    static let aadPrefix = "b-todo|day|"

    struct KeyMaterial: Sendable {
        let token: String
        let encryptionKey: Data
    }

    static func normalizedKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func derive(_ key: String, info: Data) -> Data {
        let material = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(normalizedKey(key).utf8)),
            salt: kdfSalt,
            info: info,
            outputByteCount: 32
        )
        return material.withUnsafeBytes { Data($0) }
    }

    static func authToken(key: String) -> String {
        base64Raw(derive(key, info: authInfo))
    }

    static func keyMaterial(_ key: String) -> KeyMaterial {
        let normalized = normalizedKey(key)
        return KeyMaterial(
            token: base64Raw(derive(normalized, info: authInfo)),
            encryptionKey: derive(normalized, info: encInfo)
        )
    }

    struct Box: Codable, Sendable, Equatable {
        /// base64 standard raw (no padding)
        let n: String
        let c: String
    }

    static func aad(date: String) -> Data {
        Data((aadPrefix + date).utf8)
    }

    static func seal(key: Data, date: String, plaintext: String, nonce: Data? = nil) throws -> Box {
        let nonceValue = try AES.GCM.Nonce(data: nonce ?? Data((0..<12).map { _ in UInt8.random(in: 0...255) }))
        let sealed = try AES.GCM.seal(
            Data(plaintext.utf8),
            using: SymmetricKey(data: key),
            nonce: nonceValue,
            authenticating: aad(date: date)
        )
        return Box(
            n: base64Raw(Data(nonceValue)),
            c: base64Raw(sealed.ciphertext + sealed.tag)
        )
    }

    static func open(key: Data, date: String, box: Box) throws -> String {
        let nonce = try AES.GCM.Nonce(data: try base64RawDecode(box.n))
        let combined = try base64RawDecode(box.c)
        guard combined.count >= 16 else { throw CryptoError("truncated box") }
        let ciphertext = combined.dropLast(16)
        let tag = combined.suffix(16)
        let sealed = try AES.GCM.SealedBox(
            nonce: nonce,
            ciphertext: ciphertext,
            tag: tag
        )
        let plain = try AES.GCM.open(sealed, using: SymmetricKey(data: key), authenticating: aad(date: date))
        guard let text = String(data: plain, encoding: .utf8) else {
            throw CryptoError("day is not UTF-8")
        }
        return text
    }

    // MARK: - base64 (standard alphabet, no padding)

    static func base64Raw(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    static func base64RawDecode(_ text: String) throws -> Data {
        var value = text
        let remainder = value.count % 4
        if remainder != 0 {
            value += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: value) else {
            throw CryptoError("invalid base64")
        }
        return data
    }
}
