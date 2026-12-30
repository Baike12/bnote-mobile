import SwiftUI

/// The remote invest research workspace: pick an instrument or sector from
/// the Mac's local database, start or restore a scope session, and read the
/// Mac invest agent's streamed answers with numbered evidence sources.
struct InvestView: View {
    @EnvironmentObject private var remote: RemoteLink
    @Environment(InvestStore.self) private var invest

    var body: some View {
        Group {
            switch remote.status {
            case .unconfigured:
                ContentUnavailableView {
                    Label("还没有连接 Mac", systemImage: "laptopcomputer.slash")
                } description: {
                    Text("在设置里填写服务基址与远程密钥。投资研究只读取这台 Mac 的本地行情库与投资文档。")
                }
            default:
                if invest.investDisabled {
                    disabledView
                } else if invest.liveId == nil {
                    chooser
                } else {
                    chat
                }
            }
        }
        .navigationTitle(invest.liveId == nil ? "投资研究" : (invest.title.isEmpty ? "投资研究" : invest.title))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .task {
            invest.bind(remote)
            if remote.status.isLive {
                if invest.liveId != nil {
                    await invest.resumeAfterReconnect()
                } else {
                    await invest.bootstrap()
                }
            }
        }
        .onChange(of: remote.status) { _, status in
            guard status.isLive else { return }
            Task {
                if invest.liveId != nil {
                    await invest.resumeAfterReconnect()
                    return
                }
                await invest.bootstrap()
            }
        }
        .onChange(of: invest.browse) { _, browse in
            guard browse != .search else { return }
            Task { await invest.refreshList() }
        }
        .task(id: "\(invest.browse.rawValue):\(invest.query)") {
            guard invest.browse == .search else { return }
            let text = invest.query
            if !text.isEmpty {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard !Task.isCancelled, invest.browse == .search else { return }
            await invest.searchStocks(text)
        }
    }

    // MARK: - Disabled by the Mac

    private var disabledView: some View {
        ContentUnavailableView {
            Label("Mac 未开启投资研究访问", systemImage: "lock")
        } description: {
            Text("请在桌面端的「设置 → 远程访问 → 投资研究」打开开关，再回来重试。")
        } actions: {
            Button("重试") {
                Task { await invest.bootstrap() }
            }
        }
    }

    // MARK: - Scope chooser

    private var chooser: some View {
        List {
            Section {
                Picker("浏览方式", selection: Binding(
                    get: { invest.browse },
                    set: { invest.browse = $0 }
                )) {
                    ForEach(InvestStore.Browse.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                if invest.browse == .search {
                    TextField("代码或名称，如 600519 / 茅台", text: Binding(
                        get: { invest.query },
                        set: { invest.query = $0 }
                    ))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                }
            } header: {
                Text("研究范围")
            } footer: {
                Text("行情、财务与文档都来自这台 Mac 的本地数据；回答里的编号引用会列出对应来源。")
            }

            switch invest.browse {
            case .watch:
                Section("自选") {
                    if invest.stocks.isEmpty {
                        Text(invest.loading ? "正在读取…" : "自选为空。在 Mac 的投资工作区加入自选，或切到搜索。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(invest.stocks) { stock in
                        stockRow(stock)
                    }
                }
            case .search:
                Section("搜索结果") {
                    if invest.stocks.isEmpty {
                        Text(searchEmptyText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(invest.stocks) { stock in
                        stockRow(stock)
                    }
                }
            case .sectors:
                Section("板块") {
                    if invest.sectors.isEmpty {
                        Text(invest.loading ? "正在读取…" : "本机行情库里还没有板块数据。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(invest.sectors) { sector in
                        sectorRow(sector)
                    }
                }
            }

            if let scope = invest.selectedScope {
                Section("会话 · \(invest.selectedName)") {
                    if invest.sessions.isEmpty {
                        Text("这个范围还没有研究会话。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(invest.sessions) { session in
                        Button {
                            Task {
                                await invest.attach(scope: scope, transcriptId: session.transcriptId)
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(session.title)
                                    Text(session.origin == "remote" ? "手机发起" : "桌面会话")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if session.running {
                                    ProgressView().controlSize(.small)
                                }
                                if session.pending != nil {
                                    Image(systemName: "exclamationmark.bubble")
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    Button("新建研究会话", systemImage: "plus") {
                        Task { await invest.startSession() }
                    }
                }
            }

            if let error = invest.lastError, !invest.investDisabled {
                Section {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
        .refreshable {
            await invest.refreshList()
            if invest.selectedScope != nil {
                await invest.loadSessions()
            }
        }
    }

    private var searchEmptyText: String {
        if invest.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "输入代码或名称搜索本机标的。"
        }
        return invest.loading ? "正在搜索…" : "没有匹配的标的。"
    }

    private func stockRow(_ stock: InvestStore.Stock) -> some View {
        Button {
            Task { await invest.select(stock: stock) }
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(stock.name)
                    Text(stockLine(stock))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if stock.watch {
                    Image(systemName: "star.fill")
                        .font(.caption)
                        .foregroundStyle(.yellow)
                }
                if invest.selectedScope == stock.scope {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    private func stockLine(_ stock: InvestStore.Stock) -> String {
        var parts = [stock.code]
        if !stock.market.isEmpty { parts.append(stock.market) }
        if !stock.industry.isEmpty { parts.append(stock.industry) }
        return parts.joined(separator: " · ")
    }

    private func sectorRow(_ sector: InvestStore.Sector) -> some View {
        Button {
            Task { await invest.select(sector: sector) }
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(sector.name)
                    Text("\(sector.code) · \(sector.level) 级")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if invest.selectedScope == sector.scope {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    // MARK: - Chat

    private var chat: some View {
        VStack(spacing: 0) {
            RemoteStatusBar(
                remote: remote,
                running: invest.running,
                permissionMode: invest.permissionMode,
                usage: invest.usage,
                contextWindow: invest.contextWindow,
                compacting: invest.compacting
            )
            RemoteTranscriptView(
                store: invest,
                emptyText: "提问这家公司、板块或研究主题；回答里的 [1]、[2] 对应本地行情与文档来源。"
            )
            if let permission = invest.pendingPermission {
                RemotePermissionCard(permission: permission) { allow, feedback, remember in
                    Task { await invest.replyPermission(allow: allow, feedback: feedback, remember: remember) }
                }
                .id(permission.id)
            }
            if let question = invest.pendingQuestion {
                RemoteQuestionCard(question: question) { answer in
                    Task { await invest.replyQuestion(answer) }
                }
                .id(question.id)
            }
            if !invest.queuedInputs.isEmpty {
                RemoteQueueStrip(inputs: invest.queuedInputs)
            }
            RemoteComposer(
                draft: Binding(
                    get: { invest.draft },
                    set: { invest.draft = $0 }
                ),
                placeholder: "让 Mac 上的投资 agent 研究…",
                live: remote.status.isLive
            ) {
                Task { await invest.send() }
            }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if invest.liveId != nil {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    RemoteModelModeMenu(store: invest)
                    Section {
                        Button("中止回合", systemImage: "stop.circle", role: .destructive) {
                            Task { await invest.abort() }
                        }
                        .disabled(!invest.running)
                        Button("切回研究范围", systemImage: "list.bullet") {
                            invest.goBackToList()
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
    }
}
