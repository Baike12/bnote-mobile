// Verifies TodoCrypto against the web/Go/Rust goldens.
//
//   swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift \
//          ios/BnoteMobile/Core/Todo/TodoCrypto.swift \
//          scripts/todo-crypto-check/main.swift -o /tmp/todo-check
//   /tmp/todo-check

import Foundation

let key = "b-todo-golden-key-01"
let date = "2026-11-19"
let plain = "# 2026-11-19\n\n- [ ] 来自网页的待办\n- [x] 已完成 ✅ 2026-11-19\n"
let goldenToken = "G/XSdSTZajIoHaHB04oXsZ7uxL4LnMomCH92alVBmUI"
let goldenHex =
    "14f333e4e76188d64f932a069699e5abccf1c0957a5be29160e26f638a034af1d7e87ac53a4bfa6403950dc7b226318d4207df301363076143c59f97251d424e98177cff4026063404f4cb025a7d69da537780732547c6ca5c"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("todo-crypto-check: " + message + "\n").utf8))
    exit(1)
}

if TodoCrypto.authToken(key: key) != goldenToken {
    fail("auth token")
}
if TodoCrypto.authToken(key: "  \(key)\n") != goldenToken {
    fail("key is not trimmed consistently")
}

let material = TodoCrypto.keyMaterial(key)
let nonce = Data(repeating: 7, count: 12)
let box = try TodoCrypto.seal(key: material.encryptionKey, date: date, plaintext: plain, nonce: nonce)
let combined = try TodoCrypto.base64RawDecode(box.c)
let hex = combined.map { String(format: "%02x", $0) }.joined()
if hex != goldenHex { fail("ciphertext \(hex)") }
if try TodoCrypto.open(key: material.encryptionKey, date: date, box: box) != plain {
    fail("open")
}

let wrong = TodoCrypto.Box(n: box.n, c: box.c)
do {
    _ = try TodoCrypto.open(key: material.encryptionKey, date: "2026-11-20", box: wrong)
    fail("wrong AAD accepted")
} catch {}

print("todo-crypto-check: all goldens passed")
