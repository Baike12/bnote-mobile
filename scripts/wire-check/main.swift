// Local checks for the relay wire types that need no network: frame JSON and
// fragmentation.
//
//   swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift \
//          ios/BnoteMobile/Core/Transport/RelayWire.swift \
//          scripts/wire-check/main.swift -o /tmp/wire-check
//   /tmp/wire-check protocol/vectors

import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("wire-check: " + message + "\n").utf8))
    exit(1)
}

func expect(_ condition: Bool, _ message: String) {
    if !condition { fail(message) }
}

let arguments = CommandLine.arguments
let root = URL(fileURLWithPath: arguments.count > 1 ? arguments[1] : "protocol/vectors")

// 1. Frame JSON uses the v2 field names and omits empty optionals.
let hello = RelayFrame(
    type: "hello",
    room: String(repeating: "a", count: 32),
    role: "terminal",
    device: String(repeating: "b", count: 32)
)
let helloJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(hello)) as? [String: Any] ?? [:]
expect(helloJSON["v"] as? Int == 2, "v")
expect(helloJSON["type"] as? String == "hello", "type")
expect(helloJSON["role"] as? String == "terminal", "role")
expect(helloJSON["payload"] == nil, "absent payload")
expect(helloJSON["seq"] == nil || helloJSON["seq"] as? Int == 0, "no seq")
expect(helloJSON["present"] == nil, "no present on hello")

// 2. presence:false is serialized, never dropped.
let offline = RelayFrame(type: "presence", present: false, epoch: 3)
let offlineJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(offline)) as? [String: Any] ?? [:]
expect(offlineJSON["present"] as? Bool == false, "offline presence must be false, not absent")
expect(offlineJSON["epoch"] as? Int == 3, "epoch")

// 3. Every documented frame decodes.
guard let framesData = try? Data(contentsOf: root.appendingPathComponent("frames.json")),
      let frames = try? JSONSerialization.jsonObject(with: framesData) as? [String: Any],
      let entries = frames["frames"] as? [[String: Any]]
else { fail("cannot read frames.json") }
for entry in entries {
    guard let name = entry["name"] as? String,
          let json = (entry["json"] as? String)?.data(using: .utf8),
          let frame = try? JSONDecoder().decode(RelayFrame.self, from: json)
    else { fail("frame decode \(entry["name"] ?? "?")") }
    expect(frame.v == 2, "frame \(name) version")
    if frame.type == "presence" {
        expect(frame.present != nil, "frame \(name) present")
    }
}

// 4. Fragmentation reassembles a message across several 64 KiB chunks.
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

// 5. Oversize chunk arithmetic is refused.
var big = FragmentAssembler()
expect(big.push(msgId: "x", chunk: 0, chunks: 129, total: 8 * 1024 * 1024 + 1, payload: Data()) == nil, "oversize")

print("wire-check: all cases passed")
