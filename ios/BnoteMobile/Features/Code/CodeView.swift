import SwiftUI

/// The remote coding session: the phone is a view over the Mac's `Session`.
/// Nothing is executed here; every action is an RPC, and every row is either
/// attached history or a sequenced event.
struct CodeView: View {
    @EnvironmentObject private var remote: RemoteLink
    @EnvironmentObject private var code: CodeStore
    @State private var showDiff = false
    @State private var showNewSessionPicker = false
    @State private var questionAnswer = ""

    var body: some View {
        Group {
            switch remote.status {
            case .unconfigured:
                ContentUnavailableView {
                    Label("还没有连接 Mac", systemImage: "laptopcomputer.slash")
                } description: {
                    Text("在设置里填写服务基址与远程密钥；密钥在 Mac 的「设置 → 远程访问」里复制。")
                }
            default:
                if code.liveId == nil {
                    sessionChooser
                } else {
                    chat
                }
            }
        }
        .navigationTitle(code.liveId == nil ? "代码会话" : (code.title.isEmpty ? "代码会话" : code.title))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .sheet(isPresented: $showDiff) {
            DiffSheet()
                .environmentObject(code)
        }
        .task {
            code.bind(remote)
            if remote.status.isLive {
                await code.bootstrap()
                if code.liveId == nil {
                    await code.openMostRecentOrNew()
                }
            }
        }
        .onChange(of: remote.status) { _, status in
            guard status.isLive else { return }
            Task {
                await code.bootstrap()
                if code.liveId == nil {
                    await code.openMostRecentOrNew()
                }
            }
        }
    }

    // MARK: - Session chooser

