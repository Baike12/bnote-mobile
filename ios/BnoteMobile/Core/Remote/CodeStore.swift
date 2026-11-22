import Foundation

/// The phone-side model of the Mac's coding sessions.
///
/// It is a view over the backend's session: the Mac's `Session` is the only
/// executor, and every row here comes either from `sessions.attach` history or
/// from a sequenced `agent.event`. The store never invents assistant text —
/// that keeps a reconnect snapshot and the live stream from disagreeing.
@MainActor
final class CodeStore: ObservableObject {
    struct Project: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
    }

    struct SessionSummary: Identifiable, Sendable {
        let transcriptId: String
        let liveId: String?
        let projectId: String
        let title: String
        let running: Bool
        let origin: String
        let pending: String?
        let updatedAt: Int64?
        var id: String { transcriptId }
    }

    struct ChatRow: Identifiable, Equatable {
        enum Kind: Equatable {
            case user, assistant, thinking, tool, error, notice
        }

        let id: String
        var kind: Kind
        var text: String
        var toolName: String?
        var toolDone: Bool
        var toolFailed: Bool
    }

    struct PendingPermission: Equatable {
        let id: String
        let tool: String
        let input: String
    }

    struct PendingQuestion: Equatable {
        let id: String
        let questions: String
    }

    struct ModelEntry: Identifiable, Hashable, Sendable {
        let providerId: String
        let providerName: String
        let modelId: String
        let modelName: String
        let thinkingLevels: [String]
        var id: String { "\(providerId)/\(modelId)" }
    }

    struct DiffFile: Identifiable, Hashable, Sendable {
        let path: String
        let status: String
        let additions: Int
        let deletions: Int
        var id: String { path }
    }

    @Published private(set) var projects: [Project] = []
    @Published private(set) var selectedProject: Project?
    @Published private(set) var sessions: [SessionSummary] = []
    @Published private(set) var liveId: String?
    @Published private(set) var transcriptId: String?
    @Published private(set) var title: String = ""
    @Published private(set) var rows: [ChatRow] = []
    @Published private(set) var running = false
    @Published private(set) var pendingPermission: PendingPermission?
    @Published private(set) var pendingQuestion: PendingQuestion?
    @Published private(set) var models: [ModelEntry] = []
    @Published private(set) var modelLabel: String?
    @Published private(set) var permissionMode: String = "auto"
    @Published private(set) var lastError: String?
    @Published private(set) var loading = false
    @Published private(set) var diffFiles: [DiffFile] = []
    @Published private(set) var checkpointId: String?
    @Published private(set) var canRollback = false

    @Published var draft: String = ""

    private weak var remote: RemoteLink?
    private var eventTask: Task<Void, Never>?
    private var lastEventSeq = 0
    private var ownClientIds: Set<String> = []
    private var currentTurnRow: String?
    private var streamedText = ""

    // MARK: - Wiring

    func bind(_ remote: RemoteLink) {
        guard self.remote !== remote || eventTask == nil else { return }
        self.remote = remote
        eventTask?.cancel()
        let stream = remote.eventStream()
        eventTask = Task { [weak self] in
            for await event in stream {
                self?.handle(event)
            }
        }
    }

    // MARK: - Project and session list

    func bootstrap() async {
        guard let remote else { return }
        if remote.status == .unpaired { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await remote.call("projects.list")
            projects = (result["projects"]?.arrayValue ?? []).compactMap { item in
                guard let id = item["id"]?.stringValue,
                      let name = item["name"]?.stringValue
                else { return nil }
                return Project(id: id, name: name)
            }
            if selectedProject == nil { selectedProject = projects.first }
            if let project = selectedProject {
                await loadSessions(projectId: project.id)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func select(project: Project) async {
        selectedProject = project
        await loadSessions(projectId: project.id)
    }

    func loadSessions(projectId: String) async {
        guard let remote else { return }
        do {
            let result = try await remote.call(
                "sessions.list",
                .object(["projectId": .string(projectId)])
            )
            sessions = (result["sessions"]?.arrayValue ?? []).compactMap { item in
                guard let transcriptId = item["transcriptId"]?.stringValue,
                      let projectId = item["projectId"]?.stringValue
                else { return nil }
                return SessionSummary(
                    transcriptId: transcriptId,
                    liveId: item["liveId"]?.stringValue,
                    projectId: projectId,
                    title: item["title"]?.stringValue ?? "未命名会话",
                    running: item["running"]?.boolValue ?? false,
                    origin: item["origin"]?.stringValue ?? "local",
                    pending: item["pending"]?.stringValue,
                    updatedAt: item["updatedAt"]?.doubleValue.map { Int64($0) }
                )
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Opens the most recent session of the selected project, or starts one.
    func openMostRecentOrNew() async {
        guard let project = selectedProject, let remote else { return }
        if let latest = sessions.first {
            await attach(projectId: latest.projectId, transcriptId: latest.transcriptId)
            return
        }
        do {
            let result = try await remote.call(
                "sessions.start",
                .object([
                    "projectId": .string(project.id),
                    "title": .string("手机会话"),
                ])
            )
            guard let live = result["liveId"]?.stringValue,
                  let transcript = result["transcriptId"]?.stringValue
            else { throw RelayClient.RelayError.badFrame("sessions.start result") }
            liveId = live
            transcriptId = transcript
            title = "手机会话"
            rows = []
            applyState(result["state"])
            await refreshModels()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func attach(projectId: String, transcriptId: String) async {
        guard let remote else { return }
        do {
            let result = try await remote.call(
                "sessions.attach",
                .object([
                    "projectId": .string(projectId),
                    "transcriptId": .string(transcriptId),
                ])
            )
            guard let live = result["liveId"]?.stringValue else {
                throw RelayClient.RelayError.badFrame("attach result")
            }
            self.liveId = live
            self.transcriptId = result["transcriptId"]?.stringValue ?? transcriptId
            self.title = result["title"]?.stringValue ?? ""
            rows = Self.rows(fromHistory: result["history"]?.arrayValue ?? [])
            lastEventSeq = 0
            pendingPermission = nil
            pendingQuestion = nil
            applyState(result["state"])
            await refreshModels()
            await resume()
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Sending and control

    func send() async {
        guard let remote, let liveId else {
            lastError = "先选择一个会话"
            return
        }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !running else { return }
        let clientId = RelayClient.randomHex(8)
        ownClientIds.insert(clientId)
        rows.append(ChatRow(
            id: "user-\(clientId)",
            kind: .user,
            text: text,
            toolName: nil,
            toolDone: true,
            toolFailed: false
        ))
        draft = ""
        do {
            _ = try await remote.call(
                "sessions.send",
                .object([
                    "liveId": .string(liveId),
                    "text": .string(text),
                    "clientId": .string(clientId),
                ])
            )
            running = true
        } catch {
            lastError = error.localizedDescription
            draft = text
        }
    }

    /// Leaves the open session view without touching the Mac's session.
    func goBackToList() {
        liveId = nil
        transcriptId = nil
        title = ""
        rows = []
        running = false
        pendingPermission = nil
        pendingQuestion = nil
        diffFiles = []
        checkpointId = nil
        canRollback = false
        lastEventSeq = 0
        Task { await bootstrap() }
    }

    func abort() async {
        guard let remote, let liveId else { return }
        do {
            _ = try await remote.call("sessions.abort", .object(["liveId": .string(liveId)]))
        } catch {
            lastError = error.localizedDescription
        }
    }

    func replyPermission(allow: Bool, feedback: String? = nil) async {
        guard let remote, let liveId, let pending = pendingPermission else { return }
        var params: [String: JSONValue] = [
            "liveId": .string(liveId),
            "requestId": .string(pending.id),
            "allow": .bool(allow),
        ]
        if let feedback, !feedback.isEmpty { params["feedback"] = .string(feedback) }
        do {
            _ = try await remote.call("permission.reply", .object(params))
            pendingPermission = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func replyQuestion(_ answer: String) async {
        guard let remote, let liveId, let pending = pendingQuestion else { return }
        do {
            _ = try await remote.call(
                "question.reply",
                .object([
                    "liveId": .string(liveId),
                    "requestId": .string(pending.id),
                    "answer": .string(answer),
                ])
            )
            pendingQuestion = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func setPermissionMode(_ mode: String) async {
        guard let remote, let liveId else { return }
        do {
            _ = try await remote.call(
                "sessions.setPermissionMode",
                .object(["liveId": .string(liveId), "mode": .string(mode)])
            )
            permissionMode = mode
        } catch {
            lastError = error.localizedDescription
        }
    }

    func refreshModels() async {
        guard let remote, let liveId else { return }
        do {
            let result = try await remote.call("sessions.models", .object(["liveId": .string(liveId)]))
            models = (result["models"]?.arrayValue ?? []).compactMap { item in
                guard let providerId = item["providerId"]?.stringValue,
                      let modelId = item["modelId"]?.stringValue
                else { return nil }
                return ModelEntry(
                    providerId: providerId,
                    providerName: item["providerName"]?.stringValue ?? providerId,
                    modelId: modelId,
                    modelName: item["modelName"]?.stringValue ?? modelId,
                    thinkingLevels: (item["thinkingLevels"]?.arrayValue ?? []).compactMap(\.stringValue)
                )
            }
            if let selection = result["selection"],
               let providerId = selection["providerId"]?.stringValue,
               let modelId = selection["modelId"]?.stringValue
            {
                modelLabel = models.first { $0.providerId == providerId && $0.modelId == modelId }?.modelName
                    ?? modelId
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func setModel(_ entry: ModelEntry) async {
        guard let remote, let liveId else { return }
        do {
            _ = try await remote.call(
                "sessions.setModel",
                .object([
                    "liveId": .string(liveId),
                    "selection": .object([
                        "providerId": .string(entry.providerId),
                        "modelId": .string(entry.modelId),
                    ]),
                ])
            )
            modelLabel = entry.modelName
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Diff and checkpoint

    func refreshDiff() async {
        guard let remote, let liveId else { return }
        var params: [String: JSONValue] = ["liveId": .string(liveId)]
        if let checkpointId { params["checkpointId"] = .string(checkpointId) }
        do {
            let result = try await remote.call("diff.files", .object(params))
            checkpointId = result["checkpointId"]?.stringValue ?? checkpointId
            canRollback = checkpointId != nil
            diffFiles = (result["files"]?.arrayValue ?? []).compactMap { item in
                guard let path = item["path"]?.stringValue else { return nil }
                return DiffFile(
                    path: path,
                    status: item["status"]?.stringValue ?? "modified",
                    additions: item["additions"]?.intValue ?? 0,
                    deletions: item["deletions"]?.intValue ?? 0
                )
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func diffPatch(path: String) async -> String? {
        guard let remote, let liveId else { return nil }
        var params: [String: JSONValue] = [
            "liveId": .string(liveId),
            "path": .string(path),
        ]
        if let checkpointId { params["checkpointId"] = .string(checkpointId) }
        do {
            let result = try await remote.call("diff.file", .object(params))
            return result["patch"]?.stringValue
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func rollback() async {
        guard let remote, let liveId, let checkpointId else { return }
        do {
            _ = try await remote.call(
                "checkpoint.rollback",
                .object([
                    "liveId": .string(liveId),
                    "checkpointId": .string(checkpointId),
                ])
            )
            canRollback = false
            diffFiles = []
            rows.append(ChatRow(
                id: "system-\(UUID().uuidString)",
                kind: .notice,
                text: "本轮改动已回滚到检查点",
                toolName: nil,
                toolDone: true,
                toolFailed: false
            ))
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Events

    private func resume() async {
        guard let remote, let transcriptId else { return }
        do {
            let result = try await remote.call(
                "resume",
                .object([
                    "transcriptId": .string(transcriptId),
                    "afterEventSeq": .number(Double(lastEventSeq)),
                ])
            )
            if let replayed = result["replayed"]?.arrayValue, !replayed.isEmpty {
                for wrapper in replayed { applyAgentEvent(wrapper) }
                return
            }
            if let snapshot = result["snapshot"] {
                rows = Self.rows(fromHistory: snapshot["history"]?.arrayValue ?? [])
                liveId = snapshot["liveId"]?.stringValue ?? liveId
                lastEventSeq = 0
                applyState(snapshot["state"])
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func handle(_ event: JSONValue) {
        switch event["name"]?.stringValue {
        case "agent.event":
            guard let data = event["data"] else { return }
            let session = data["sessionId"]?.stringValue
            guard session == nil || session == liveId else { return }
            applyAgentEvent(data)
        case "session.state":
            guard let data = event["data"],
                  data["liveId"]?.stringValue == liveId || liveId == nil
            else { return }
            applyState(data)
        case "diff.updated":
            guard let data = event["data"], data["liveId"]?.stringValue == liveId else { return }
            diffFiles = (data["files"]?.arrayValue ?? []).compactMap { item in
                guard let path = item["path"]?.stringValue else { return nil }
                return DiffFile(
                    path: path,
                    status: item["status"]?.stringValue ?? "modified",
                    additions: item["additions"]?.intValue ?? 0,
                    deletions: item["deletions"]?.intValue ?? 0
                )
            }
        case "device.revoked":
            lastError = "这台设备已被 Mac 吊销"
        default:
            break
        }
    }

    private func applyState(_ state: JSONValue?) {
        guard let state else { return }
        if let value = state["running"]?.boolValue { running = value }
        if let mode = state["permissionMode"]?.stringValue { permissionMode = mode }
        if let label = state["model"]?.stringValue { modelLabel = label }
        if let seq = state["eventSeq"]?.intValue { lastEventSeq = max(lastEventSeq, seq) }
        if let permission = state["pendingPermission"] {
            pendingPermission = PendingPermission(
                id: permission["id"]?.stringValue ?? "",
                tool: permission["tool"]?.stringValue ?? "工具",
                input: Self.pretty(permission["input"])
            )
        } else {
            pendingPermission = nil
        }
        if let question = state["pendingQuestion"] {
            pendingQuestion = PendingQuestion(
                id: question["id"]?.stringValue ?? "",
                questions: Self.pretty(question["questions"])
            )
        } else {
            pendingQuestion = nil
        }
    }

    private func applyAgentEvent(_ data: JSONValue) {
        guard let eventSeq = data["eventSeq"]?.intValue else { return }
        guard eventSeq > lastEventSeq else { return }
        lastEventSeq = eventSeq
        guard let event = data["event"] else { return }
        let type = event["type"]?.stringValue ?? ""

        switch type {
        case "text_delta":
            let text = event["text"]?.stringValue ?? ""
            appendAssistant(text)
        case "thinking_delta":
            let text = event["text"]?.stringValue ?? ""
            appendThinking(text)
        case "tool_start":
            let id = event["id"]?.stringValue ?? UUID().uuidString
            rows.append(ChatRow(
                id: "tool-\(id)",
                kind: .tool,
                text: Self.pretty(event["input"]),
                toolName: event["name"]?.stringValue ?? "tool",
                toolDone: false,
                toolFailed: false
            ))
            currentTurnRow = nil
        case "tool_end":
            let id = event["id"]?.stringValue ?? ""
            let ok = event["ok"]?.boolValue ?? true
            if let index = rows.lastIndex(where: { $0.id == "tool-\(id)" }) {
                rows[index].toolDone = true
                rows[index].toolFailed = !ok
                let output = event["output"]?.stringValue ?? ""
                if !output.isEmpty { rows[index].text = output }
            }
            currentTurnRow = nil
        case "turn_start":
            running = true
            lastError = nil
            streamedText = ""
            currentTurnRow = nil
        case "user_message":
            let clientId = event["clientId"]?.stringValue ?? ""
            guard !ownClientIds.contains(clientId) else { break }
            let text = event["text"]?.stringValue ?? ""
            rows.append(ChatRow(
                id: "user-\(clientId.isEmpty ? UUID().uuidString : clientId)",
                kind: .user,
                text: text,
                toolName: nil,
                toolDone: true,
                toolFailed: false
            ))
            currentTurnRow = nil
        case "permission_request":
            pendingPermission = PendingPermission(
                id: event["id"]?.stringValue ?? "",
                tool: event["tool"]?.stringValue ?? "工具",
                input: Self.pretty(event["input"])
            )
        case "permission_resolved":
            if pendingPermission?.id == event["id"]?.stringValue { pendingPermission = nil }
        case "question":
            pendingQuestion = PendingQuestion(
                id: event["id"]?.stringValue ?? "",
                questions: Self.pretty(event["questions"])
            )
        case "question_resolved":
            if pendingQuestion?.id == event["id"]?.stringValue { pendingQuestion = nil }
        case "turn_end":
            running = false
            currentTurnRow = nil
        case "error":
            running = false
            currentTurnRow = nil
            rows.append(ChatRow(
                id: "error-\(eventSeq)",
                kind: .error,
                text: event["message"]?.stringValue ?? "回合失败",
                toolName: nil,
                toolDone: true,
                toolFailed: true
            ))
        case "notice":
            let text = event["text"]?.stringValue ?? ""
            if !text.isEmpty {
                rows.append(ChatRow(
                    id: "notice-\(eventSeq)",
                    kind: .notice,
                    text: text,
                    toolName: nil,
                    toolDone: true,
                    toolFailed: false
                ))
            }
        case "origin_changed":
            break
        default:
            break
        }
    }

    private func appendAssistant(_ text: String) {
        guard !text.isEmpty else { return }
        if let id = currentTurnRow, let index = rows.firstIndex(where: { $0.id == id }) {
            rows[index].text += text
        } else {
            let id = "assistant-\(UUID().uuidString)"
            rows.append(ChatRow(
                id: id,
                kind: .assistant,
                text: text,
                toolName: nil,
                toolDone: true,
                toolFailed: false
            ))
            currentTurnRow = id
        }
    }

    private func appendThinking(_ text: String) {
        guard !text.isEmpty else { return }
        if let last = rows.indices.last, rows[last].kind == .thinking {
            rows[last].text += text
        } else {
            rows.append(ChatRow(
                id: "thinking-\(UUID().uuidString)",
                kind: .thinking,
                text: text,
                toolName: nil,
                toolDone: true,
                toolFailed: false
            ))
            currentTurnRow = nil
        }
    }

    // MARK: - History decoding

    static func rows(fromHistory items: [JSONValue]) -> [ChatRow] {
        var result: [ChatRow] = []
        for (index, item) in items.enumerated() {
            guard item["type"]?.stringValue == "message",
                  let role = item["role"]?.stringValue
            else { continue }
            for (blockIndex, block) in (item["content"]?.arrayValue ?? []).enumerated() {
                let id = "\(index)-\(blockIndex)"
                switch block["type"]?.stringValue {
                case "text":
                    let text = block["text"]?.stringValue ?? ""
                    guard !text.isEmpty else { continue }
                    result.append(ChatRow(
                        id: id,
                        kind: role == "user" ? .user : .assistant,
                        text: text,
                        toolName: nil,
                        toolDone: true,
                        toolFailed: false
                    ))
                case "thinking":
                    continue // thinking is not replayed in the phone transcript
                case "tool_use":
                    result.append(ChatRow(
                        id: id,
                        kind: .tool,
                        text: pretty(block["input"]),
                        toolName: block["name"]?.stringValue ?? "tool",
                        toolDone: true,
                        toolFailed: false
                    ))
                default:
                    continue
                }
            }
        }
        return result
    }

    static func pretty(_ value: JSONValue?) -> String {
        guard let value else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(value),
              let text = String(data: data, encoding: .utf8)
        else { return "" }
        return text
    }
}
