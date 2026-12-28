import Foundation

/// The phone-side model of the Mac's coding sessions: a view over the Mac's
/// `Session`, plus the project list and the current turn's diff.
@MainActor
final class CodeStore: RemoteSessionStore {
    typealias ChatRow = RemoteChatRow
    typealias PendingPermission = RemotePendingPermission
    typealias PendingQuestion = RemotePendingQuestion
    typealias ModelEntry = RemoteModelEntry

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

    struct DiffFile: Identifiable, Hashable, Sendable {
        let path: String
        let status: String
        let additions: Int
        let deletions: Int
        var id: String { path }
    }

    @Published private(set) var projects: [Project] = []
    @Published private(set) var selectedProject: Project?
    /// Project of the currently open session, for the chat header.
    @Published private(set) var currentProjectId: String?
    @Published private(set) var sessions: [SessionSummary] = []
    @Published private(set) var diffFiles: [DiffFile] = []
    @Published private(set) var checkpointId: String?
    @Published private(set) var canRollback = false

    // MARK: - Project and session list

    func bootstrap() async {
        guard let remote = remoteLink, remote.status != .unconfigured else { return }
        setLoading(true)
        defer { setLoading(false) }
        do {
            let result = try await call("projects.list")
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
            clearError()
        } catch {
            record(error)
        }
    }

    func select(project: Project) async {
        selectedProject = project
        await loadSessions(projectId: project.id)
    }

    /// Switches the checkout and returns to that project's session list.
    func switchProject(_ project: Project) async {
        selectedProject = project
        currentProjectId = nil
        goBackToList()
    }

    /// The name of the project the open session belongs to.
    var currentProjectName: String? {
        if let id = currentProjectId,
           let project = projects.first(where: { $0.id == id })
        {
            return project.name
        }
        return selectedProject?.name
    }

    func loadSessions(projectId: String) async {
        do {
            let result = try await call(
                "sessions.list",
                .object(["projectId": .string(projectId)])
            )
            let list: [SessionSummary] = (result["sessions"]?.arrayValue ?? []).compactMap { item in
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
            guard selectedProject?.id == projectId else { return }
            sessions = list
            clearError()
        } catch {
            record(error)
        }
    }

    /// Opens the most recent session of the selected project, or starts one.
    func openMostRecentOrNew() async {
        guard let project = selectedProject else { return }
        if let latest = sessions.first {
            await attach(projectId: latest.projectId, transcriptId: latest.transcriptId)
            return
        }
        currentProjectId = project.id
        await startRemoteSession(
            method: "sessions.start",
            params: [
                "projectId": .string(project.id),
                "title": .string("手机会话"),
            ],
            fallbackTitle: "手机会话"
        )
    }

    func attach(projectId: String, transcriptId: String) async {
        currentProjectId = projectId
        if let project = projects.first(where: { $0.id == projectId }) {
            selectedProject = project
        }
        await attachRemoteSession(
            method: "sessions.attach",
            params: [
                "projectId": .string(projectId),
                "transcriptId": .string(transcriptId),
            ],
            fallbackTitle: "",
            transcriptId: transcriptId
        )
    }

    // MARK: - Diff and checkpoint

    func refreshDiff() async {
        guard let liveId else { return }
        var params: [String: JSONValue] = ["liveId": .string(liveId)]
        if let checkpointId { params["checkpointId"] = .string(checkpointId) }
        do {
            let result = try await call("diff.files", .object(params))
            checkpointId = result["checkpointId"]?.stringValue ?? checkpointId
            canRollback = checkpointId != nil
            diffFiles = Self.diffFiles(from: result["files"])
        } catch {
            record(error)
        }
    }

    func diffPatch(path: String) async -> String? {
        guard let liveId else { return nil }
        var params: [String: JSONValue] = [
            "liveId": .string(liveId),
            "path": .string(path),
        ]
        if let checkpointId { params["checkpointId"] = .string(checkpointId) }
        do {
            let result = try await call("diff.file", .object(params))
            return result["patch"]?.stringValue
        } catch {
            record(error)
            return nil
        }
    }

    func rollback() async {
        guard let liveId, let checkpointId else { return }
        do {
            _ = try await call(
                "checkpoint.rollback",
                .object([
                    "liveId": .string(liveId),
                    "checkpointId": .string(checkpointId),
                ])
            )
            canRollback = false
            diffFiles = []
            appendNotice("本轮改动已回滚到检查点")
        } catch {
            record(error)
        }
    }

    // MARK: - Hooks

    override func sessionDidClear() {
        currentProjectId = nil
        diffFiles = []
        checkpointId = nil
        canRollback = false
        Task { await bootstrap() }
    }

    override func handleAdditionalEvent(name: String, data: JSONValue) {
        guard name == "diff.updated", data["liveId"]?.stringValue == liveId else { return }
        diffFiles = Self.diffFiles(from: data["files"])
    }

    private static func diffFiles(from value: JSONValue?) -> [DiffFile] {
        (value?.arrayValue ?? []).compactMap { item in
            guard let path = item["path"]?.stringValue else { return nil }
            return DiffFile(
                path: path,
                status: item["status"]?.stringValue ?? "modified",
                additions: item["additions"]?.intValue ?? 0,
                deletions: item["deletions"]?.intValue ?? 0
            )
        }
    }
}
