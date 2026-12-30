import Foundation
import Observation

/// Shared phone-side model of a Mac session kind (coding or invest).
///
/// The Mac's `Session` is the only executor: every row comes from attach
/// history, a resume snapshot, or a sequenced `agent.event`. Subclasses add
/// their own catalog and RPC entry points; this base owns the transcript,
/// turn streaming, approvals, questions, models, and reconnect resume.
///
/// Observed through the Observation framework: a view tracks only the
/// properties its own body reads, so the streamed `rows` invalidate the
/// transcript view alone instead of the whole screen on every frame.
@MainActor
@Observable
open class RemoteSessionStore {
    private(set) var liveId: String?
    private(set) var transcriptId: String?
    private(set) var title: String = ""
    /// Invest scope reported by the Mac session (`stock:<code>` / `sector:<code>`).
    private(set) var scope: String?
    private(set) var rows: [RemoteChatRow] = []
    private(set) var running = false
    private(set) var pendingPermission: RemotePendingPermission?
    private(set) var pendingQuestion: RemotePendingQuestion?
    private(set) var models: [RemoteModelEntry] = []
    private(set) var modelLabel: String?
    private(set) var modelSelection: RemoteModelSelection?
    private(set) var usage: RemoteUsage?
    private(set) var contextWindow: Int = 0
    private(set) var compacting = false
    private(set) var queuedInputs: [RemoteQueuedInput] = []
    private(set) var permissionMode: String = "auto"
    private(set) var lastError: String?
    private(set) var lastErrorCode: String?
    private(set) var loading = false

    var draft: String = ""

    private weak var remote: RemoteLink?
    private var eventTask: Task<Void, Never>?
    private var lastEventSeq = 0
    private var ownClientIds: Set<String> = []
    private var currentTurnRow: String?
    private var streamedText = ""
    /// Subagent runs keyed by agentId; the parent channel receives their
    /// start/end while child event streams carry the child's own session id.
    private var subagents: [String: (label: String, toolUseId: String)] = [:]
    private var pacer: StreamPacer?

    /// Events that must not wait behind streamed text: approval and question
    /// cards are things the user has to answer, and `subagent_start` creates
    /// the child session's row. `error` also bypasses, but flushes the text
    /// in front of it first because it closes the turn.
    private static let immediateEvents: Set<String> = [
        "error",
        "permission_request",
        "question",
        "permission_resolved",
        "question_resolved",
        "origin_changed",
        "subagent_start",
    ]

    // MARK: - Subclass hooks

    /// Called after `goBackToList` cleared the open session.
    func sessionDidClear() {}

    /// Events this base does not interpret (`diff.updated`, ...).
    func handleAdditionalEvent(name: String, data: JSONValue) {}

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

    var remoteLink: RemoteLink? { remote }

    func call(_ method: String, _ params: JSONValue = .object([:])) async throws -> JSONValue {
        guard let remote else { throw RelayClient.RelayError.notConnected }
        return try await remote.call(method, params)
    }

    func setLoading(_ value: Bool) {
        loading = value
    }

    func record(_ error: Error) {
        lastError = error.localizedDescription
        lastErrorCode = (error as? RelayClient.RelayError)?.relayCode
    }

    func clearError() {
        lastError = nil
        lastErrorCode = nil
    }

    func appendNotice(_ text: String) {
        rows.append(RemoteChatRow(
            id: "system-\(UUID().uuidString)",
            kind: .notice,
            text: text,
            toolName: nil,
            toolDone: true,
            toolFailed: false
        ))
    }

    // MARK: - Opening sessions

    func startRemoteSession(method: String, params: [String: JSONValue], fallbackTitle: String) async {
        guard remoteLink != nil else {
            lastError = "尚未连接 Mac"
            return
        }
        setLoading(true)
        defer { setLoading(false) }
        do {
            let result = try await call(method, .object(params))
            try presentSession(result, fallbackTitle: fallbackTitle, fallbackTranscriptId: nil)
            await refreshModels()
        } catch {
            record(error)
        }
    }

