import CryptoKit
import XCTest
@testable import BnoteMobile

/// The Swift side of the protocol's golden vectors. Rust loads the same files
/// from `src-tauri/tests/vectors`; a drifting byte order fails on one side.
final class CryptoVectorTests: XCTestCase {
    private func load(_ name: String) throws -> [String: Any] {
        let bundle = Bundle(for: Self.self)
        guard let url = bundle.url(forResource: name, withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw XCTSkip("vector \(name).json is not in the test bundle")
        }
        return object
    }

    private func hex(_ object: [String: Any], _ key: String) throws -> Data {
        try ProtocolCrypto.hexDecode(try string(object, key))
    }

    private func string(_ object: [String: Any], _ key: String) throws -> String {
        guard let value = object[key] as? String else { throw CryptoError("missing \(key)") }
        return value
    }

    func testPairingVector() throws {
        let e2e = try load("e2e")
        guard let pair = e2e["pair"] as? [String: Any] else { return XCTFail("pair") }
        let seed = try hex(pair, "macEdSeed")
        let macEd = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            .publicKey.rawRepresentation
        XCTAssertEqual(ProtocolCrypto.hexEncode(macEd), try string(pair, "macEdPub"))

        let macX = try ProtocolCrypto.x25519Public(secret: try hex(pair, "macXPriv"))
        let phoneEph = try ProtocolCrypto.x25519Public(secret: try hex(pair, "phoneEphPriv"))
        let macEph = try ProtocolCrypto.x25519Public(secret: try hex(pair, "macEphPriv"))
        XCTAssertEqual(ProtocolCrypto.hexEncode(macX), try string(pair, "macXPub"))

        let th = ProtocolCrypto.pairTranscript(
            room: try string(pair, "room"),
            deviceId: try string(pair, "deviceId"),
            macEd: macEd,
            macX: macX,
            phoneEph: phoneEph,
            macEph: macEph
        )
        XCTAssertEqual(ProtocolCrypto.hexEncode(th), try string(pair, "th"))

        let ss = try ProtocolCrypto.sharedSecret(
            secret: try hex(pair, "phoneEphPriv"),
            peerPublic: macEph
        )
        XCTAssertEqual(ProtocolCrypto.hexEncode(ss), try string(pair, "ss"))
        let keys = try ProtocolCrypto.deriveKeys(sharedSecret: ss, transcript: th)
        XCTAssertEqual(ProtocolCrypto.hexEncode(keys.h2t), try string(pair, "h2t"))
        XCTAssertEqual(ProtocolCrypto.hexEncode(keys.t2h), try string(pair, "t2h"))

        let proof = ProtocolCrypto.pairingProof(code: try hex(pair, "code"), transcript: th)
        XCTAssertEqual(ProtocolCrypto.hexEncode(proof), try string(pair, "proof"))

        // CryptoKit hedges the Ed25519 nonce, so verify rather than compare.
        XCTAssertTrue(ProtocolCrypto.verifySignature(
            publicKey: macEd,
            message: th,
            signature: try hex(pair, "sig")
        ))
    }

    func testAuthVector() throws {
        let e2e = try load("e2e")
        guard let auth = e2e["auth"] as? [String: Any] else { return XCTFail("auth") }
        let phoneStatic = try ProtocolCrypto.x25519Public(secret: try hex(auth, "phoneStaticPriv"))
        XCTAssertEqual(ProtocolCrypto.hexEncode(phoneStatic), try string(auth, "phoneStaticPub"))
        let phoneEph = try ProtocolCrypto.x25519Public(secret: try hex(auth, "phoneEphPriv"))
        let macEph = try ProtocolCrypto.x25519Public(secret: try hex(auth, "macEphPriv"))
        let macX = try hex(auth, "macXPub")
        let macEd = try hex(auth, "macEdPub")

        let th = ProtocolCrypto.authTranscript(
            room: try string(auth, "room"),
            deviceId: try string(auth, "deviceId"),
            macEd: macEd,
            macX: macX,
            phoneStatic: phoneStatic,
            phoneEph: phoneEph,
            macEph: macEph
        )
        XCTAssertEqual(ProtocolCrypto.hexEncode(th), try string(auth, "th"))

        let ss = try ProtocolCrypto.sharedSecret(
            secret: try hex(auth, "phoneEphPriv"),
            peerPublic: macX
        ) + ProtocolCrypto.sharedSecret(
            secret: try hex(auth, "phoneStaticPriv"),
            peerPublic: macEph
        )
        XCTAssertEqual(ProtocolCrypto.hexEncode(ss), try string(auth, "ss"))
        let keys = try ProtocolCrypto.deriveKeys(sharedSecret: ss, transcript: th)
        XCTAssertEqual(ProtocolCrypto.hexEncode(keys.h2t), try string(auth, "h2t"))
        XCTAssertEqual(ProtocolCrypto.hexEncode(keys.t2h), try string(auth, "t2h"))

        XCTAssertTrue(ProtocolCrypto.verifySignature(
            publicKey: macEd,
            message: th,
            signature: try hex(auth, "sig")
        ))
    }

    func testAEADVectors() throws {
        let aead = try load("aead")
        for item in (aead["cases"] as? [[String: Any]] ?? []) {
            let key = try hex(item, "key")
            let nonce = try ChaChaPoly.Nonce(data: try hex(item, "nonce"))
            let plaintext = try hex(item, "plaintextHex")
            let aad = try string(item, "aad")
            let parts = aad.split(separator: "|", omittingEmptySubsequences: false)
            XCTAssertEqual(parts.count, 5)
            guard parts.count == 5, let seq = UInt64(parts[4]) else {
                return XCTFail("aad shape")
            }
            let room = String(parts[2])
            let sender = String(parts[3])
            let sealed = try ProtocolCrypto.seal(
                key: key,
                room: room,
                sender: sender,
                seq: seq,
                plaintext: plaintext,
                nonce: nonce
            )
            XCTAssertEqual(ProtocolCrypto.hexEncode(sealed), try string(item, "sealedHex"))
            let opened = try ProtocolCrypto.open(
                key: key,
                room: room,
                sender: sender,
                seq: seq,
                message: sealed
            )
            XCTAssertEqual(opened, plaintext)
        }
    }

    func testReplayVector() throws {
        let vector = try load("replay")
        var window = ReplayWindow()
        for item in (vector["steps"] as? [[String: Any]] ?? []) {
            let seq = UInt64(item["seq"] as? Int ?? 0)
            let accept = item["accept"] as? Bool ?? false
            XCTAssertEqual(window.accept(seq), accept, "seq \(seq)")
        }
    }

    func testFragmentVector() throws {
        let vector = try load("fragment")
        for item in (vector["cases"] as? [[String: Any]] ?? []) {
            let total = item["total"] as? Int ?? 0
            let chunks = item["chunks"] as? Int ?? 0
            let last = item["lastLength"] as? Int ?? 0
            XCTAssertEqual(ProtocolCrypto.chunkCount(total: total), chunks)
            XCTAssertEqual(ProtocolCrypto.chunkLength(total: total, index: chunks - 1), last)
        }
    }

    func testPinnedCertificateValue() {
        XCTAssertEqual(PinnedCert.spkiSHA256Base64.count, 44)
        XCTAssertTrue(PinnedCert.host.contains("."))
    }
}
