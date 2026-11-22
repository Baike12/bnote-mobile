import Foundation

extension TodoDoc.Op: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, identity, done, text, toIndex, newText
    }

    private enum Kind: String, Codable {
        case toggle, add, move, edit, delete
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .toggle:
            self = .toggle(
                identity: try container.decode(String.self, forKey: .identity),
                done: try container.decode(Bool.self, forKey: .done)
            )
        case .add:
            self = .add(text: try container.decode(String.self, forKey: .text))
        case .move:
            self = .move(
                identity: try container.decode(String.self, forKey: .identity),
                toIndex: try container.decode(Int.self, forKey: .toIndex)
            )
        case .edit:
            self = .edit(
                identity: try container.decode(String.self, forKey: .identity),
                newText: try container.decode(String.self, forKey: .newText)
            )
        case .delete:
            self = .delete(identity: try container.decode(String.self, forKey: .identity))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .toggle(let identity, let done):
            try container.encode(Kind.toggle, forKey: .type)
            try container.encode(identity, forKey: .identity)
            try container.encode(done, forKey: .done)
        case .add(let text):
            try container.encode(Kind.add, forKey: .type)
            try container.encode(text, forKey: .text)
        case .move(let identity, let toIndex):
            try container.encode(Kind.move, forKey: .type)
            try container.encode(identity, forKey: .identity)
            try container.encode(toIndex, forKey: .toIndex)
        case .edit(let identity, let newText):
            try container.encode(Kind.edit, forKey: .type)
            try container.encode(identity, forKey: .identity)
            try container.encode(newText, forKey: .newText)
        case .delete(let identity):
            try container.encode(Kind.delete, forKey: .type)
            try container.encode(identity, forKey: .identity)
        }
    }
}

/// The phone's view of today's todo document.
///
/// One writer per value: this store owns the per-day cache, the pending op
/// queue and the SSE cursor. Every async result re-reads the day from `days`
/// before writing, because an event or another operation may have replaced it
/// while the request was in flight.
@MainActor
final class TodoStore: ObservableObject {
    enum Connection: Equatable {
        case idle, connecting, live, offline
    }

    struct DayCache: Codable, Sendable {
        var rev: Int
        var content: String?
        var pendingOps: [TodoDoc.Op]
        var pushRetries: Int

        init(rev: Int = 0, content: String? = nil, pendingOps: [TodoDoc.Op] = [], pushRetries: Int = 0) {
            self.rev = rev
            self.content = content
            self.pendingOps = pendingOps
            self.pushRetries = pushRetries
        }
    }

    private struct CacheFile: Codable {
        var version: Int
        var days: [String: DayCache]
    }

    @Published private(set) var day: String
    @Published private(set) var days: [String: DayCache] = [:]
    @Published private(set) var connection: Connection = .idle
    @Published private(set) var lastError: String?
    @Published private(set) var unauthorized = false
    @Published private(set) var configured = false
    @Published private(set) var busy = false

    private let deviceName: String
    private let deviceId: String
    private var material: TodoCrypto.KeyMaterial?
    private var api: TodoAPI?
    private var eventsTask: Task<Void, Never>?
    private var lastSeq: Int?
    private var started = false

    var entries: [TodoDoc.Entry] {
        guard let content = days[day]?.content else { return [] }
        return TodoDoc.entriesOf(content.components(separatedBy: "\n"))
    }

    var pendingCount: Int {
        days[day]?.pendingOps.count ?? 0
    }

    init(deviceName: String) {
        self.deviceName = deviceName
        self.day = TodoDoc.dayKey()
        if let stored = KeychainStore.string(account: KeychainStore.Account.todoDeviceId) {
            self.deviceId = stored
        } else {
            let generated = RelayClient.randomHex(16)
            try? KeychainStore.setString(generated, account: KeychainStore.Account.todoDeviceId)
            self.deviceId = generated
        }
    }

    // MARK: - Lifecycle

    func start() async {
        guard !started || !configured else { return }
        started = true
        loadConfig()
        guard configured else { return }
        loadCache()
        connectEvents()
        await loadSummaries()
        await ensureContent(day)
    }

    /// Re-reads the key and server from the Keychain so a pairing or a manual
    /// edit in Settings takes effect.
    func loadConfig() {
        guard let key = KeychainStore.string(account: KeychainStore.Account.todoKey),
              let server = KeychainStore.string(account: KeychainStore.Account.todoServer),
              let url = URL(string: server),
              url.scheme == "https"
        else {
            configured = false
            api = nil
            material = nil
            return
        }
        let material = TodoCrypto.keyMaterial(key)
        self.material = material
        self.api = TodoAPI(base: url, token: material.token)
        self.configured = true
        self.unauthorized = false
    }

    func restartAfterConfigChange() async {
        eventsTask?.cancel()
        connection = .idle
        lastSeq = nil
        started = false
        await start()
    }