    private var sessionChooser: some View {
        List {
            Section("项目") {
                if code.projects.isEmpty {
                    Text("Mac 上没有白名单项目。请先在桌面端的远程访问设置里添加项目。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(code.projects) { project in
                    Button {
                        Task {
                            await code.select(project: project)
                            await code.loadSessions(projectId: project.id)
                        }
                    } label: {
                        HStack {
                            Text(project.name)
                            Spacer()
                            if code.selectedProject?.id == project.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            if let project = code.selectedProject {
                Section("会话") {
                    if code.sessions.isEmpty {
                        Text("这个项目还没有会话。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(code.sessions) { session in
                        Button {
                            Task { await code.attach(projectId: session.projectId, transcriptId: session.transcriptId) }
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
                    Button("新建会话", systemImage: "plus") {
                        Task {
                            await code.select(project: project)
                            await code.openMostRecentOrNew()
                        }
                    }
                }
            }
        }
        .refreshable { await code.bootstrap() }
    }

    // MARK: - Chat

    private var chat: some View {
        VStack(spacing: 0) {
            statusBar
            transcript
            if let permission = code.pendingPermission {
                permissionCard(permission)
            }
            if let question = code.pendingQuestion {
                questionCard(question)
            }
            composer
        }
    }

    private var statusBar: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(remote.status.isLive ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if code.running {
                ProgressView().controlSize(.mini)
                Text("运行中")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(code.permissionMode)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private var statusText: String {
        switch remote.status {
        case .live: return "已连接 Mac"
        case .connecting: return "正在连接 Mac…"
        case .reconnecting(let reason): return "重新连接：\(reason)"
        case .macOffline: return "Mac 离线"
        case .authFailed: return "远程密钥不一致"
        case .failed(let reason): return reason
        case .unconfigured: return "未配置"
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(code.rows) { row in
                        rowView(row).id(row.id)
                    }
                    if code.rows.isEmpty {
                        Text("还没有消息。发送一条指令，Mac 上的 agent 会在当前 checkout 里改代码。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.top, 24)
                    }
                }
                .padding()
            }
            .onChange(of: code.rows.count) { _, _ in
                if let last = code.rows.last {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            .onChange(of: code.rows.last?.text) { _, _ in
                if let last = code.rows.last {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
            .onTapGesture {
                UIApplication.shared.sendAction(
                    #selector(UIResponder.resignFirstResponder),
                    to: nil, from: nil, for: nil
                )
            }
        }
    }

    @ViewBuilder
    private func rowView(_ row: CodeStore.ChatRow) -> some View {
        switch row.kind {
        case .user:
            HStack {
                Spacer(minLength: 40)
                Text(row.text)
                    .padding(10)
                    .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 14))
                    .textSelection(.enabled)
            }
        case .assistant:
            Text(row.text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .thinking:
            DisclosureGroup("思考") {
                Text(row.text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .font(.footnote)
        case .tool:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: row.toolFailed ? "xmark.circle" : (row.toolDone ? "checkmark.circle" : "circle.dotted"))
                        .foregroundStyle(row.toolFailed ? Color.red : Color.secondary)
                    Text(row.toolName ?? "tool")
                        .font(.caption.monospaced())
                    Spacer()
                }
                if !row.text.isEmpty {
                    Text(row.text)
                        .font(.caption.monospaced())
                        .lineLimit(row.toolDone ? 6 : 3)
                        .textSelection(.enabled)
                }
            }
            .padding(10)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        case .error:
            Text(row.text)
                .font(.callout)
                .foregroundStyle(.red)
        case .notice:
            Text(row.text)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func permissionCard(_ permission: CodeStore.PendingPermission) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("需要审批：\(permission.tool)", systemImage: "hand.raised")
                    .font(.headline)
                Spacer()
            }
            Text(permission.input)
                .font(.caption.monospaced())
                .lineLimit(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                Button("拒绝", role: .destructive) {
                    Task { await code.replyPermission(allow: false) }
                }
                .buttonStyle(.bordered)
                Button("允许") {
                    Task { await code.replyPermission(allow: true) }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .background(.thinMaterial)
        .overlay(Rectangle().frame(height: 0.5).foregroundStyle(Color(.separator)), alignment: .top)
    }

    private func questionCard(_ question: CodeStore.PendingQuestion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("需要回答", systemImage: "questionmark.bubble")
                .font(.headline)
            Text(question.questions)
                .font(.callout)
            HStack {
                TextField("回答", text: $questionAnswer)
                    .textFieldStyle(.roundedBorder)
                Button("发送") {
                    let answer = questionAnswer
                    questionAnswer = ""
                    Task { await code.replyQuestion(answer) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(questionAnswer.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding()
        .background(.thinMaterial)
        .overlay(Rectangle().frame(height: 0.5).foregroundStyle(Color(.separator)), alignment: .top)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("让 Mac 上的 agent 改代码…", text: $code.draft, axis: .vertical)
                .lineLimit(1...5)
                .textFieldStyle(.roundedBorder)
                .disabled(!remote.status.isLive)
            Button {
                Task { await code.send() }
            } label: {
                Image(systemName: code.running ? "hourglass" : "arrow.up.circle.fill")
                    .font(.title2)
            }
            .disabled(
                !remote.status.isLive
                    || code.running
                    || code.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if code.liveId != nil {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if !code.models.isEmpty {
                        Section("模型") {
                            ForEach(code.models) { entry in
                                Button {
                                    Task { await code.setModel(entry) }
                                } label: {
                                    if code.modelLabel == entry.modelName {
                                        Label(entry.modelName, systemImage: "checkmark")
                                    } else {
                                        Text(entry.modelName)
                                    }
                                }
                            }
                        }
                    }
                    Section("权限") {
                        ForEach(["confirm", "auto", "full", "plan"], id: \.self) { mode in
                            Button {
                                Task { await code.setPermissionMode(mode) }
                            } label: {
                                if code.permissionMode == mode {
                                    Label(mode, systemImage: "checkmark")
                                } else {
                                    Text(mode)
                                }
                            }
                        }
                    }
                    Section {
                        Button("查看本轮改动", systemImage: "doc.text.magnifyingglass") {
                            Task {
                                await code.refreshDiff()
                                showDiff = true
                            }
                        }
                        Button("中止回合", systemImage: "stop.circle", role: .destructive) {
                            Task { await code.abort() }
                        }
                        .disabled(!code.running)
                        Button("切回会话列表", systemImage: "list.bullet") {
                            code.goBackToList()
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
    }
}
