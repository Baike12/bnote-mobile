import Foundation

/// Owns the connection to the Mac: when to connect, how to reconnect, and the
/// fan-out of decrypted events to every observer.
///
/// `RelayClient` is single-use by design; this type is the only place that
/// builds one, so the reconnect policy (0.5 s → 8 s backoff) lives here and
/// not inside the transport state machine.
@MainActor
final class RemoteLink: ObservableObject {
    enum Status: Equatable {
        case unpaired
        case connecting
        case live
        case reconnecting(String)
        case revoked
        case failed(String)

        var isLive: Bool { self == .live }
    }

    struct Credentials: Sendable {
        let room: String
        let relayURL: URL
        let macEd: Data
        let macX: Data
    }

    @Published private(set) var status: Status = .unpaired
    @Published private(set) var deviceId: String?
    @Published private(set) var lastConnectedAt: Date?

    private let deviceName: String
    private var client: RelayClient?
    private var loopTask: Task<Void, Never>?
    private var eventContinuations: [UUID: AsyncStream<JSONValue>.Continuation] = [:]
    private var shouldRun = false

    init(deviceName: String) {
        self.deviceName = deviceName
        refreshStoredState()
    }

    // MARK: - Public

    func start() {
        guard !shouldRun else { return }
        shouldRun = true
        refreshStoredState()
        guard credentials() != nil, let deviceId else {
            status = .unpaired
            return
        }
        let link = self
        loopTask = Task { await link.reconnectLoop(deviceId: deviceId) }
    }

    func stop() {
        shouldRun = false
        loopTask?.cancel()
        loopTask = nil
        let client = self.client
        self.client = nil
        Task { await client?.close() }
    }

    /// First pairing from the QR. The relay URL and the Mac keys in the QR are
    /// long-lived; the code inside is one-time and never stored.
    func pair(qr: String) async throws {
        let invite = try PairInvite.parse(qr)
        guard invite.expiresAt > Date() else {
            throw RelayClient.RelayError.handshake("PAIR_EXPIRED")
        }
        stop()
        let deviceId = RelayClient.randomHex(16)
        let client = RelayClient(invite: invite, deviceId: deviceId)
        status = .connecting
        do {
            try await client.open()
            try await client.pair(deviceName: deviceName)
        } catch {
            await client.close()
            status = .failed(error.localizedDescription)
            throw error
        }
        self.client = client
        self.deviceId = deviceId
        self.status = .live
        self.lastConnectedAt = Date()
        refreshStoredState()
        shouldRun = true
        pump(client)
        let link = self
        loopTask = Task { await link.reconnectLoop(deviceId: deviceId) }
    }

    /// The RPC entry point. Throws `MAC_OFFLINE` when no connection is live so
    /// the UI can keep the draft instead of queueing a send.
    func call(_ method: String, _ params: JSONValue = .object([:])) async throws -> JSONValue {
        guard let client, status.isLive else {
            throw RelayClient.RelayError.notConnected
        }
        return try await client.call(method, params)
    }

    func eventStream() -> AsyncStream<JSONValue> {
        AsyncStream { continuation in
            let id = UUID()
            eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.removeContinuation(id) }
            }
        }
    }

    func unpair() {
        stop()
        for account in [
            KeychainStore.Account.deviceId,
            KeychainStore.Account.deviceSecret,
            KeychainStore.Account.devicePublic,
            KeychainStore.Account.macEd,
            KeychainStore.Account.macX,
            KeychainStore.Account.room,
            KeychainStore.Account.relayURL,
        ] {
            KeychainStore.delete(account: account)
        }
        deviceId = nil
        status = .unpaired
    }

    // MARK: - Connection loop

    private func reconnectLoop(deviceId: String) async {
        var delay: Double = 0.5
        while shouldRun && !Task.isCancelled {
            if client != nil, status.isLive {
                // Existing connection is alive; wait for it to finish.
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            guard let credentials = credentials() else {
                status = .unpaired
                return
            }
            status = .connecting
            let invite = PairInvite(
                relayURL: credentials.relayURL,
                room: credentials.room,
                macEd: credentials.macEd,
                macX: credentials.macX,
                code: Data(),
                expiresAt: .distantFuture
            )
            let client = RelayClient(invite: invite, deviceId: deviceId)
            do {
                try await client.open()
                try await client.authenticate()
                self.client = client
                status = .live
                lastConnectedAt = Date()
                delay = 0.5
                pump(client)
            } catch {
                await client.close()
                if !shouldRun || Task.isCancelled { return }
                if let relayError = error as? RelayClient.RelayError,
                   case .handshake(let code) = relayError,
                   code == "DEVICE_REVOKED" || code == "DEVICE_UNKNOWN"
                {
                    status = .revoked
                    shouldRun = false
                    return
                }
                status = .reconnecting(error.localizedDescription)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                delay = min(delay * 2, 8)
            }
        }
    }

    /// Pumps one client's events into the shared stream; when the stream ends
    /// the client is gone and the loop reconnects.
    private func pump(_ client: RelayClient) {
        Task { [weak self] in
            let stream = await client.eventStream()
            for await event in stream {
                await MainActor.run {
                    guard let self else { return }
                    for continuation in self.eventContinuations.values {
                        continuation.yield(event)
                    }
                }
            }
            await MainActor.run {
                guard let self, self.client === client else { return }
                self.client = nil
                if self.shouldRun {
                    self.status = .reconnecting("连接已断开")
                }
            }
        }
    }

    private func removeContinuation(_ id: UUID) {
        eventContinuations[id] = nil
    }

    // MARK: - Stored credentials

    private func refreshStoredState() {
        deviceId = KeychainStore.string(account: KeychainStore.Account.deviceId)
        if credentials() != nil && status == .unpaired {
            status = .connecting
        }
    }

    private func credentials() -> Credentials? {
        guard let room = KeychainStore.string(account: KeychainStore.Account.room),
              let relayText = KeychainStore.string(account: KeychainStore.Account.relayURL),
              let relayURL = URL(string: relayText),
              let macEd = KeychainStore.get(account: KeychainStore.Account.macEd),
              let macX = KeychainStore.get(account: KeychainStore.Account.macX)
        else { return nil }
        return Credentials(room: room, relayURL: relayURL, macEd: macEd, macX: macX)
    }
}