    func select(day: String) async {
        self.day = day
        await ensureContent(day)
    }

    // MARK: - Local operations

    func add(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await perform(.add(text: trimmed))
    }

    func toggle(_ entry: TodoDoc.Entry) async {
        await perform(.toggle(identity: entry.identity, done: !entry.done))
    }

    func edit(_ entry: TodoDoc.Entry, newText: String) async {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != entry.identity else { return }
        await perform(.edit(identity: entry.identity, newText: trimmed))
    }

    func delete(_ entry: TodoDoc.Entry) async {
        await perform(.delete(identity: entry.identity))
    }

    func move(_ entry: TodoDoc.Entry, toIndex: Int) async {
        await perform(.move(identity: entry.identity, toIndex: toIndex))
    }

    func perform(_ op: TodoDoc.Op) async {
        guard configured, !unauthorized else { return }
        let date = day
        await ensureContent(date)
        guard var cache = days[date], let base = cache.content else { return }
        let next: String
        do {
            next = try TodoDoc.apply(base, op: op, today: TodoDoc.todayStamp())
        } catch {
            // The entry vanished (another device edited the same day): drop
            // the stale content and let the refresh show the truth.
            cache.content = nil
            days[date] = cache
            await ensureContent(date)
            lastError = "该待办已在其他端被修改，已刷新"
            return
        }
        cache.content = next
        cache.pendingOps.append(op)
        cache.pushRetries = 0
        days[date] = cache
        persist()
        await push(date)
    }

    // MARK: - Sync

    func refresh() async {
        guard configured else { return }
        await loadSummaries()
        if var cache = days[day] {
            cache.content = nil
            days[day] = cache
        }
        await ensureContent(day)
        if let pending = days[day]?.pendingOps, !pending.isEmpty {
            await push(day)
        }
    }

    func forcePull() async {
        guard configured, let api else { return }
        do {
            let summaries = try await api.listDays()
            days = summaries.reduce(into: [:]) { result, summary in
                result[summary.date] = DayCache(rev: summary.rev)
            }
            if days[day] == nil { days[day] = DayCache() }
            await ensureContent(day)
            persist()
            lastError = "已拉取 \(summaries.count) 天的记录"
        } catch {
            lastError = error.localizedDescription
        }
    }

    func forcePush() async {
        guard let cache = days[day], cache.content != nil else {
            lastError = "这一天还没有本地内容"
            return
        }
        days[day]?.pendingOps = []
        days[day]?.pushRetries = 0
        let ok = await push(day, force: true)
        lastError = ok ? "已用这台手机的内容覆盖服务器上这一天" : "覆盖失败，请检查网络后重试"
    }

