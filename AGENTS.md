# AGENTS.md — bnote Mobile conventions

## Project Overview

bnote Mobile is the iPhone client for one self-hosted service, b-todo, reached at a
single base URL (`https://realbaike.tech/bnote` by default):

- **todo**: AES-256-GCM daily-note sync over `base + /todo/api/...`; the server
  stores ciphertext only.
- **remote coding**: a WebSocket relay at `base + /relay/ws` forwards opaque E2E
  frames between the phone and the Mac, and the Mac drives its agent sessions.
- **invest research**: the same remote channel drives the Mac's invest agent
  over its local A-share database and research documents, gated by the Mac's
  separate `allowInvest` remote switch (off by default).

The relay is an internal package of b-todo; it never decrypts.

```
protocol/   versioned wire contract (v2) + golden vectors (source of truth)
ios/        SwiftUI app (iOS 18+, Swift 6), XcodeGen project
scripts/    vector sync, toolchain-free checks, device install / re-sign
```

All message content is end-to-end encrypted with a PSK derived from the remote key
plus ephemeral X25519 (HKDF-SHA256, ChaCha20-Poly1305).

## Non-negotiables

- **Two keys, two jobs.** The todo key authenticates/decrypts daily notes and never
  rotates. The remote key derives the relay room and PSK; rotating it revokes every
  phone and leaves todo data intact. Never merge them.
- **Secrets stay in the Keychain.** Both keys use
  `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`. Never log them, never put them in
  UserDefaults, never send the todo key to a server (only its derived token).
- **System trust only.** No certificate pinning anywhere: URLSession default
  verification, no custom trust evaluation. Swapping the certificate must not
  require an app build.
- **API keys never leave the Mac.** The remote RPC only exposes a redacted model
  catalog. `agent_get_config` must never be forwarded.
- **Invest has its own authority.** The Mac's `allowInvest` switch is separate
  from the project allowlist; while it is off every `invest.*` RPC returns
  `INVEST_DISABLED` and touches neither the database nor disk. Scopes are only
  canonical `stock:<code>` / `sector:<code>`.
- **Computer Use grants are scoped.** `permission.reply {remember:true}` only
  persists a per-app allow for `Computer`; system-input grants stay
  session-scoped. Tool summaries must never echo `Computer` `type` text.
- **Subagent events are filtered.** Child session events carry the child's
  `sessionId`; a phone attached to the parent renders `subagent_start` /
  `subagent_end` and the `Agent` tool output, never the child transcript.
- **One writer per transcript.** Remote-origin sessions are recorded by the Rust
  backend; the desktop must not also write them. `origin_changed` is a one-way
  handoff. Compaction summaries in history are rendered as compact boundaries,
  and silent meta-tools (`ToolSearch`) never become rows.
- **One writer per user message.** An idle send shows an optimistic bubble keyed
  by `clientId`; a send while busy relies on the backend queue (`input_queue`) and
  the delivered `user_message`, never an immediate bubble inside the live answer.
- **One turn per checkout.** Coding sessions lock by `workdir`; a second send
  returns `WORKDIR_BUSY`.
- **Replay protection.** Every E2E direction has a monotonic `seq` and a 64-entry
  replay window. Application traffic starts at seq 2; seq 0/1 are handshake.
- **Presence is not trust.** Presence/epoch only says a host socket exists on the
  relay. Device id and name are self-reported labels, never authenticated identity.
- **Face ID.** Cold start and 5 minutes in the background require biometric
  unlock; failure must not render session content.

## Swift

- Swift 6 language mode. No `try!`, no force unwraps outside `@testable` fixtures,
  no `fatalError` on user-reachable paths.
- `@Observable`/`ObservableObject` models have one owner. Views do not mirror model
  state.
- Every async callback (URLSession, WebSocket, SSE, Task) re-checks the current
  generation/session id before writing state; stale results are dropped.
- Use `NavigationStack`, `List`, `sheet`, SF Symbols. Do not build a custom
  navigation stack or custom chrome.
- All user-facing copy is Chinese; identifiers, comments, and tests are English.

## Protocol

`protocol/v2.md` is the contract. Any wire change updates:

1. `protocol/v2.md`
2. `protocol/vectors/gen/main.swift`, then `./scripts/gen-vectors.sh` and
   `./scripts/sync-vectors.sh` (regenerating unchanged inputs must leave
   `git diff protocol/vectors` empty)
3. the Swift tests and the Rust tests (both load the same files)

Key rules: `room` and `deviceId` enter the transcript as raw bytes; tags use
`k_auth`; `present:false` must serialize; frames are JSON with base64 `payload`;
one logical message is encrypted once and split into 64 KiB chunks with `seq`,
`msgId`, `chunk`, `chunks`, `total` bound into the AAD.

