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
    let e2e = load(root, "e2e.json")
    guard let pair = e2e["pair"] as? [String: Any],
          let auth = e2e["auth"] as? [String: Any]
    else { fail("e2e.json shape") }

    // Pairing.
    let macEdSeed = hex(pair, "macEdSeed")
    let macEd = try Curve25519.Signing.PrivateKey(rawRepresentation: macEdSeed)
        .publicKey.rawRepresentation
    if ProtocolCrypto.hexEncode(macEd) != string(pair, "macEdPub") { fail("macEd pub") }

    let macXSecret = hex(pair, "macXPriv")
    let phoneEphSecret = hex(pair, "phoneEphPriv")
    let macEphSecret = hex(pair, "macEphPriv")
    let macX = try ProtocolCrypto.x25519Public(secret: macXSecret)
    let phoneEph = try ProtocolCrypto.x25519Public(secret: phoneEphSecret)
    let macEph = try ProtocolCrypto.x25519Public(secret: macEphSecret)
    if ProtocolCrypto.hexEncode(macX) != string(pair, "macXPub") { fail("macX pub") }

    let pairTH = ProtocolCrypto.pairTranscript(
        room: string(pair, "room"),
        deviceId: string(pair, "deviceId"),
        macEd: macEd,
        macX: macX,
        phoneEph: phoneEph,
        macEph: macEph
    )
    if ProtocolCrypto.hexEncode(pairTH) != string(pair, "th") { fail("pair th") }

    let pairSS = try ProtocolCrypto.sharedSecret(secret: phoneEphSecret, peerPublic: macEph)
    if ProtocolCrypto.hexEncode(pairSS) != string(pair, "ss") { fail("pair ss") }
    let pairKeys = try ProtocolCrypto.deriveKeys(sharedSecret: pairSS, transcript: pairTH)
    if ProtocolCrypto.hexEncode(pairKeys.h2t) != string(pair, "h2t") { fail("pair h2t") }
    if ProtocolCrypto.hexEncode(pairKeys.t2h) != string(pair, "t2h") { fail("pair t2h") }

    let code = hex(pair, "code")
    let proof = ProtocolCrypto.pairingProof(code: code, transcript: pairTH)
    if ProtocolCrypto.hexEncode(proof) != string(pair, "proof") { fail("pair proof") }

    let signature = try Curve25519.Signing.PrivateKey(rawRepresentation: macEdSeed)
        .signature(for: pairTH)
    // Ed25519 signatures are verified, not compared byte-for-byte: CryptoKit
    // randomizes the nonce (hedged signing), so the same key and message yield
    // a different but equally valid signature than the Go/Rust generator.
    if !ProtocolCrypto.verifySignature(
        publicKey: macEd,
        message: pairTH,
        signature: hex(pair, "sig")
    ) { fail("pair sig verify") }
    if !ProtocolCrypto.verifySignature(publicKey: macEd, message: pairTH, signature: signature) {
        fail("pair verify")
    }

    // Reconnect.
    let phoneStaticSecret = hex(auth, "phoneStaticPriv")
    let phoneStatic = try ProtocolCrypto.x25519Public(secret: phoneStaticSecret)
    if ProtocolCrypto.hexEncode(phoneStatic) != string(auth, "phoneStaticPub") {
        fail("phone static pub")
    }
    let authMacX = hex(auth, "macXPub")
    let authMacEd = hex(auth, "macEdPub")
    let authPhoneEph = try ProtocolCrypto.x25519Public(secret: phoneEphSecret)
    let authMacEph = try ProtocolCrypto.x25519Public(secret: macEphSecret)
    let authTH = ProtocolCrypto.authTranscript(
        room: string(auth, "room"),
        deviceId: string(auth, "deviceId"),
        macEd: authMacEd,
        macX: authMacX,
        phoneStatic: phoneStatic,
        phoneEph: authPhoneEph,
        macEph: authMacEph
    )
    if ProtocolCrypto.hexEncode(authTH) != string(auth, "th") { fail("auth th") }
    let authSS = try ProtocolCrypto.sharedSecret(secret: phoneEphSecret, peerPublic: authMacX)
        + ProtocolCrypto.sharedSecret(secret: phoneStaticSecret, peerPublic: authMacEph)
    if ProtocolCrypto.hexEncode(authSS) != string(auth, "ss") { fail("auth ss") }
    let authKeys = try ProtocolCrypto.deriveKeys(sharedSecret: authSS, transcript: authTH)
    if ProtocolCrypto.hexEncode(authKeys.h2t) != string(auth, "h2t") { fail("auth h2t") }
    if ProtocolCrypto.hexEncode(authKeys.t2h) != string(auth, "t2h") { fail("auth t2h") }
    if !ProtocolCrypto.verifySignature(
        publicKey: authMacEd,
        message: authTH,
        signature: hex(auth, "sig")
    ) { fail("auth sig verify") }

    // AEAD.
    let aead = load(root, "aead.json")
    for caseObject in (aead["cases"] as? [[String: Any]] ?? []) {
        let key = hex(caseObject, "key")
        let nonceBytes = hex(caseObject, "nonce")
        let nonce = try ChaChaPoly.Nonce(data: nonceBytes)
        let plaintext = hex(caseObject, "plaintextHex")
        let aad = string(caseObject, "aad")
        let parts = aad.split(separator: "|", omittingEmptySubsequences: false)
        if parts.count != 5 { fail("aad shape") }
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

    // TLS pin.
    let pin = load(root, "tls-pin.json")
    if string(pin, "spkiSha256Base64").isEmpty { fail("pin empty") }

    print("vector-check: all vectors passed")
} catch {
    fail("threw \(error)")
}