    private func loadSummaries() async {
        guard let api else { return }
        do {
            let summaries = try await api.listDays()
            for summary in summaries {
                if let cache = days[summary.date], cache.rev >= summary.rev { continue }
                var cache = days[summary.date] ?? DayCache()
                cache.rev = max(cache.rev, summary.rev)
                days[summary.date] = cache
            }
            persist()
        } catch TodoAPI.APIError.status(401, _) {
            markUnauthorized()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func ensureContent(_ date: String) async {
        guard configured, let api, let material else { return }
        if let cache = days[date], cache.content != nil { return }
        do {
            let doc = try await api.getDay(date)
            // A live event may have moved the cache ahead while we waited.
            let currentRev = days[date]?.rev ?? 0
            guard let doc else {
                if days[date]?.content == nil {
                    days[date] = DayCache(rev: currentRev, content: "")
                }
                persist()
                return
            }
            guard currentRev <= doc.rev else { return }
            let content = try TodoCrypto.open(
                key: material.encryptionKey,
                date: date,
                box: TodoCrypto.Box(n: doc.n, c: doc.c)
            )
            var cache = days[date] ?? DayCache()
            cache.rev = max(doc.rev, cache.rev)
            cache.content = content
            days[date] = cache
            persist()
        } catch TodoAPI.APIError.status(401, _) {
            markUnauthorized()
        } catch {
            lastError = error.localizedDescription
            connection = .offline
        }
    }

    /// Web-compatible push: a 409 replays every pending op, in order, onto the
    /// fresh server content; three conflicts stop the retry loop.
    @discardableResult
    private func push(_ date: String, force: Bool = false) async -> Bool {
        guard configured, let api, let material else { return false }
        guard let cache = days[date], let content = cache.content else { return false }
        let box: TodoCrypto.Box
        do {
            box = try TodoCrypto.seal(
                key: material.encryptionKey,
                date: date,
                plaintext: content
            )
        } catch {
            lastError = "无法加密这一天：\(error)"
            return false
        }

        do {
            let outcome = try await api.putDay(
                date,
                body: TodoAPI.PutBody(
                    baseRev: force ? 0 : cache.rev,
                    force: force ? true : nil,
                    n: box.n,
                    c: box.c,
                    deviceId: deviceId,
                    deviceName: deviceName
                )
            )
            switch outcome {
            case .ok(let rev):
                guard var latest = days[date] else { return true }
                latest.rev = rev
                latest.pendingOps = []
                latest.pushRetries = 0
                days[date] = latest
                persist()
                connection = .live
                return true

            case .unauthorized:
                markUnauthorized()
                return false

            case .failed(let status):
                lastError = "推送失败（HTTP \(status)）"
                return false

            case .conflict(let rev, let n, let c, _):
                guard var latest = days[date] else { return false }
                guard !latest.pendingOps.isEmpty else { return false }
                if latest.pushRetries >= 3 {
                    lastError = "同步冲突太多次，已停止重试，请下拉刷新"
                    return false
                }
                latest.pushRetries += 1
                days[date] = latest
                if n == nil || c == nil {
                    // The server has no record; our content stands.
                    days[date]?.rev = 0
                    return await push(date)
                }
                let fresh: String
                do {
                    fresh = try TodoCrypto.open(
                        key: material.encryptionKey,
                        date: date,
                        box: TodoCrypto.Box(n: n ?? "", c: c ?? "")
                    )
                } catch {
                    lastError = "远端内容无法解密（密钥不一致？）"
                    return false
                }
                guard let current = days[date] else { return false }
                var replayed = fresh
                var failures = 0
                for op in current.pendingOps {
                    do {
                        replayed = try TodoDoc.apply(replayed, op: op, today: TodoDoc.todayStamp())
                    } catch {
                        failures += 1
                    }
                }
                if failures == current.pendingOps.count {
                    days[date] = DayCache(rev: rev, content: fresh)
                    persist()
                    lastError = "该待办已在其他端被修改，已加载最新内容"
                    return false
                }
                var merged = current
                merged.rev = rev
                merged.content = replayed
                days[date] = merged
                persist()
                return await push(date)
            }
        } catch {
            lastError = "推送失败，稍后重试：\(error.localizedDescription)"
            connection = .offline
            return false
        }
    }

    // MARK: - SSE

    private func connectEvents() {
        eventsTask?.cancel()
        eventsTask = Task { [weak self] in
            await self?.runEvents()
        }
    }

    private func runEvents() async {
        var delay: Double = 1
        while !Task.isCancelled {
            guard configured, !unauthorized, let api else {
                connection = .idle
                return
            }
            do {
                connection = .connecting
                let bytes = try await api.eventStream(lastSeq: lastSeq)
                connection = .live
                delay = 1
                var parser = SSEParser()
                for try await line in bytes.lines {
                    if Task.isCancelled { return }
                    if let event = parser.consume(line: line) {
                        apply(event)
                    }
                }
                connection = .connecting
            } catch {
                if Task.isCancelled { return }
                if case TodoAPI.APIError.status(401, _) = error {
                    markUnauthorized()
                    return
                }
                connection = .offline
            }
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            delay = min(delay * 2, 10)
        }
    }

    private func apply(_ event: TodoSyncEvent) {
        lastSeq = event.seq
        guard let material else { return }
        let content: String
        do {
            content = try TodoCrypto.open(
                key: material.encryptionKey,
                date: event.date,
                box: TodoCrypto.Box(n: event.n, c: event.c)
            )
        } catch {
            lastError = "收到无法解密的更新（密钥不一致？）"
            return
        }
        if event.device == deviceId {
            // Own echo: content is already here; only the revision moves.
            if let cache = days[event.date], event.rev >= cache.rev {
                days[event.date]?.rev = event.rev
                persist()
            }
            return
        }
        if let cache = days[event.date], cache.rev >= event.rev { return }
        var cache = days[event.date] ?? DayCache()
        cache.rev = event.rev
        cache.content = content
        days[event.date] = cache
        persist()
    }

    // MARK: - Persistence

    private var cacheURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appending(path: "bnote-mobile", directoryHint: .isDirectory)
            .appending(path: "todo-cache.json")
    }

    private func loadCache() {
        guard let data = try? Data(contentsOf: cacheURL),
              let file = try? JSONDecoder().decode(CacheFile.self, from: data),
              file.version == 1
        else { return }
        days = file.days
        if days[day] == nil { days[day] = DayCache() }
    }

    private func persist() {
        let file = CacheFile(version: 1, days: days)
        do {
            let url = cacheURL
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(file)
            try data.write(
                to: url,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
        } catch {
            lastError = "无法保存本地缓存：\(error.localizedDescription)"
        }
    }

    private func markUnauthorized() {
        unauthorized = true
        connection = .offline
        lastError = "密钥已失效，请在设置里重新输入"
        eventsTask?.cancel()
    }
}
