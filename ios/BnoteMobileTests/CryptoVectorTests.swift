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

    func testHandshakeVector() throws {
        let vector = try load("handshake")
        let remoteKey = try hex(vector, "remoteKey")
        XCTAssertEqual(
            ProtocolCrypto.hexEncode(ProtocolCrypto.deriveRoom(remoteKey: remoteKey)),
            try string(vector, "room")
        )
        let psk = ProtocolCrypto.derivePSK(remoteKey: remoteKey)
        XCTAssertEqual(ProtocolCrypto.hexEncode(psk), try string(vector, "psk"))

        let phoneSecret = try hex(vector, "phoneEphPriv")
        let hostSecret = try hex(vector, "hostEphPriv")
        let phoneEph = try ProtocolCrypto.x25519Public(secret: phoneSecret)
        let hostEph = try ProtocolCrypto.x25519Public(secret: hostSecret)
        XCTAssertEqual(ProtocolCrypto.hexEncode(phoneEph), try string(vector, "phoneEphPub"))
        XCTAssertEqual(ProtocolCrypto.hexEncode(hostEph), try string(vector, "hostEphPub"))

        let th = try ProtocolCrypto.handshakeTranscript(
            room: try string(vector, "room"),
            deviceId: try string(vector, "deviceId"),
            name: try string(vector, "name"),
            phoneEph: phoneEph,
            hostEph: hostEph
        )
        XCTAssertEqual(ProtocolCrypto.hexEncode(th), try string(vector, "th"))

        let ss = try ProtocolCrypto.sharedSecret(secret: phoneSecret, peerPublic: hostEph)
        XCTAssertEqual(ProtocolCrypto.hexEncode(ss), try string(vector, "ss"))
        XCTAssertEqual(
            ProtocolCrypto.hexEncode(ProtocolCrypto.handshakePRK(psk: psk, sharedSecret: ss)),
            try string(vector, "prk")
        )

        let keys = ProtocolCrypto.deriveKeys(psk: psk, sharedSecret: ss, transcript: th)
        XCTAssertEqual(ProtocolCrypto.hexEncode(keys.h2t), try string(vector, "h2t"))
        XCTAssertEqual(ProtocolCrypto.hexEncode(keys.t2h), try string(vector, "t2h"))
        XCTAssertEqual(ProtocolCrypto.hexEncode(keys.kAuth), try string(vector, "kAuth"))
        XCTAssertEqual(
            ProtocolCrypto.hexEncode(ProtocolCrypto.hostTag(kAuth: keys.kAuth, transcript: th)),
            try string(vector, "hostTag")
        )
        XCTAssertEqual(
            ProtocolCrypto.hexEncode(ProtocolCrypto.phoneTag(kAuth: keys.kAuth, transcript: th)),
            try string(vector, "phoneTag")
        )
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
            guard parts.count == 5, parts[1] == "v2", let seq = UInt64(parts[4]) else {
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

    func testFrameVectorsDecode() throws {
        let vector = try load("frames")
        for item in (vector["frames"] as? [[String: Any]] ?? []) {
            guard let name = item["name"] as? String,
                  let text = item["json"] as? String
            else { return XCTFail("frame shape") }
            guard let frame = try? JSONDecoder().decode(RelayFrame.self, from: Data(text.utf8))
            else { return XCTFail("decode \(name)") }
            XCTAssertEqual(frame.v, 2, name)
            if frame.type == "presence" {
                XCTAssertNotNil(frame.present, name)
                XCTAssertNotNil(frame.epoch, name)
            }
        }
        // Offline presence must serialize `false`, not drop the field.
        let frame = RelayFrame(type: "presence", present: false, epoch: 0)
        let encoded = try JSONEncoder().encode(frame)
        let text = String(data: encoded, encoding: .utf8) ?? ""
        XCTAssertTrue(text.contains("\"present\":false"), text)
    }
}
