import Foundation

/// One terminal connection to the Mac through the relay: relay hello, the v2
/// E2E handshake, then RPCs and events (`protocol/v2.md` §3–§8).
///
/// The actor is single-use: after `close` the owner builds a new client. That
/// keeps every per-connection value (ephemeral keys, seq counters, replay
/// window) created in exactly one place and makes reconnect logic the owner's
/// job (`RemoteLink`), not a second state machine inside the transport.
actor RelayClient {
    enum RelayError: Error, LocalizedError, Sendable {
        case notConnected
        case badFrame(String)
        case handshake(String)
        case relay(String, String?)
        case timeout(String)
        case closed(String)
        case crypto(String)

        /// The wire code of an `err` frame, or the relay error code.
        var relayCode: String? {
            if case .relay(let code, _) = self { return code }
            return nil
        }

        var errorDescription: String? {
            switch self {
            case .notConnected: return "尚未连接 Mac"
            case .badFrame(let detail): return "协议帧错误：\(detail)"
            case .handshake(let code): return Self.handshakeText(code)
            case .relay(let code, let message):
                return RemoteErrorCopy.text(code: code, message: message)
            case .timeout(let what): return "超时：\(what)"
            case .closed(let reason): return "连接已断开：\(reason)"
            case .crypto(let detail): return "端到端加密失败：\(detail)"
            }
        }

        private static func handshakeText(_ code: String) -> String {
            switch code {
            case "AUTH_FAILED": return "远程密钥与 Mac 不一致，请在设置里重新填写"
            case "RATE_LIMITED": return "握手尝试过于频繁，请稍后再试"
            case "BAD_FRAME": return "握手帧不合法"
            default: return "握手失败：\(code)"
            }
        }
    }

    struct Credentials: Sendable {
        let baseURL: URL
        let relayURL: URL
        let room: String
        let psk: Data
    }

    struct Presence: Sendable, Equatable {
        let present: Bool
        let epoch: UInt64
    }

    private enum Inbound {
        case relay(RelayFrame)
        case app(JSONValue)
    }

    private struct Pending {
        let continuation: CheckedContinuation<JSONValue, Error>
        let token: UUID
    }

    let credentials: Credentials
    let deviceId: String

    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private var pumpTask: Task<Void, Never>?

    private var assembler = FragmentAssembler()
    private var channel: SecureChannel?

    private var handshakeWaiter: CheckedContinuation<Inbound, Error>?
    private var handshakeToken: UUID?
    private var pending: [String: Pending] = [:]
    private var eventContinuations: [UUID: AsyncStream<JSONValue>.Continuation] = [:]
    private var presenceContinuations: [UUID: AsyncStream<Presence>.Continuation] = [:]
    private var latestPresence: Presence?
    private var closedReason: String?

    init(credentials: Credentials, deviceId: String) {
        self.credentials = credentials
        self.deviceId = deviceId
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 30
        // No delegate: the domain certificate is verified against the system
        // trust store, so replacing it never requires a new app build.
        self.session = URLSession(configuration: configuration)
        self.task = session.webSocketTask(with: credentials.relayURL)
    }

    // MARK: - Lifecycle

    /// Opens the WebSocket and joins the room as a terminal.
    func open() async throws {
        guard closedReason == nil else { throw RelayError.closed(closedReason ?? "") }
        task.resume()
        pumpTask = Task { [weak self] in
            await self?.pump()
        }
        let hello = RelayFrame(
            type: "hello",
            room: credentials.room,
            role: "terminal",
            device: deviceId
        )
        try await sendFrame(hello)
        let inbound = try await waitInbound(timeout: .seconds(15), what: "中继握手")
        guard case .relay(let frame) = inbound, frame.type == "ready" else {
            throw RelayError.badFrame("expected ready")
        }
    }

    /// One v2 handshake: `hs_start` → `hs_reply` → `hs_confirm` → `hs_ok`.
    /// A fresh ephemeral key is generated here, so every epoch change starts
    /// from a new transcript.
    func handshake(deviceName: String) async throws {
        let name = String(deviceName.prefix(64))
        let ephemeral = ProtocolCrypto.newX25519()
        try await sendPlain(.object([
            "t": .string("hs_start"),
            "name": .string(name),
            "eph": .string(ProtocolCrypto.hexEncode(ephemeral.publicKey)),
        ]))
        let reply = try await waitApp(kind: "hs_reply", timeout: .seconds(10))
        guard let hostEphText = reply["eph"]?.stringValue,
              let tagText = reply["tag"]?.stringValue
        else { throw RelayError.badFrame("hs_reply fields") }
        let hostEph = try ProtocolCrypto.hexDecode(hostEphText)
        let hostTag = try ProtocolCrypto.hexDecode(tagText)

        let transcript = try ProtocolCrypto.handshakeTranscript(
            room: credentials.room,
            deviceId: deviceId,
            name: name,
            phoneEph: ephemeral.publicKey,
            hostEph: hostEph
        )
        let shared = try ProtocolCrypto.sharedSecret(secret: ephemeral.secret, peerPublic: hostEph)
        let keys = ProtocolCrypto.deriveKeys(
            psk: credentials.psk,
            sharedSecret: shared,
            transcript: transcript
        )
        let expected = ProtocolCrypto.hostTag(kAuth: keys.kAuth, transcript: transcript)
        guard Self.constantTimeEqual(expected, hostTag) else {
            throw RelayError.handshake("AUTH_FAILED")
        }

        var channel = SecureChannel(
            psk: credentials.psk,
            sharedSecret: shared,
            transcript: transcript,
            room: credentials.room
        )
        self.channel = channel
        let phoneTag = ProtocolCrypto.phoneTag(kAuth: keys.kAuth, transcript: transcript)
        try await sendEncrypted(.object([
            "t": .string("hs_confirm"),
            "tag": .string(ProtocolCrypto.hexEncode(phoneTag)),
        ]))
        _ = try await waitApp(kind: "hs_ok", timeout: .seconds(10))
        channel.beginApplication()
        self.channel = channel
    }

    func close() {
        terminate(reason: "closed by owner")
    }

    func latestPresenceValue() -> Presence? {
        latestPresence
    }

    // MARK: - RPC and events

    func call(
        _ method: String,
        _ params: JSONValue = .object([:]),
        timeout: Duration = .seconds(40)
    ) async throws -> JSONValue {
        guard channel != nil else { throw RelayError.notConnected }
        let id = Self.randomHex(16)
        let token = UUID()
        let body: JSONValue = .object([
            "t": .string("rpc"),
            "id": .string(id),
            "method": .string(method),
            "params": params,
        ])
        try await sendEncrypted(body)
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = Pending(continuation: continuation, token: token)
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expirePending(id: id, token: token)
            }
        }
    }

    func eventStream() -> AsyncStream<JSONValue> {
        AsyncStream { continuation in
            let id = UUID()
            eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeEventStream(id) }
            }
        }
    }

    /// Presence snapshots and changes. The current value is replayed first, so
    /// a subscriber that starts after `ready` cannot miss the snapshot.
    func presenceStream() -> AsyncStream<Presence> {
        AsyncStream { continuation in
            let id = UUID()
            if let latest = latestPresence {
                continuation.yield(latest)
            }
            presenceContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removePresenceStream(id) }
            }
        }
    }

    private func removeEventStream(_ id: UUID) {
        eventContinuations[id] = nil
    }

    private func removePresenceStream(_ id: UUID) {
        presenceContinuations[id] = nil
    }

    private func expirePending(id: String, token: UUID) {
        guard let entry = pending[id], entry.token == token else { return }
        pending[id] = nil
        entry.continuation.resume(throwing: RelayError.timeout(id))
    }

    // MARK: - Wire

    private func pump() async {
        do {
            while !Task.isCancelled {
                let message = try await task.receive()
                let text: String
                switch message {
                case .string(let value): text = value
                case .data: throw RelayError.badFrame("binary frame")
                @unknown default: throw RelayError.badFrame("unknown frame")
                }
                let frame = try JSONDecoder().decode(RelayFrame.self, from: Data(text.utf8))
                try await handle(frame)
            }
        } catch {
            terminate(reason: error.localizedDescription)
        }
    }

    private func handle(_ frame: RelayFrame) async throws {
        switch frame.type {
        case "ping":
            try await sendFrame(RelayFrame(type: "pong"))
        case "pong":
            break
        case "ready":
            resumeHandshake(.relay(frame))
        case "presence":
            guard let present = frame.present else {
                throw RelayError.badFrame("presence without present")
            }
            let presence = Presence(present: present, epoch: frame.epoch ?? 0)
            latestPresence = presence
            for continuation in presenceContinuations.values {
                continuation.yield(presence)
            }
        case "error":
            throw RelayError.relay(frame.code ?? "INTERNAL", frame.message)
        case "data":
            guard let payload = frame.payload, let bytes = Data(base64Encoded: payload) else {
                throw RelayError.badFrame("payload is not base64")
            }
            guard let message = assembler.push(
                msgId: frame.msgId ?? "",
                chunk: frame.chunk ?? 0,
                chunks: frame.chunks ?? 1,
                total: frame.total ?? bytes.count,
                payload: bytes
            ) else { return }
            try await handleMessage(message, seq: frame.seq ?? 0)
        default:
            throw RelayError.badFrame("unexpected type \(frame.type)")
        }
    }

    private func handleMessage(_ message: Data, seq: UInt64) async throws {
        if var channel {
            let plaintext: Data
            do {
                plaintext = try channel.open(seq: seq, message: message)
            } catch {
                throw RelayError.crypto(String(describing: error))
            }
            if seq >= 2 { channel.beginApplication() }
            self.channel = channel
            try await route(app: try decodeValue(plaintext))
        } else {
            try await route(plain: try decodeValue(message))
        }
    }

    private func route(plain value: JSONValue) async throws {
        if value["t"]?.stringValue == "hs_error" {
            let code = value["code"]?.stringValue ?? "INTERNAL"
            failHandshake(RelayError.handshake(code))
            return
        }
        guard handshakeWaiter != nil else {
            // Plaintext after the handshake is a protocol violation; the peer
            // is not who it claims to be.
            if channel != nil { throw RelayError.badFrame("plaintext after handshake") }
            return
        }
        resumeHandshake(.app(value))
    }

    private func route(app value: JSONValue) async throws {
        if handshakeWaiter != nil {
            resumeHandshake(.app(value))
            return
        }
        switch value["t"]?.stringValue {
        case "res", "err":
            guard let id = value["id"]?.stringValue, let entry = pending[id] else { return }
            pending[id] = nil
            if let error = value["error"] {
                entry.continuation.resume(
                    throwing: RelayError.relay(
                        error["code"]?.stringValue ?? "INTERNAL",
                        error["message"]?.stringValue
                    )
                )
            } else {
                entry.continuation.resume(returning: value["result"] ?? .null)
            }
        case "evt":
            for continuation in eventContinuations.values {
                continuation.yield(value)
            }
        default:
            break // Unknown events/methods are ignored (§7.1).
        }
    }

    private func decodeValue(_ data: Data) throws -> JSONValue {
        do {
            return try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw RelayError.badFrame("invalid JSON")
        }
    }

    private func sendPlain(_ value: JSONValue) async throws {
        let body = try JSONEncoder().encode(value)
        try await sendData(body, seq: 0)
    }

    private func sendEncrypted(_ value: JSONValue) async throws {
        guard var channel else { throw RelayError.notConnected }
        let body = try JSONEncoder().encode(value)
        let sealed = try channel.seal(body)
        self.channel = channel
        try await sendData(sealed.message, seq: sealed.seq)
    }

    private func sendData(_ message: Data, seq: UInt64) async throws {
        let chunks = ProtocolCrypto.chunkCount(total: message.count)
        let msgId = Self.randomHex(16)
        for index in 0..<chunks {
            let start = message.startIndex + index * ProtocolCrypto.chunkSize
            let length = ProtocolCrypto.chunkLength(total: message.count, index: index)
            let end = start + length
            let part = message[start..<end]
            let frame = RelayFrame(
                type: "data",
                room: credentials.room,
                role: "terminal",
                device: deviceId,
                seq: seq,
                msgId: msgId,
                chunk: index,
                chunks: chunks,
                total: message.count,
                payload: Data(part).base64EncodedString()
            )
            try await sendFrame(frame)
        }
    }

    private func sendFrame(_ frame: RelayFrame) async throws {
        guard closedReason == nil else { throw RelayError.closed(closedReason ?? "") }
        let data = try JSONEncoder().encode(frame)
        guard let text = String(data: data, encoding: .utf8) else {
            throw RelayError.badFrame("frame is not UTF-8")
        }
        try await task.send(.string(text))
    }

    // MARK: - Handshake waiting

    private func waitInbound(timeout: Duration, what: String) async throws -> Inbound {
        let token = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            handshakeWaiter = continuation
            handshakeToken = token
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expireHandshake(token: token, what: what)
            }
        }
    }

    private func waitApp(kind: String, timeout: Duration) async throws -> JSONValue {
        let inbound = try await waitInbound(timeout: timeout, what: kind)
        guard case .app(let value) = inbound else {
            throw RelayError.badFrame("expected \(kind)")
        }
        let actual = value["t"]?.stringValue
        if actual == "hs_error" {
            throw RelayError.handshake(value["code"]?.stringValue ?? "INTERNAL")
        }
        guard actual == kind else {
            throw RelayError.badFrame("expected \(kind), got \(actual ?? "unknown")")
        }
        return value
    }

    private func expireHandshake(token: UUID, what: String) {
        guard handshakeToken == token, let continuation = handshakeWaiter else { return }
        handshakeWaiter = nil
        handshakeToken = nil
        continuation.resume(throwing: RelayError.timeout(what))
    }

    private func resumeHandshake(_ inbound: Inbound) {
        guard let continuation = handshakeWaiter else { return }
        handshakeWaiter = nil
        handshakeToken = nil
        continuation.resume(returning: inbound)
    }

    private func failHandshake(_ error: Error) {
        guard let continuation = handshakeWaiter else { return }
        handshakeWaiter = nil
        handshakeToken = nil
        continuation.resume(throwing: error)
    }

    // MARK: - Termination

    private func terminate(reason: String) {
        guard closedReason == nil else { return }
        closedReason = reason
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
        pumpTask?.cancel()

        let error = RelayError.closed(reason)
        if let continuation = handshakeWaiter {
            handshakeWaiter = nil
            handshakeToken = nil
            continuation.resume(throwing: error)
        }
        for entry in pending.values {
            entry.continuation.resume(throwing: error)
        }
        pending.removeAll()
        for continuation in eventContinuations.values {
            continuation.finish()
        }
        eventContinuations.removeAll()
        for continuation in presenceContinuations.values {
            continuation.finish()
        }
        presenceContinuations.removeAll()
    }

    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }

    static func randomHex(_ bytes: Int) -> String {
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { buffer in
            if let base = buffer.baseAddress {
                arc4random_buf(base, bytes)
            }
        }
        return ProtocolCrypto.hexEncode(data)
    }
}