    func attachRemoteSession(
        method: String,
        params: [String: JSONValue],
        fallbackTitle: String,
        transcriptId: String
    ) async {
        guard remoteLink != nil else {
            lastError = "尚未连接 Mac"
            return
        }
        setLoading(true)
        defer { setLoading(false) }
        do {
            let result = try await call(method, .object(params))
            try presentSession(result, fallbackTitle: fallbackTitle, fallbackTranscriptId: transcriptId)
            await refreshModels()
            await resume()
        } catch {
            record(error)
        }
    }

    private func resetSessionState() {
        usage = nil
        contextWindow = 0
        compacting = false
        queuedInputs = []
        modelSelection = nil
        pendingPermission = nil
        pendingQuestion = nil
        ownClientIds.removeAll()
        currentTurnRow = nil
        streamedText = ""
        subagents.removeAll()
        pacer?.reset()
    }

    /// Reveals queued stream text immediately (app hidden, view leaving).
    func flushStream() {
        pacer?.flush()
    }

    /// The display-clock pacer that turns network bursts into per-frame text
    /// reveals (the same pacing the desktop panel applies).
    private func streamPacer() -> StreamPacer {
        if let pacer { return pacer }
        #if os(iOS)
        let clock: FrameClock? = DisplayLinkClock()
        #else
        let clock: FrameClock? = nil
        #endif
        let pacer = StreamPacer(
            clock: clock,
            dispatchDelta: { [weak self] channel, chunk in
                guard let self else { return }
                switch channel {
                case .text: self.appendAssistant(chunk)
                case .thinking: self.appendThinking(chunk)
                }
            },
            dispatchEvent: { [weak self] data in
                self?.performAgentEvent(data)
            }
        )
        self.pacer = pacer
        return pacer
    }

    private func presentSession(
        _ result: JSONValue,
        fallbackTitle: String,
        fallbackTranscriptId: String?
    ) throws {
        guard let live = result["liveId"]?.stringValue else {
            throw RelayClient.RelayError.badFrame("session result")
        }
        liveId = live
        transcriptId = result["transcriptId"]?.stringValue ?? fallbackTranscriptId
        let returnedTitle = result["title"]?.stringValue ?? ""
        title = returnedTitle.isEmpty ? fallbackTitle : returnedTitle
        if let scope = result["scope"]?.stringValue { self.scope = scope }
        rows = Self.rows(fromHistory: result["history"]?.arrayValue ?? [])
        lastEventSeq = 0
        modelLabel = nil
        resetSessionState()
        clearError()
        applyState(result["state"])
        restoreTurn(result["state"])
    }

    /// Leaves the open session view without touching the Mac's session.
    func goBackToList() {
        liveId = nil
        transcriptId = nil
        title = ""
        scope = nil
        rows = []
        running = false
        resetSessionState()
        modelLabel = nil
        lastError = nil
        lastErrorCode = nil
        lastEventSeq = 0
        sessionDidClear()
    }

    // MARK: - Sending and control

    func send() async {
        guard let liveId else {
            lastError = "先选择一个会话"
            return
        }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let clientId = RelayClient.randomHex(8)
        let rowId = "user-\(clientId)"
        // A message sent while a turn is running is queued by the Mac and
        // delivered later as `user_message`; an immediate optimistic bubble
        // would land inside the still-streaming answer. Idle sends show
        // optimistically and ignore the echo by clientId.
        let wasRunning = running
        if !wasRunning {
            ownClientIds.insert(clientId)
            rows.append(RemoteChatRow(
                id: rowId,
                kind: .user,
                text: text,
                toolName: nil,
                toolDone: true,
                toolFailed: false
            ))
            currentTurnRow = nil
        }
        draft = ""
        do {
            let result = try await call(
                "sessions.send",
                .object([
                    "liveId": .string(liveId),
                    "text": .string(text),
                    "clientId": .string(clientId),
                ])
            )
            if result["queued"]?.boolValue == true, !wasRunning {
                // The Mac was already busy (a race with its own running
                // state): let the queue strip and the delivered echo own it.
                rows.removeAll { $0.id == rowId }
                ownClientIds.remove(clientId)
            }
            running = true
            clearError()
        } catch {
            // The RPC failed: drop the optimistic row and give the draft back.
            // Removing the client id lets a late echo still appear if the Mac
            // accepted the send before the response was lost.
            if !wasRunning {
                rows.removeAll { $0.id == rowId }
                ownClientIds.remove(clientId)
            }
            draft = draft.isEmpty ? text : text + "\n" + draft
            record(error)
        }
    }

