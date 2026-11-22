// Local checks for the relay wire types that need no network: frame JSON,
// fragmentation, and the QR parser.
//
//   swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift \
//          ios/BnoteMobile/Core/Transport/RelayWire.swift \
//          scripts/wire-check/main.swift -o /tmp/wire-check
//   /tmp/wire-check

import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("wire-check: " + message + "\n").utf8))
    exit(1)
}

func expect(_ condition: Bool, _ message: String) {
    if !condition { fail(message) }
}

// 1. Frame JSON matches the relay's field names and omits empty optionals.
let hello = RelayFrame(type: "hello", room: String(repeating: "a", count: 32), role: "terminal", device: String(repeating: "b", count: 32))
let helloJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(hello)) as? [String: Any] ?? [:]
expect(helloJSON["v"] as? Int == 1, "v")
expect(helloJSON["type"] as? String == "hello", "type")
expect(helloJSON["role"] as? String == "terminal", "role")
expect(helloJSON["payload"] == nil, "absent payload")
expect(helloJSON["seq"] == nil || helloJSON["seq"] as? Int == 0, "no seq")

// 2. Fragmentation reassembles a message across several 64 KiB chunks.
var assembler = FragmentAssembler()
let total = 150_000
var message = Data()
for index in 0..<total { message.append(UInt8(index % 251)) }
let chunks = ProtocolCrypto.chunkCount(total: total)
expect(chunks == 3, "chunk count")
var result: Data?
for index in 0..<chunks {
    let start = index * ProtocolCrypto.chunkSize
    let length = ProtocolCrypto.chunkLength(total: total, index: index)
    let part = message.subdata(in: start..<(start + length))
    result = assembler.push(msgId: "m", chunk: index, chunks: chunks, total: total, payload: part)
}
expect(result == message, "reassembled bytes")
// A duplicate chunk invalidates the partial instead of corrupting it.
var dup = FragmentAssembler()
_ = dup.push(msgId: "d", chunk: 0, chunks: 2, total: ProtocolCrypto.chunkSize + 10, payload: Data(repeating: 1, count: ProtocolCrypto.chunkSize))
expect(dup.push(msgId: "d", chunk: 0, chunks: 2, total: ProtocolCrypto.chunkSize + 10, payload: Data(repeating: 1, count: ProtocolCrypto.chunkSize)) == nil, "duplicate chunk")
expect(dup.push(msgId: "d", chunk: 1, chunks: 2, total: ProtocolCrypto.chunkSize + 10, payload: Data(repeating: 2, count: 10)) == nil, "dropped partial")

// 3. Oversize chunk arithmetic is refused.
var big = FragmentAssembler()
expect(big.push(msgId: "x", chunk: 0, chunks: 129, total: 8 * 1024 * 1024 + 1, payload: Data()) == nil, "oversize")

// 4. The QR parser accepts the documented shape and rejects ws://.
let room = String(repeating: "ab", count: 16)
let keyHex = String(repeating: "cd", count: 32)
let codeHex = String(repeating: "ef", count: 16)
let good = "bnote-mobile://pair?v=1&relay=wss%3A%2F%2F101.96.243.197%2Fbnote-relay%2Fws&room=\(room)&mac_ed=\(keyHex)&mac_x=\(keyHex)&code=\(codeHex)&exp=\(Int(Date().timeIntervalSince1970) + 60)"
let invite = try PairInvite.parse(good)
expect(invite.room == room, "room")
expect(invite.relayURL.absoluteString == "wss://101.96.243.197/bnote-relay/ws", "relay url")
do {
    _ = try PairInvite.parse("bnote-mobile://pair?v=2&relay=wss://x&room=\(room)&mac_ed=\(keyHex)&mac_x=\(keyHex)&code=\(codeHex)&exp=1")
    fail("v2 should be rejected")
} catch {}
do {
    _ = try PairInvite.parse(good.replacingOccurrences(of: "wss%3A", with: "ws%3A"))
    fail("ws:// must be rejected")
} catch {}
print("wire-check: all cases passed")
