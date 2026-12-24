import Foundation

/// The phone-side model of the Mac's invest research: local instruments and
/// sectors (read-only over the Mac's market database), per-scope session
/// history, and the scope session transcript.
///
/// Access is gated by the Mac's separate `allowInvest` switch; every RPC
/// refuses with `INVEST_DISABLED` while it is off and the UI shows how to
/// enable it there.
@MainActor
final class InvestStore: RemoteSessionStore {
    typealias ChatRow = RemoteChatRow
    typealias PendingPermission = RemotePendingPermission
    typealias PendingQuestion = RemotePendingQuestion
    typealias ModelEntry = RemoteModelEntry

    enum Browse: String, CaseIterable, Identifiable {
        case watch, search, sectors

        var id: String { rawValue }

        var label: String {
            switch self {
            case .watch: return "自选"
            case .search: return "搜索"
            case .sectors: return "板块"
            }
        }
    }

    struct Stock: Identifiable, Hashable, Sendable {
        let scope: String
        let code: String
        let market: String
        let name: String
        let industry: String
        let watch: Bool

        var id: String { scope }

        init(scope: String, code: String, market: String, name: String, industry: String, watch: Bool) {
            self.scope = scope
            self.code = code
            self.market = market
            self.name = name
            self.industry = industry
            self.watch = watch
        }

        init?(item: JSONValue) {
            guard let scope = item["scope"]?.stringValue,
                  let code = item["code"]?.stringValue
            else { return nil }
            self.scope = scope
            self.code = code
            self.market = item["market"]?.stringValue ?? ""
            self.name = item["name"]?.stringValue ?? code
            self.industry = item["industry"]?.stringValue ?? ""
            self.watch = item["watch"]?.boolValue ?? false
        }
    }

    struct Sector: Identifiable, Hashable, Sendable {
        let scope: String
        let code: String
        let name: String
        let level: Int

        var id: String { scope }

        init(scope: String, code: String, name: String, level: Int) {
            self.scope = scope
            self.code = code
            self.name = name
            self.level = level
        }

        init?(item: JSONValue) {
            guard let scope = item["scope"]?.stringValue,
                  let code = item["code"]?.stringValue
            else { return nil }
            self.scope = scope
            self.code = code
            self.name = item["name"]?.stringValue ?? code
            self.level = item["level"]?.intValue ?? 0
        }
    }

    struct SessionSummary: Identifiable, Sendable {
        let transcriptId: String
        let liveId: String?
        let scope: String
        let title: String
        let running: Bool
        let origin: String
        let pending: String?
        let model: String?
        let permissionMode: String?
        let updatedAt: Int64?
        var id: String { transcriptId }

        init?(item: JSONValue) {
            guard let transcriptId = item["transcriptId"]?.stringValue,
                  let scope = item["scope"]?.stringValue
            else { return nil }
            self.transcriptId = transcriptId
            self.liveId = item["liveId"]?.stringValue
            self.scope = scope
            let title = item["title"]?.stringValue ?? ""
            self.title = title.isEmpty ? "未命名会话" : title
            self.running = item["running"]?.boolValue ?? false
            self.origin = item["origin"]?.stringValue ?? "local"
            self.pending = item["pending"]?.stringValue
            self.model = item["model"]?.stringValue
            self.permissionMode = item["permissionMode"]?.stringValue
            self.updatedAt = item["updatedAt"]?.doubleValue.map { Int64($0) }
        }
    }

    @Published private(set) var stocks: [Stock] = []
    @Published private(set) var sectors: [Sector] = []
    @Published private(set) var sessions: [SessionSummary] = []
    @Published var browse: Browse = .watch
    @Published var query: String = ""
    @Published private(set) var selectedScope: String?
    @Published private(set) var selectedName: String = ""
    @Published private(set) var selectedCode: String = ""
    @Published private(set) var investDisabled = false
    @Published private(set) var loaded = false

    private var stocksRequest = 0
    private var sectorsRequest = 0

    // MARK: - Lists