    func abort() async {
        guard let liveId else { return }
        do {
            _ = try await call("sessions.abort", .object(["liveId": .string(liveId)]))
        } catch {
            record(error)
        }
    }

    func replyPermission(allow: Bool, feedback: String? = nil, remember: Bool = false) async {
        guard let liveId, let pending = pendingPermission else { return }
        var params: [String: JSONValue] = [
            "liveId": .string(liveId),
            "requestId": .string(pending.id),
            "allow": .bool(allow),
        ]
        if let feedback, !feedback.isEmpty { params["feedback"] = .string(feedback) }
        if remember { params["remember"] = .bool(true) }
        do {
            _ = try await call("permission.reply", .object(params))
            pendingPermission = nil
        } catch {
            record(error)
        }
    }

    func replyQuestion(_ answer: String) async {
        guard let liveId, let pending = pendingQuestion else { return }
        do {
            _ = try await call(
                "question.reply",
                .object([
                    "liveId": .string(liveId),
                    "requestId": .string(pending.id),
                    "answer": .string(answer),
                ])
            )
            pendingQuestion = nil
        } catch {
            record(error)
        }
    }

    func setPermissionMode(_ mode: String) async {
        guard let liveId else { return }
        do {
            _ = try await call(
                "sessions.setPermissionMode",
                .object(["liveId": .string(liveId), "mode": .string(mode)])
            )
            permissionMode = mode
        } catch {
            record(error)
        }
    }

    func refreshModels() async {
        guard let liveId else { return }
        do {
            let result = try await call("sessions.models", .object(["liveId": .string(liveId)]))
            models = (result["models"]?.arrayValue ?? []).compactMap { item in
                guard let providerId = item["providerId"]?.stringValue,
                      let modelId = item["modelId"]?.stringValue
                else { return nil }
                return RemoteModelEntry(
                    providerId: providerId,
                    providerName: item["providerName"]?.stringValue ?? providerId,
                    modelId: modelId,
                    modelName: item["modelName"]?.stringValue ?? modelId,
                    thinkingLevels: (item["thinkingLevels"]?.arrayValue ?? []).compactMap(\.stringValue),
                    contextWindow: item["contextWindow"]?.intValue ?? 0
                )
            }
            if let selection = result["selection"] {
                applySelection(selection)
            }
        } catch {
            record(error)
        }
    }

    private func applySelection(_ selection: JSONValue?) {
        guard let parsed = RemoteModelSelection(item: selection) else { return }
        modelSelection = parsed
        if let entry = models.first(where: {
            $0.providerId == parsed.providerId && $0.modelId == parsed.modelId
        }) {
            modelLabel = entry.modelName
            if entry.contextWindow > 0 { contextWindow = entry.contextWindow }
        } else {
            modelLabel = parsed.modelId
        }
    }

    private func applyModelLabel(_ wireModel: String) {
        guard !wireModel.isEmpty else { return }
        if let entry = models.first(where: {
            $0.modelId == wireModel || $0.modelName == wireModel
        }) {
            modelLabel = entry.modelName
        } else {
            modelLabel = wireModel
        }
    }

    func setModel(_ entry: RemoteModelEntry, thinking: String? = nil) async {
        guard let liveId else { return }
        var selection: [String: JSONValue] = [
            "providerId": .string(entry.providerId),
            "modelId": .string(entry.modelId),
        ]
        if let thinking, !thinking.isEmpty {
            selection["thinking"] = .string(thinking)
        }
        do {
            let result = try await call(
                "sessions.setModel",
                .object([
                    "liveId": .string(liveId),
                    "selection": .object(selection),
                ])
            )
            if let returned = result["selection"], RemoteModelSelection(item: returned) != nil {
                applySelection(returned)
            } else {
                modelLabel = entry.modelName
                if entry.contextWindow > 0 { contextWindow = entry.contextWindow }
            }
            clearError()
        } catch {
            record(error)
        }
    }

