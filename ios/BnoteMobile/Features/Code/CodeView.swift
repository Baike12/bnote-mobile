import SwiftUI

/// The remote coding session: the phone is a view over the Mac's `Session`.
/// Nothing is executed here; every action is an RPC, and every row is either
/// attached history or a sequenced event.
struct CodeView: View {
    @EnvironmentObject private var remote: RemoteLink
    @Environment(CodeStore.self) private var code
    @State private var showDiff = false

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
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .sheet(isPresented: $showDiff) {
            DiffSheet()
                .environment(code)
        }
        .task {
            code.bind(remote)
            if remote.status.isLive {
                if code.liveId != nil {
                    await code.bootstrap()
                    await code.resumeAfterReconnect()
                } else {
                    await code.bootstrap()
                    if code.liveId == nil {
                        await code.openMostRecentOrNew()
                    }
                }
            }
        }
        .onChange(of: remote.status) { _, status in
            guard status.isLive else { return }
            Task {
                if code.liveId != nil {
                    await code.bootstrap()
                    await code.resumeAfterReconnect()
                    return
                }
                await code.bootstrap()
                if code.liveId == nil {
                    await code.openMostRecentOrNew()
                }
            }
        }
    }

    /// The header names the checkout (e.g. "cc") while a session is open,
    /// never the 32-hex transcript id the Mac falls back to for new sessions.
    private var navigationTitle: String {
        guard code.liveId != nil else { return "代码会话" }
        return RemoteSessionTitle.header(
            projectName: code.currentProjectName,
            title: code.title,
            transcriptId: code.transcriptId
        )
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
            if code.selectedProject != nil {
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
                                    Text(RemoteSessionTitle.display(
                                        title: session.title,
                                        transcriptId: session.transcriptId
                                    ))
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
                        Task { await code.openMostRecentOrNew() }
                    }
                }
            }
            if let error = code.lastError {
                Section {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
        .refreshable { await code.bootstrap() }
    }

    // MARK: - Chat

    private var chat: some View {
        VStack(spacing: 0) {
            RemoteStatusBar(
                remote: remote,
                running: code.running,
                permissionMode: code.permissionMode,
                usage: code.usage,
                contextWindow: code.contextWindow,
                compacting: code.compacting
            )
            RemoteTranscriptView(
                store: code,
                emptyText: "还没有消息。发送一条指令，Mac 上的 agent 会在当前 checkout 里改代码。"
            )
            if let permission = code.pendingPermission {
                RemotePermissionCard(permission: permission) { allow, feedback, remember in
                    Task { await code.replyPermission(allow: allow, feedback: feedback, remember: remember) }
                }
                .id(permission.id)
            }
            if let question = code.pendingQuestion {
                RemoteQuestionCard(question: question) { answer in
                    Task { await code.replyQuestion(answer) }
                }
                .id(question.id)
            }
            if !code.queuedInputs.isEmpty {
                RemoteQueueStrip(inputs: code.queuedInputs)
            }
            RemoteComposer(
                draft: Binding(get: { code.draft }, set: { code.draft = $0 }),
                placeholder: "让 Mac 上的 agent 改代码…",
                live: remote.status.isLive
            ) {
                Task { await code.send() }
            }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if code.liveId != nil {
            ToolbarItem(placement: .principal) {
                Menu {
                    if !code.projects.isEmpty {
                        Section("切换项目") {
                            ForEach(code.projects) { project in
                                Button {
                                    Task { await code.switchProject(project) }
                                } label: {
                                    if project.id == activeProjectId {
                                        Label(project.name, systemImage: "checkmark")
                                    } else {
                                        Text(project.name)
                                    }
                                }
                            }
                        }
                    }
                    Section("会话") {
                        Button("会话列表", systemImage: "list.bullet") {
                            code.goBackToList()
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(navigationTitle)
                            .font(.headline)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityLabel("切换项目，当前 \(navigationTitle)")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    RemoteModelModeMenu(store: code)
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

    private var activeProjectId: String? {
        code.currentProjectId ?? code.selectedProject?.id
    }
}