    func bootstrap() async {
        guard remoteLink?.status != .unconfigured, remoteLink != nil else { return }
        await refreshList()
        guard !investDisabled else { return }
        if let scope = selectedScope {
            await loadSessions(scope: scope)
        }
    }

    func refreshList() async {
        guard remoteLink != nil else { return }
        switch browse {
        case .watch:
            await reloadStocks(query: "", watchOnly: true)
        case .search:
            await reloadStocks(
                query: query.trimmingCharacters(in: .whitespacesAndNewlines),
                watchOnly: false
            )
        case .sectors:
            await loadSectors()
        }
    }

    func searchStocks(_ text: String) async {
        await reloadStocks(
            query: text.trimmingCharacters(in: .whitespacesAndNewlines),
            watchOnly: false
        )
    }

    private func reloadStocks(query: String, watchOnly: Bool) async {
        stocksRequest += 1
        let token = stocksRequest
        setLoading(true)
        defer { setLoading(false) }
        do {
            let result = try await call(
                "invest.stocks",
                .object([
                    "query": .string(query),
                    "watchOnly": .bool(watchOnly),
                    "limit": .number(50),
                ])
            )
            guard token == stocksRequest else { return }
            stocks = (result["stocks"]?.arrayValue ?? []).compactMap { Stock(item: $0) }
            investDisabled = false
            loaded = true
            clearError()
        } catch {
            guard token == stocksRequest else { return }
            handleInvestError(error)
        }
    }

    func loadSectors() async {
        sectorsRequest += 1
        let token = sectorsRequest
        setLoading(true)
        defer { setLoading(false) }
        do {
            let result = try await call("invest.sectors")
            guard token == sectorsRequest else { return }
            sectors = (result["sectors"]?.arrayValue ?? []).compactMap { Sector(item: $0) }
            investDisabled = false
            loaded = true
            clearError()
        } catch {
            guard token == sectorsRequest else { return }
            handleInvestError(error)
        }
    }

    func select(stock: Stock) async {
        selectedScope = stock.scope
        selectedName = stock.name
        selectedCode = stock.code
        clearError()
        await loadSessions(scope: stock.scope)
    }

    func select(sector: Sector) async {
        selectedScope = sector.scope
        selectedName = sector.name
        selectedCode = sector.code
        clearError()
        await loadSessions(scope: sector.scope)
    }

    func loadSessions(scope: String? = nil) async {
        guard let target = scope ?? selectedScope, remoteLink != nil else { return }
        do {
            let result = try await call(
                "invest.sessions",
                .object(["scope": .string(target)])
            )
            let list = (result["sessions"]?.arrayValue ?? []).compactMap { SessionSummary(item: $0) }
            // A tap on another scope while this one is in flight must not
            // overwrite the newer selection's rows.
            guard selectedScope == target else { return }
            sessions = list
            investDisabled = false
            clearError()
        } catch {
            guard selectedScope == target else { return }
            handleInvestError(error)
        }
    }

    // MARK: - Sessions

    func startSession() async {
        guard let scope = selectedScope else { return }
        await startRemoteSession(
            method: "invest.start",
            params: ["scope": .string(scope)],
            fallbackTitle: selectedName.isEmpty ? scope : selectedName
        )
    }

    func attach(scope: String, transcriptId: String) async {
        if selectedScope != scope {
            selectedScope = scope
            selectedName = scope
            selectedCode = scope
        }
        await attachRemoteSession(
            method: "invest.attach",
            params: [
                "scope": .string(scope),
                "transcriptId": .string(transcriptId),
            ],
            fallbackTitle: selectedName,
            transcriptId: transcriptId
        )
    }

    // MARK: - Hooks

    override func sessionDidClear() {
        Task {
            await loadSessions()
            await refreshList()
        }
    }

    private func handleInvestError(_ error: Error) {
        record(error)
        if (error as? RelayClient.RelayError)?.relayCode == "INVEST_DISABLED" {
            investDisabled = true
            stocks = []
            sectors = []
            sessions = []
        }
    }
}
