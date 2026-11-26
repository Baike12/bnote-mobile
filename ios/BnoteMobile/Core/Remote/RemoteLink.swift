import Foundation

/// Owns the connection to the Mac: when to connect, how to reconnect, when to
/// re-handshake, and the fan-out of decrypted events to every observer.
///
/// The relay's presence/epoch is the single trigger: `present:false` means the
/// Mac is offline; `present:true` with a new epoch means a (possibly new) host
/// socket is there and the E2E keys must be re-derived.
@MainActor
final class RemoteLink: ObservableObject {
    enum Status: Equatable {
        case unconfigured
        case connecting
        case macOffline
        case live
        case reconnecting(String)
        case authFailed
        case failed(String)

        var isLive: Bool { self == .live }
    }

    @Published private(set) var status: Status = .unconfigured
    @Published private(set) var deviceId: String?
    @Published private(set) var lastConnectedAt: Date?

    private let deviceName: String
    private var client: RelayClient?
    private var loopTask: Task<Void, Never>?
    private var eventContinuations: [UUID: AsyncStream<JSONValue>.Continuation] = [:]
    private var shouldRun = false
    private var lastEpoch: UInt64?
    private var authFailed = false

    init(deviceName: String) {
        self.deviceName = deviceName
        refreshStoredState()
    }

    // MARK: - Public

    func start() {
        guard !shouldRun else { return }
        shouldRun = true
        authFailed = false
        refreshStoredState()
        guard credentials != nil, deviceId != nil else {
            status = .unconfigured
            return
        }
        let link = self
        loopTask = Task { await link.reconnectLoop() }
    }

    func stop() {
        shouldRun = false
        loopTask?.cancel()
        loopTask = nil
        lastEpoch = nil
        let client = self.client
        self.client = nil
        Task { await client?.close() }
    }

    /// Applies a base URL or remote-key change: the old socket belongs to a
    /// different room, so it is closed and the loop starts over.
    func restart() {
        stop()
        status = .unconfigured
        start()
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

    /// Forgets the remote key. The Mac's key is unchanged, so the phone simply
    /// stops connecting until a new key is pasted.
    func clearCredentials() {
        stop()
        KeychainStore.delete(account: KeychainStore.Account.remoteKey)
        status = .unconfigured
    }

    // MARK: - Connection loop

    private func reconnectLoop() async {
        var delay: Double = 0.5
        while shouldRun && !Task.isCancelled {
            guard let credentials, let deviceId else {
                status = .unconfigured
                return
            }
            status = .connecting
            let client = RelayClient(credentials: credentials, deviceId: deviceId)
            do {
                try await client.open()
            } catch {
                await client.close()
                if !shouldRun || Task.isCancelled { return }
                status = .reconnecting(error.localizedDescription)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                delay = min(delay * 2, 8)
                continue
            }
            self.client = client
            delay = 0.5
            let watcher = Task { await self.watchPresence(client) }
            pumpEvents(client)
            while shouldRun && !Task.isCancelled && self.client === client {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            watcher.cancel()
            await client.close()
            if self.client === client { self.client = nil }
            if authFailed {
                shouldRun = false
                status = .authFailed
                return
            }
            if shouldRun && !Task.isCancelled {
                status = .reconnecting("连接已断开")
            }
        }
    }

    /// Drives the E2E handshake from the relay's presence announcements.
    private func watchPresence(_ client: RelayClient) async {
        let stream = await client.presenceStream()
        for await presence in stream {
            guard shouldRun, !Task.isCancelled, self.client === client else { return }
            guard presence.present else {
                status = .macOffline
                continue
            }
            if status.isLive && presence.epoch == lastEpoch { continue }
            var attempt = 0
            while shouldRun && self.client === client && attempt < 3 {
                if let latest = await client.latestPresenceValue(), !latest.present {
                    status = .macOffline
                    break
                }
                status = .connecting
                do {
                    try await client.handshake(deviceName: deviceName)
                    guard shouldRun, self.client === client else { return }
                    lastEpoch = presence.epoch
                    status = .live
                    lastConnectedAt = Date()
                    break
                } catch {
                    if case RelayClient.RelayError.handshake(let code) = error,
                       code == "AUTH_FAILED"
                    {
                        authFailed = true
                        shouldRun = false
                        status = .authFailed
                        return
                    }
                    attempt += 1
                    status = .macOffline
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
        }
    }

    /// Pumps one client's app events into the shared stream; when the stream
    /// ends the client is gone and the loop reconnects.
    private func pumpEvents(_ client: RelayClient) {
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
        if let stored = KeychainStore.string(account: KeychainStore.Account.deviceId) {
            deviceId = stored
        } else {
            let generated = RelayClient.randomHex(16)
            if (try? KeychainStore.setString(generated, account: KeychainStore.Account.deviceId)) != nil {
                deviceId = generated
            }
        }
        if credentials != nil && status == .unconfigured {
            status = .connecting
        }
    }

    private var credentials: RelayClient.Credentials? {
        guard let keyData = KeychainStore.get(account: KeychainStore.Account.remoteKey),
              keyData.count == 32
        else { return nil }
        let base = ServerEndpoints.baseURL()
        let room = ProtocolCrypto.hexEncode(ProtocolCrypto.deriveRoom(remoteKey: keyData))
        return RelayClient.Credentials(
            baseURL: base,
            relayURL: ServerEndpoints.relay(base),
            room: room,
            psk: ProtocolCrypto.derivePSK(remoteKey: keyData)
        )
    }
}