    /// Called when the relay becomes live again with a session still open:
    /// replay missed events or rebuild from the Mac's snapshot.
    func resumeAfterReconnect() async {
        guard liveId != nil else { return }
        await resume()
    }

    // MARK: - Events

    private func resume() async {
        guard let transcriptId else { return }
        do {
            let result = try await call(
                "resume",
                .object([
                    "transcriptId": .string(transcriptId),
                    "afterEventSeq": .number(Double(lastEventSeq)),
                ])
            )
            if let replayed = result["replayed"]?.arrayValue, !replayed.isEmpty {
                for wrapper in replayed { applyAgentEvent(wrapper) }
                clearError()
                return
            }
            if let snapshot = result["snapshot"] {
                rows = Self.rows(fromHistory: snapshot["history"]?.arrayValue ?? [])
                liveId = snapshot["liveId"]?.stringValue ?? liveId
                lastEventSeq = 0
                resetSessionState()
                applyState(snapshot["state"])
                restoreTurn(snapshot["state"])
            }
            clearError()
        } catch {
            record(error)
        }
    }

    private func handle(_ event: JSONValue) {
        switch event["name"]?.stringValue {
        case "agent.event":
            guard let data = event["data"] else { return }
            let session = data["sessionId"]?.stringValue
            // Subagent runs carry their own session id; their progress reaches
            // the parent as subagent_start/subagent_end and the Agent tool result.
            guard session == nil || session == liveId else { return }
            applyAgentEvent(data)
        case "session.state":
            guard let data = event["data"],
                  data["liveId"]?.stringValue == liveId || liveId == nil
            else { return }
            applyState(data)
        default:
            guard let data = event["data"], let name = event["name"]?.stringValue else { return }
            handleAdditionalEvent(name: name, data: data)
        }
    }

    private func applyState(_ state: JSONValue?) {
        guard let state else { return }
        if let value = state["running"]?.boolValue { running = value }
        if let mode = state["permissionMode"]?.stringValue { permissionMode = mode }
        if let selection = state["selection"] {
            applySelection(selection)
        } else if let label = state["model"]?.stringValue {
            applyModelLabel(label)
        }
        if let scope = state["scope"]?.stringValue { self.scope = scope }
        if let seq = state["eventSeq"]?.intValue { lastEventSeq = max(lastEventSeq, seq) }
        if let window = state["contextWindow"]?.intValue { contextWindow = window }
        if let raw = state["usage"] {
            usage = RemoteUsage(item: raw)
        }
        if let warning = state["contextWarning"] {
            setContextWarning(warning.stringValue)
        }
        if let queue = state["queuedInputs"] {
            queuedInputs = Self.queuedInputs(queue)
        }
        if let permission = state["pendingPermission"]?.objectValue {
            let input = permission["input"]
            pendingPermission = RemotePendingPermission(
                id: permission["id"]?.stringValue ?? "",
                tool: permission["tool"]?.stringValue ?? "工具",
                input: Self.pretty(input),
                inputValue: input
            )
        } else {
            pendingPermission = nil
        }
        if let question = state["pendingQuestion"]?.objectValue,
           let raw = question["questions"]
        {
            pendingQuestion = RemotePendingQuestion(
                id: question["id"]?.stringValue ?? "",
                questions: RemoteQuestions.parse(raw),
                raw: Self.pretty(raw)
            )
        } else {
            pendingQuestion = nil
        }
    }

    private nonisolated static func queuedInputs(_ value: JSONValue?) -> [RemoteQueuedInput] {
        (value?.arrayValue ?? []).compactMap(RemoteQueuedInput.init(item:))
    }

    /// The context warning is one stable row that follows the backend's band
    /// state (`context_warning` / `SessionState.contextWarning`), never a log.
    private func setContextWarning(_ text: String?) {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let id = "context-warning"
        if trimmed.isEmpty {
            rows.removeAll { $0.id == id }
            return
        }
        if let index = rows.firstIndex(where: { $0.id == id }) {
            rows[index].text = trimmed
        } else {
            rows.append(RemoteChatRow(
                id: id,
                kind: .notice,
                text: trimmed,
                toolName: nil,
                toolDone: true,
                toolFailed: false
            ))
        }
    }

