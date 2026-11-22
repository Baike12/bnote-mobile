import Foundation

/// One terminal connection to the Mac through the relay: relay handshake,
/// E2E pairing/authentication, then RPCs and events (`protocol/v1.md` §3–§6).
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
        case relay(String)
        case timeout(String)
        case closed(String)
        case crypto(String)

        var errorDescription: String? {
            switch self {
            case .notConnected: return "尚未连接 Mac"
            case .badFrame(let detail): return "协议帧错误：\(detail)"
            case .handshake(let code): return Self.handshakeText(code)
            case .relay(let code): return "中继错误：\(code)"
            case .timeout(let what): return "超时：\(what)"
            case .closed(let reason): return "连接已断开：\(reason)"
            case .crypto(let detail): return "端到端加密失败：\(detail)"
            }
        }

        private static func handshakeText(_ code: String) -> String {
            switch code {
            case "PAIR_EXPIRED": return "配对码已过期，请在 Mac 上重新生成二维码"
            case "PAIR_CODE_INVALID": return "配对码不正确"
            case "PAIR_CONSUMED": return "这个二维码已经用过了，请重新生成"
            case "PAIR_CLOSED": return "Mac 上已关闭配对，请重新生成二维码"
            case "PAIR_REJECTED": return "Mac 拒绝了这次配对"
            case "DEVICE_UNKNOWN": return "Mac 不认识这台设备，请重新配对"
            case "DEVICE_REVOKED": return "这台设备已被 Mac 吊销"
            case "AUTH_FAILED": return "身份验证失败，请重新配对"
            default: return "配对失败：\(code)"
            }
        }
    }

    private enum Inbound {
        case relay(RelayFrame)
        case app(JSONValue)
    }

    private struct Pending {
        let continuation: CheckedContinuation<JSONValue, Error>
        let token: UUID
    }

    let invite: PairInvite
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
    private var closedReason: String?

    init(invite: PairInvite, deviceId: String) {
        self.invite = invite
        self.deviceId = deviceId
        let delegate = PinnedTrustDelegate()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        self.task = session.webSocketTask(with: invite.relayURL)
    }

    // MARK: - Lifecycle

    /// Opens the WebSocket, joins the room as a terminal and waits for `ready`.
    func open() async throws {
        guard closedReason == nil else { throw RelayError.closed(closedReason ?? "") }
        task.resume()
        pumpTask = Task { [weak self] in
            await self?.pump()
        }
        let hello = RelayFrame(
            type: "hello",
            room: invite.room,
            role: "terminal",
            device: deviceId
        )
        try await sendFrame(hello)
        let inbound = try await waitInbound(timeout: .seconds(15), what: "中继握手")
        guard case .relay(let frame) = inbound, frame.type == "ready" else {
            throw RelayError.badFrame("expected ready")
        }
    }

    /// First pairing: needs the one-time code from the QR and waits for the
    /// desktop confirmation (up to the protocol's 60 s handshake deadline).
    func pair(deviceName: String) async throws {
        let device = ProtocolCrypto.newX25519()
        let ephemeral = ProtocolCrypto.newX25519()

        try await sendPlain(.object([
            "t": .string("pair_request"),
            "deviceId": .string(deviceId),
            "eph": .string(ProtocolCrypto.hexEncode(ephemeral.publicKey)),
        ]))
        let response = try await waitApp(kind: "pair_response", timeout: .seconds(30))
        guard let macEphText = response["macEph"]?.stringValue,
              let signatureText = response["sig"]?.stringValue
        else { throw RelayError.badFrame("pair_response fields") }
        let macEph = try ProtocolCrypto.hexDecode(macEphText)
        let signature = try ProtocolCrypto.hexDecode(signatureText)

        let transcript = ProtocolCrypto.pairTranscript(
            room: invite.room,
            deviceId: deviceId,
            macEd: invite.macEd,
            macX: invite.macX,
            phoneEph: ephemeral.publicKey,
            macEph: macEph
        )
        guard ProtocolCrypto.verifySignature(
            publicKey: invite.macEd,
            message: transcript,
            signature: signature
        ) else {
            throw RelayError.handshake("PAIR_SIGNATURE")
        }
        let shared = try ProtocolCrypto.sharedSecret(secret: ephemeral.secret, peerPublic: macEph)
        var channel = try SecureChannel(
            sharedSecret: shared,
            transcript: transcript,
            room: invite.room
        )
        self.channel = channel

        let proof = ProtocolCrypto.pairingProof(code: invite.code, transcript: transcript)
        try await sendEncrypted(.object([
            "t": .string("pair_confirm"),
            "proof": .string(ProtocolCrypto.hexEncode(proof)),
            "static": .string(ProtocolCrypto.hexEncode(device.publicKey)),
            "name": .string(deviceName),
        ]))

        let ok = try await waitApp(kind: "pair_ok", timeout: .seconds(55))
        guard ok["t"]?.stringValue == "pair_ok" else {
            throw RelayError.handshake(ok["t"]?.stringValue ?? "PAIR_REJECTED")
        }
        channel.beginApplication()
        self.channel = channel

        try KeychainStore.setString(deviceId, account: KeychainStore.Account.deviceId)
        try KeychainStore.set(device.secret, account: KeychainStore.Account.deviceSecret)
        try KeychainStore.set(device.publicKey, account: KeychainStore.Account.devicePublic)
        try KeychainStore.set(invite.macEd, account: KeychainStore.Account.macEd)
        try KeychainStore.set(invite.macX, account: KeychainStore.Account.macX)
        try KeychainStore.setString(invite.room, account: KeychainStore.Account.room)
        try KeychainStore.setString(invite.relayURL.absoluteString, account: KeychainStore.Account.relayURL)
    }

    /// Reconnect with the stored static key. Throws `DEVICE_UNKNOWN` /
    /// `DEVICE_REVOKED` as `handshake` errors.
    func authenticate() async throws {
        guard let secret = KeychainStore.get(account: KeychainStore.Account.deviceSecret),
              let publicKey = KeychainStore.get(account: KeychainStore.Account.devicePublic),
              let macEd = KeychainStore.get(account: KeychainStore.Account.macEd),
              let macX = KeychainStore.get(account: KeychainStore.Account.macX)
        else { throw RelayError.handshake("DEVICE_UNKNOWN") }

        let ephemeral = ProtocolCrypto.newX25519()
        try await sendPlain(.object([
            "t": .string("auth_request"),
            "deviceId": .string(deviceId),
            "eph": .string(ProtocolCrypto.hexEncode(ephemeral.publicKey)),
        ]))
        let response = try await waitApp(kind: "auth_response", timeout: .seconds(30))
        guard let macEphText = response["macEph"]?.stringValue,
              let signatureText = response["sig"]?.stringValue
        else { throw RelayError.badFrame("auth_response fields") }
        let macEph = try ProtocolCrypto.hexDecode(macEphText)
        let signature = try ProtocolCrypto.hexDecode(signatureText)

        let transcript = ProtocolCrypto.authTranscript(
            room: invite.room,
            deviceId: deviceId,
            macEd: macEd,
            macX: macX,
            phoneStatic: publicKey,
            phoneEph: ephemeral.publicKey,
            macEph: macEph
        )
        guard ProtocolCrypto.verifySignature(
            publicKey: macEd,
            message: transcript,
            signature: signature
        ) else {
            throw RelayError.handshake("AUTH_SIGNATURE")
        }
        // Order is fixed: X25519(phoneEph, macX) || X25519(phoneStatic, macEph).
        var shared = try ProtocolCrypto.sharedSecret(secret: ephemeral.secret, peerPublic: macX)
        shared.append(try ProtocolCrypto.sharedSecret(secret: secret, peerPublic: macEph))
        var channel = try SecureChannel(
            sharedSecret: shared,
            transcript: transcript,
            room: invite.room
        )
        self.channel = channel

        try await sendEncrypted(.object([
            "t": .string("auth_confirm")
        ]))
        let ok = try await waitApp(kind: "auth_ok", timeout: .seconds(30))
        guard ok["t"]?.stringValue == "auth_ok" else {
            throw RelayError.handshake(ok["t"]?.stringValue ?? "AUTH_FAILED")
        }
        channel.beginApplication()
        self.channel = channel
    }

    func close() {
        terminate(reason: "closed by owner")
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

    private func removeEventStream(_ id: UUID) {
        eventContinuations[id] = nil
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
        case "error":
            throw RelayError.relay(frame.code ?? frame.message ?? "INTERNAL")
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
            // The host switches to application traffic right after `pair_ok`
            // (it sends `todo.config` then), possibly before `pair()` resumes.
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
                    throwing: RelayError.relay(error["code"]?.stringValue ?? "INTERNAL")
                )
            } else {
                entry.continuation.resume(returning: value["result"] ?? .null)
            }
        case "evt":
            for continuation in eventContinuations.values {
                continuation.yield(value)
            }
        case "rpc":
            try await handleHostRpc(value)
        default:
            break // Unknown events/methods are ignored (§6.1).
        }
    }

    /// The only host→terminal RPC in v1 is `todo.config`, sent right after
    /// pairing so the user never types the b-todo key on the phone.
    private func handleHostRpc(_ value: JSONValue) async throws {
        guard let id = value["id"]?.stringValue else { return }
        guard value["method"]?.stringValue == "todo.config",
              let params = value["params"],
              let server = params["server"]?.stringValue,
              let key = params["key"]?.stringValue
        else {
            try await sendEncrypted(.object([
                "t": .string("err"),
                "id": .string(id),
                "code": .string("UNKNOWN_METHOD"),
                "message": .string("unsupported host rpc"),
            ]))
            return
        }
        try KeychainStore.setString(server, account: KeychainStore.Account.todoServer)
        try KeychainStore.setString(key, account: KeychainStore.Account.todoKey)
        try await sendEncrypted(.object([
            "t": .string("res"),
            "id": .string(id),
            "result": .object(["saved": .bool(true)]),
        ]))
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
                room: invite.room,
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
        if actual == "pair_denied" {
            throw RelayError.handshake("PAIR_REJECTED")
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
