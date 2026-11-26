// Standalone check of the Swift crypto core against protocol/vectors.
//
// Xcode compiles the same assertions through BnoteMobileTests; this runner
// exists so the vectors can be verified on a Mac even before an iOS simulator
// is available:
//
//   swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift \
//          scripts/vector-check/main.swift -o /tmp/bnote-vector-check
//   /tmp/bnote-vector-check protocol/vectors

import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("vector-check: " + message + "\n").utf8))
    exit(1)
}

func load(_ directory: URL, _ name: String) -> [String: Any] {
    let url = directory.appendingPathComponent(name)
    guard let data = try? Data(contentsOf: url),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
        fail("cannot read \(url.path)")
    }
    return object
}

func string(_ object: [String: Any], _ key: String) -> String {
    guard let value = object[key] as? String else { fail("missing \(key)") }
    return value
}

func hex(_ object: [String: Any], _ key: String) -> Data {
    do {
        return try ProtocolCrypto.hexDecode(string(object, key))
    } catch {
        fail("bad hex \(key)")
    }
}

let arguments = CommandLine.arguments
let root = URL(fileURLWithPath: arguments.count > 1 ? arguments[1] : "protocol/vectors")

do {
    // Handshake: remote key → room/PSK → tags.
    let handshake = load(root, "handshake.json")
    let remoteKey = hex(handshake, "remoteKey")
    if ProtocolCrypto.hexEncode(ProtocolCrypto.deriveRoom(remoteKey: remoteKey)) != string(handshake, "room") {
        fail("room")
    }
    let psk = ProtocolCrypto.derivePSK(remoteKey: remoteKey)
    if ProtocolCrypto.hexEncode(psk) != string(handshake, "psk") { fail("psk") }

    let phoneEphSecret = hex(handshake, "phoneEphPriv")
    let hostEphSecret = hex(handshake, "hostEphPriv")
    let phoneEph = try ProtocolCrypto.x25519Public(secret: phoneEphSecret)
    let hostEph = try ProtocolCrypto.x25519Public(secret: hostEphSecret)
    if ProtocolCrypto.hexEncode(phoneEph) != string(handshake, "phoneEphPub") { fail("phone eph pub") }
    if ProtocolCrypto.hexEncode(hostEph) != string(handshake, "hostEphPub") { fail("host eph pub") }

    let th = try ProtocolCrypto.handshakeTranscript(
        room: string(handshake, "room"),
        deviceId: string(handshake, "deviceId"),
        name: string(handshake, "name"),
        phoneEph: phoneEph,
        hostEph: hostEph
    )
    if ProtocolCrypto.hexEncode(th) != string(handshake, "th") { fail("th") }

    let ss = try ProtocolCrypto.sharedSecret(secret: phoneEphSecret, peerPublic: hostEph)
    if ProtocolCrypto.hexEncode(ss) != string(handshake, "ss") { fail("ss") }

    let prk = ProtocolCrypto.handshakePRK(psk: psk, sharedSecret: ss)
    if ProtocolCrypto.hexEncode(prk) != string(handshake, "prk") { fail("prk") }

    let keys = ProtocolCrypto.deriveKeys(psk: psk, sharedSecret: ss, transcript: th)
    if ProtocolCrypto.hexEncode(keys.h2t) != string(handshake, "h2t") { fail("h2t") }
    if ProtocolCrypto.hexEncode(keys.t2h) != string(handshake, "t2h") { fail("t2h") }
    if ProtocolCrypto.hexEncode(keys.kAuth) != string(handshake, "kAuth") { fail("kAuth") }
    if ProtocolCrypto.hexEncode(ProtocolCrypto.hostTag(kAuth: keys.kAuth, transcript: th)) != string(handshake, "hostTag") {
        fail("hostTag")
    }
    if ProtocolCrypto.hexEncode(ProtocolCrypto.phoneTag(kAuth: keys.kAuth, transcript: th)) != string(handshake, "phoneTag") {
        fail("phoneTag")
    }

    // AEAD.
    let aead = load(root, "aead.json")
    for caseObject in (aead["cases"] as? [[String: Any]] ?? []) {
        let key = hex(caseObject, "key")
        let nonceBytes = hex(caseObject, "nonce")
        let nonce = try ChaChaPoly.Nonce(data: nonceBytes)
        let plaintext = hex(caseObject, "plaintextHex")
        let aad = string(caseObject, "aad")
        let parts = aad.split(separator: "|", omittingEmptySubsequences: false)
        if parts.count != 5 || parts[0] != "bnote" || parts[1] != "v2" { fail("aad shape") }
        let room = String(parts[2])
        let sender = String(parts[3])
        guard let seq = UInt64(parts[4]) else { fail("aad seq") }
        let sealed = try ProtocolCrypto.seal(
            key: key,
            room: room,
            sender: sender,
            seq: seq,
            plaintext: plaintext,
            nonce: nonce
        )
        if ProtocolCrypto.hexEncode(sealed) != string(caseObject, "sealedHex") {
            fail("aead seal \(string(caseObject, "name"))")
        }
        let opened = try ProtocolCrypto.open(
            key: key, room: room, sender: sender, seq: seq, message: sealed
        )
        if opened != plaintext { fail("aead open") }
    }

    // Replay.
    var window = ReplayWindow()
    for step in (load(root, "replay.json")["steps"] as? [[String: Any]] ?? []) {
        let seq = UInt64(step["seq"] as? Int ?? 0)
        let expected = step["accept"] as? Bool ?? false
        if window.accept(seq) != expected { fail("replay seq \(seq)") }
    }

    // Fragmentation.
    for caseObject in (load(root, "fragment.json")["cases"] as? [[String: Any]] ?? []) {
        let total = caseObject["total"] as? Int ?? 0
        let chunks = caseObject["chunks"] as? Int ?? 0
        let last = caseObject["lastLength"] as? Int ?? 0
        if ProtocolCrypto.chunkCount(total: total) != chunks { fail("chunks \(total)") }
        if ProtocolCrypto.chunkLength(total: total, index: chunks - 1) != last {
            fail("last \(total)")
        }
    }

    // Frames: every documented v2 frame decodes, and presence:false stays false.
    for frame in (load(root, "frames.json")["frames"] as? [[String: Any]] ?? []) {
        let name = string(frame, "name")
        guard let data = string(frame, "json").data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { fail("frame \(name)") }
        guard object["v"] as? Int == 2 else { fail("frame \(name) v") }
        guard let type = object["type"] as? String else { fail("frame \(name) type") }
        if type == "presence" {
            guard let present = object["present"] as? Bool else { fail("frame \(name) present") }
            if name == "presence-offline" && present { fail("offline presence true") }
            if name == "presence-online" && !present { fail("online presence false") }
        }
        if let token = object["hostToken"] as? String {
            guard let bytes = Data(base64Encoded: token), bytes.count == 32 else {
                fail("frame \(name) hostToken")
            }
        }
    }

    print("vector-check: all vectors passed")
} catch {
    fail("threw \(error)")
}