    /// Rebuilds an in-progress turn from `SessionState.turn` (attach and resume
    /// snapshots carry it while the history only has completed items).
    private func restoreTurn(_ state: JSONValue?) {
        guard let state,
              state["running"]?.boolValue == true,
              let turn = state["turn"]
        else { return }
        let text = turn["text"]?.stringValue ?? ""
        if !text.isEmpty {
            let row = RemoteChatRow(
                id: "assistant-\(UUID().uuidString)",
                kind: .assistant,
                text: text,
                toolName: nil,
                toolDone: true,
                toolFailed: false
            )
            rows.append(row)
            currentTurnRow = row.id
        }
        let thinking = turn["thinking"]?.stringValue ?? ""
        if !thinking.isEmpty {
            rows.append(RemoteChatRow(
                id: "thinking-\(UUID().uuidString)",
                kind: .thinking,
                text: thinking,
                toolName: nil,
                toolDone: true,
                toolFailed: false
            ))
        }
        let tools = turn["tools"]?.arrayValue ?? []
        for tool in tools {
            let id = tool["id"]?.stringValue ?? UUID().uuidString
            let name = tool["name"]?.stringValue ?? "tool"
            if RemoteToolLabel.isSilentTool(name) { continue }
            let done = tool["done"]?.boolValue ?? false
            let output = tool["outputSummary"]?.stringValue ?? ""
            rows.append(RemoteChatRow(
                id: "tool-\(id)",
                kind: .tool,
                text: output,
                toolName: name,
                toolDone: done,
                toolFailed: false,
                toolInput: tool["input"],
                toolDiffStats: RemoteDiffStats(item: tool["diffStats"])
            ))
        }
        if !tools.isEmpty { currentTurnRow = nil }
    }

    private func applyAgentEvent(_ data: JSONValue) {
        guard let eventSeq = data["eventSeq"]?.intValue else { return }
        guard eventSeq > lastEventSeq else { return }
        lastEventSeq = eventSeq
        guard let event = data["event"] else { return }
        let type = event["type"]?.stringValue ?? ""
        let pacer = streamPacer()
        switch type {
        case "text_delta":
            pacer.acceptDelta(.text, event["text"]?.stringValue ?? "")
        case "thinking_delta":
            pacer.acceptDelta(.thinking, event["text"]?.stringValue ?? "")
        default:
            if Self.immediateEvents.contains(type) {
                pacer.acceptEvent(data, immediate: true, flushFirst: type == "error")
            } else {
                pacer.acceptEvent(data, immediate: false)
            }
        }
    }

