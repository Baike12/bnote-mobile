# AGENTS.md — bnote Mobile conventions

## Project Overview

bnote Mobile is the iPhone client for two self-hosted services:

- **bnote** (the macOS Tauri app): remote coding sessions. The phone connects to a
  Go relay over WSS, the relay forwards opaque E2E frames to the Mac, and the Mac
  drives its existing agent sessions.
- **b-todo** (the Go todo service): an end-to-end encrypted daily todo client. The
  phone talks HTTPS directly to the server; the server only stores AES-256-GCM
  ciphertext.

The repo has three parts:

```
protocol/   versioned wire contract + golden vectors (source of truth)
relay/      stateless Go WebSocket relay (rooms, no payload parsing)
ios/        SwiftUI app (iOS 18+, Swift 6), XcodeGen project
```

The relay never decrypts. All message content is end-to-end encrypted between the
phone and the Mac with X25519 + HKDF-SHA256 + ChaCha20-Poly1305.

## Non-negotiables

- **Secrets stay in the Keychain.** Device private keys and the b-todo user key
  use `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`. Never log, never put them
  in UserDefaults, never send the raw b-todo key to a server.
- **API keys never leave the Mac.** The remote RPC only exposes a redacted model
  catalog. `agent_get_config` must never be forwarded.
- **TLS is pinned.** Pin the leaf SPKI in `PinnedCert.swift`. The Rust client uses
  the same certificate as its only rustls root. Do not disable verification
  globally; a custom verifier may only check the pinned SPKI + validity.
- **One writer per transcript.** Remote-origin sessions are recorded by the Rust
  backend; the desktop must not also write them. Local-origin sessions stay
  frontend-written. `origin_changed` is a one-way handoff.
- **One turn per checkout.** Coding sessions lock by `workdir`; a second send
  returns `WORKDIR_BUSY`.
- **Replay protection.** Every E2E direction has a monotonic `seq` and a 64-entry
  replay window. Reject duplicates and old frames.
- **Face ID.** Cold start and 5 minutes in the background require biometric
  unlock; failure must not render session content.

## Swift

- Swift 6 language mode. No `try!`, no force unwraps outside `@testable` fixtures,
  no `fatalError` on user-reachable paths.
- `@Observable` models have one owner. Views do not mirror model state.
- Every async callback (URLSession, WebSocket, SSE, Task) re-checks the current
  generation/session id before writing state; stale results are dropped.
- Use `NavigationStack`, `List`, `sheet`, SF Symbols. Do not build a custom
  navigation stack or custom chrome.
- All user-facing copy is Chinese; identifiers, comments, and tests are English.

## Go relay

- Stateless: rooms live in memory, no disk, no message logs.
- Never parse or log `payload`. Log only connection metadata.
- Bound everything: frame size, logical message size, terminals per room, IP
  connections, idle time.
- Host authentication uses a `hostToken` that is not in the QR; same-token
  reconnects replace the old host, different tokens get `AUTH_FAILED`.
- `go vet ./...` and `go test ./...` must pass.

## Protocol

`protocol/v1.md` is the contract. Any wire change updates:

1. `protocol/v1.md`
2. `protocol/vectors/manifest.json` and the vectors
3. the Swift tests and the Rust tests

Frames are JSON; `payload` is base64 ciphertext. One logical message is encrypted
once and then split into 64 KiB chunks. `seq`, `msgId`, `chunk`, `chunks`, and
`total` are outside the ciphertext and bound into the AEAD AAD.

## Build and test

```bash
# relay
cd relay && go vet ./... && go test ./...

# iOS (after Xcode 16.4; first run: `xcodebuild -downloadPlatform iOS`)
cd ios && xcodegen generate
xcodebuild test -scheme BnoteMobile \
  -destination 'platform=iOS Simulator,name=iPhone 16'

# toolchain-free checks (no Xcode project needed)
swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift scripts/vector-check/main.swift -o /tmp/vector-check && /tmp/vector-check
swiftc ios/BnoteMobile/Core/Todo/TodoDoc.swift scripts/todo-doc-check/main.swift -o /tmp/todo-doc-check && /tmp/todo-doc-check
swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift ios/BnoteMobile/Core/Transport/RelayWire.swift scripts/wire-check/main.swift -o /tmp/wire-check && /tmp/wire-check
swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift ios/BnoteMobile/Core/Todo/TodoCrypto.swift scripts/todo-crypto-check/main.swift -o /tmp/todo-crypto-check && /tmp/todo-crypto-check
```

Device install and the weekly re-sign:

```bash
DEVELOPMENT_TEAM=ABCDE12345 scripts/install-device.sh   # first install
DEVELOPMENT_TEAM=ABCDE12345 scripts/resign.sh           # every 7 days
```

Project skills under `.claude/skills/` are vendored from two MIT repos; read
`.claude/skills/VENDOR.md` before using them. They never override the iOS 18
target, the Chinese UI copy, or the Swift 6 concurrency rules above.

Xcode 16.4 is the pinned toolchain (macOS 15.3+, iOS 18.5 SDK). The app targets
iOS 18.0 and uses Swift 6.1. Do not introduce iOS 26-only APIs.

## Debugging and verification

- iOS simulator: `xcrun simctl boot`, `xcodebuild test`, screenshots with
  `xcrun simctl io booted screenshot`. Keychain and Face ID simulation work.
- Real device: QR scanning, Face ID, cellular/Wi-Fi switching, and 7-day
  re-signing can only be verified on hardware. Say which result came from which.
- Relay/VPS: `nginx -t` before reload; `curl --cacert` for health and SSE; grep
  logs for a known prompt string and expect zero hits.
- Desktop bnote changes are verified with browseros against
  `http://localhost:1430`, without stealing focus.

## Git

- Conventional Commits in English, imperative mood, subject ≤ 20 words.
- One logical change per commit. Do not mix protocol, relay, and app changes.
- `git commit` / `git push` only when the user asks.