## Build and test

```bash
# toolchain-free checks (no Xcode project needed)
swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift scripts/vector-check/main.swift -o /tmp/vector-check && /tmp/vector-check protocol/vectors
swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift ios/BnoteMobile/Core/Transport/RelayWire.swift scripts/wire-check/main.swift -o /tmp/wire-check && /tmp/wire-check protocol/vectors
swiftc ios/BnoteMobile/Core/Todo/TodoDoc.swift scripts/todo-doc-check/main.swift -o /tmp/todo-doc-check && /tmp/todo-doc-check
swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift ios/BnoteMobile/Core/Todo/TodoCrypto.swift scripts/todo-crypto-check/main.swift -o /tmp/todo-crypto-check && /tmp/todo-crypto-check

# shared remote logic (tool summaries, invest citations, history decoding)
swiftc -swift-version 6 \
  ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift \
  ios/BnoteMobile/Core/Transport/RelayWire.swift \
  ios/BnoteMobile/Core/Transport/SecureChannel.swift \
  ios/BnoteMobile/Core/Transport/RelayClient.swift \
  ios/BnoteMobile/Core/Remote/RemoteLink.swift \
  ios/BnoteMobile/Core/Security/KeychainStore.swift \
  ios/BnoteMobile/Core/Remote/ServerEndpoints.swift \
  ios/BnoteMobile/Core/Remote/RemoteErrorCopy.swift \
  ios/BnoteMobile/Core/Remote/RemoteToolLabel.swift \
  ios/BnoteMobile/Core/Remote/RemoteCitations.swift \
  ios/BnoteMobile/Core/Remote/RemoteSessionTypes.swift \
  ios/BnoteMobile/Core/Remote/RemoteQuestions.swift \
  ios/BnoteMobile/Core/Remote/RemoteSessionStore.swift \
  ios/BnoteMobile/Core/Remote/StreamPacer.swift \
  ios/BnoteMobile/Core/Remote/RemoteHistory.swift \
  ios/BnoteMobile/Core/Remote/CodeStore.swift \
  ios/BnoteMobile/Core/Remote/InvestStore.swift \
  scripts/remote-check/main.swift -o /tmp/remote-check && /tmp/remote-check
swiftc ios/BnoteMobile/Core/Focus/FocusCore.swift scripts/focus-check/main.swift -o /tmp/focus-check && /tmp/focus-check
./scripts/gen-vectors.sh        # rewrite protocol/vectors (Swift + CryptoKit)
./scripts/sync-vectors.sh --check

# iOS (after Xcode 16.4; first run: `xcodebuild -downloadPlatform iOS`)
cd ios && xcodegen generate
xcodebuild test -scheme BnoteMobile -destination 'platform=iOS Simulator,name=iPhone 16'
```

The relay lives in `../b-todo/internal/relay`; run its tests there
(`go vet ./... && go test -race ./...`).

Device install and the weekly re-sign:

```bash
DEVELOPMENT_TEAM=ABCDE12345 scripts/install-device.sh   # first install
DEVELOPMENT_TEAM=ABCDE12345 scripts/resign.sh           # every 7 days
```

Focus mode has two layers: the in-app session (free team) and the Screen Time
shield (paid ADP team, Family Controls). The shield build is opt-in:

```bash
FOCUS_SCREEN_TIME=1 DEVELOPMENT_TEAM=ABCDE12345 scripts/install-device.sh
```

The default build stays installable with a free personal team. Family Controls
is ADP-only, so the shield is never in the default project; see
`docs/focus-mode.md`.

Project skills under `.claude/skills/` are vendored from two MIT repos; read
`.claude/skills/VENDOR.md` before using them. They never override the iOS 18
target, the Chinese UI copy, or the Swift 6 concurrency rules above.

Xcode 16.4 is the pinned toolchain (macOS 15.3+, iOS 18.5 SDK). The app targets
iOS 18.0 and uses Swift 6.1. Do not introduce iOS 26-only APIs.

## Debugging and verification

- iOS simulator: `xcrun simctl boot`, `xcodebuild test`, screenshots with
  `xcrun simctl io booted screenshot`. Keychain and Face ID simulation work.
- Real device: Face ID, cellular/Wi-Fi switching, and 7-day re-signing can only be
  verified on hardware. Say which result came from which.
- Service/VPS: `nginx -t` before reload; check `/bnote/healthz` and
  `/bnote/todo/api/health`; grep logs for a known prompt string and expect zero hits.
- Desktop bnote changes are verified with browseros against
  `http://localhost:1430`, without stealing focus.

## Git

- Conventional Commits in English, imperative mood, subject ≤ 20 words.
- One logical change per commit. Do not mix protocol, relay, and app changes.
- `git commit` / `git push` only when the user asks.