    /// Applies one non-delta agent event. Deltas reach the transcript through
    /// the pacer's `dispatchDelta`; every other event arrives here in order
    /// behind the text that preceded it.
    private func performAgentEvent(_ data: JSONValue) {
        guard let eventSeq = data["eventSeq"]?.intValue,
              let event = data["event"]
        else { return }
        let type = event["type"]?.stringValue ?? ""

        switch type {
        case "text_delta":
            appendAssistant(event["text"]?.stringValue ?? "")
        case "thinking_delta":
            appendThinking(event["text"]?.stringValue ?? "")
        case "tool_start":
            let name = event["name"]?.stringValue ?? "tool"
            let id = event["id"]?.stringValue ?? UUID().uuidString
            if RemoteToolLabel.isSilentTool(name) { break }
            rows.append(RemoteChatRow(
                id: "tool-\(id)",
                kind: .tool,
                text: "",
                toolName: name,
                toolDone: false,
                toolFailed: false,
                toolInput: event["input"]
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
                if let stats = RemoteDiffStats(item: event["diffStats"]) {
                    rows[index].toolDiffStats = stats
                }
            }
            currentTurnRow = nil
        case "turn_start":
            running = true
            clearError()
            streamedText = ""
            currentTurnRow = nil
        case "user_message":
            let clientId = event["clientId"]?.stringValue ?? ""
            if !clientId.isEmpty, ownClientIds.contains(clientId) {
                ownClientIds.remove(clientId)
                break
            }
            let text = event["text"]?.stringValue ?? ""
            let rowId = "user-\(clientId.isEmpty ? UUID().uuidString : clientId)"
            guard !rows.contains(where: { $0.id == rowId }) else { break }
            rows.append(RemoteChatRow(
                id: rowId,
                kind: .user,
                text: text,
                toolName: nil,
                toolDone: true,
                toolFailed: false
            ))
            currentTurnRow = nil
        case "usage":
            if let parsed = RemoteUsage(item: event) { usage = parsed }
            if let model = event["model"]?.stringValue { applyModelLabel(model) }
        case "context_warning":
            setContextWarning(event["text"]?.stringValue)
        case "compact_start":
            compacting = true
        case "compact_end":
            compacting = false
            usage = nil
            setContextWarning(nil)
            currentTurnRow = nil
            let summary = event["summary"]?.stringValue ?? ""
            // The backend emits a readable Notice line right before CompactEnd
            // for older clients; replace it with one structured boundary row.
            if let last = rows.indices.last, rows[last].kind == .notice,
               rows[last].text.hasPrefix("上下文已压缩:")
            {
                rows.remove(at: last)
            }
            rows.append(RemoteChatRow(
                id: "compact-\(eventSeq)",
                kind: .compact,
                text: summary,
                toolName: nil,
                toolDone: true,
                toolFailed: false
            ))
        case "compact_failed":
            compacting = false
        case "plan_mode":
            let enabled = event["enabled"]?.boolValue ?? false
            appendNotice(enabled ? "已进入计划模式:先只读调研,计划批准后才改文件" : "计划已批准,恢复编辑")
        case "input_queue":
            queuedInputs = Self.queuedInputs(event["inputs"])
        case "permission_request":
            let input = event["input"]
            pendingPermission = RemotePendingPermission(
                id: event["id"]?.stringValue ?? "",
                tool: event["tool"]?.stringValue ?? "工具",
                input: Self.pretty(input),
                inputValue: input
            )
        case "permission_resolved":
            if pendingPermission?.id == event["id"]?.stringValue { pendingPermission = nil }
        case "question":
            let raw = event["questions"]
            pendingQuestion = RemotePendingQuestion(
                id: event["id"]?.stringValue ?? "",
                questions: RemoteQuestions.parse(raw),
                raw: Self.pretty(raw)
            )
        case "question_resolved":
            if pendingQuestion?.id == event["id"]?.stringValue { pendingQuestion = nil }
        case "subagent_start":
            let agentId = event["agentId"]?.stringValue ?? ""
            let label = event["label"]?.stringValue ?? "子代理"
            let toolUseId = event["toolUseId"]?.stringValue ?? ""
            if !agentId.isEmpty {
                subagents[agentId] = (label: label, toolUseId: toolUseId)
            }
            let background = event["background"]?.boolValue ?? false
            appendNotice("子代理开始：\(label)\(background ? "（后台）" : "")")
        case "subagent_end":
            let agentId = event["agentId"]?.stringValue ?? ""
            let info = subagents[agentId]
            let label = info?.label ?? "子代理"
            let ok = event["ok"]?.boolValue ?? false
            let stopped = event["stopped"]?.boolValue ?? false
            let report = event["report"]?.stringValue ?? ""
            if let toolUseId = info?.toolUseId, !toolUseId.isEmpty,
               let index = rows.lastIndex(where: { $0.id == "tool-\(toolUseId)" }),
               rows[index].text.isEmpty, !report.isEmpty
            {
                rows[index].text = report
            }
            let seconds = Int(((event["durationMs"]?.doubleValue ?? 0) / 1000).rounded())
            let suffix = seconds > 0 ? "（\(seconds) 秒）" : ""
            let status = stopped ? "已停止" : (ok ? "已完成" : "失败")
            appendNotice("子代理\(status)：\(label)\(suffix)")
        case "turn_end":
            running = false
            compacting = false
            currentTurnRow = nil
        case "error":
            running = false
            compacting = false
            currentTurnRow = nil
            rows.append(RemoteChatRow(
                id: "error-\(eventSeq)",
                kind: .error,
                text: event["message"]?.stringValue ?? "回合失败",
                toolName: nil,
                toolDone: true,
                toolFailed: true
            ))
        case "notice":
            let text = event["text"]?.stringValue ?? ""
            if !text.isEmpty { appendNotice(text) }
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
            rows.append(RemoteChatRow(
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
            rows.append(RemoteChatRow(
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
}
