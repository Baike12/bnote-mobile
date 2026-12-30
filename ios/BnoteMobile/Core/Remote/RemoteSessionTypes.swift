import Foundation

/// Session titles on the wire: an entry with no user message yet falls back
/// to the 32-hex transcript id (`title_of` in the Mac RPC). The phone never
/// shows that opaque id as a title.
enum RemoteSessionTitle {
    static func isOpaqueIdentifier(_ text: String) -> Bool {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count == 32 else { return false }
        return value.allSatisfy { character in
            ("0"..."9").contains(character) || ("a"..."f").contains(character)
        }
    }

    /// A display title for chooser rows: falls back to "新会话" for empty or
    /// opaque-id titles.
    static func display(title: String, transcriptId: String? = nil) -> String {
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || isOpaqueIdentifier(value) || value == transcriptId {
            return "新会话"
        }
        return value
    }

    /// The chat header: the project name when known, otherwise a meaningful
    /// session title, never the transcript hash.
    static func header(projectName: String?, title: String, transcriptId: String? = nil) -> String {
        if let projectName {
            let name = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || isOpaqueIdentifier(value) || value == transcriptId {
            return "代码会话"
        }
        return value
    }
}

/// Shared transcript row model for the Mac-backed session stores.
struct RemoteChatRow: Identifiable, Equatable {
    enum Kind: Equatable {
        case user, assistant, thinking, tool, error, notice, compact
    }

    let id: String
    var kind: Kind
    /// Assistant/user text, tool output, or the notice text.
    var text: String
    var toolName: String?
    var toolDone: Bool
    var toolFailed: Bool
    /// Raw tool input from `tool_start` or history; the card renders a summary
    /// from it and shows the JSON only on demand.
    var toolInput: JSONValue? = nil
    /// Exact added/removed totals of a Write/Edit apply, shown on the tool card.
    var toolDiffStats: RemoteDiffStats? = nil
}

/// Exact added/removed line totals of a Write/Edit, independent of the capped
/// display rows. Mirrors `DiffStats` in `src-tauri/src/agent/types.rs`.
struct RemoteDiffStats: Equatable, Hashable, Sendable {
    let added: Int
    let removed: Int

    init(added: Int, removed: Int) {
        self.added = added
        self.removed = removed
    }

    init?(item: JSONValue?) {
        guard let added = item?["added"]?.intValue,
              let removed = item?["removed"]?.intValue
        else { return nil }
        self.added = added
        self.removed = removed
    }

    var isEmpty: Bool { added == 0 && removed == 0 }
}

/// The last request's provider-reported usage. Context occupancy is
/// `input + output`, matching the desktop footer.
struct RemoteUsage: Equatable, Sendable {
    let input: Int
    let output: Int
    let cacheRead: Int

    var used: Int { input + output }

    init(input: Int, output: Int, cacheRead: Int) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
    }

    init?(item: JSONValue?) {
        guard let input = item?["input"]?.intValue,
              let output = item?["output"]?.intValue
        else { return nil }
        self.input = input
        self.output = output
        self.cacheRead = item?["cacheRead"]?.intValue ?? 0
    }
}

/// Context footer formatting, mirroring `src/study/agentUsage.ts`.
enum RemoteUsageFormat {
    /// Compact decimal token count: 517 / 3.1k / 380k / 1.2M. Whole numbers
    /// from 100 units up, one decimal below.
    static func tokenCount(_ n: Int) -> String {
        guard n >= 0 else { return "—" }
        if n < 1_000 { return String(n) }
        func scaled(_ value: Double) -> String {
            if value >= 100 { return String(Int(value.rounded())) }
            let rounded = (value * 10).rounded() / 10
            if rounded == rounded.rounded() { return String(Int(rounded)) }
            return String(rounded)
        }
        if n < 1_000_000 { return scaled(Double(n) / 1_000) + "k" }
        return scaled(Double(n) / 1_000_000) + "M"
    }

    /// Used / limit, e.g. "71.8k/420k"; "—" without a figure.
    static func contextLabel(usage: RemoteUsage?, limit: Int) -> String {
        let used = usage.map { tokenCount($0.used) } ?? "—"
        let window = limit > 0 ? tokenCount(limit) : "—"
        return "\(used)/\(window)"
    }
}

/// One user message waiting in the Mac's backend queue (`input_queue`). The
/// phone displays the queue read-only; delivery arrives as `user_message`.
struct RemoteQueuedInput: Identifiable, Equatable, Sendable {
    let id: Int64
    let text: String
    let imageCount: Int

    init(id: Int64, text: String, imageCount: Int) {
        self.id = id
        self.text = text
        self.imageCount = imageCount
    }

    init?(item: JSONValue?) {
        guard let id = item?["id"]?.doubleValue else { return nil }
        self.id = Int64(id)
        self.text = item?["text"]?.stringValue ?? ""
        self.imageCount = item?["imageCount"]?.intValue ?? 0
    }
}

/// A compaction summary left at the head of model history. The backend's
/// `summary_message` starts with this exact preamble; the phone renders that
/// user-role history item as a compact boundary instead of a user bubble.
enum RemoteCompaction {
    static let summaryPreamble =
        "This session is being continued from a previous conversation that ran out of context"

    static func isSummaryText(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(summaryPreamble)
    }

    /// The summary body between the preamble sentence and the continuation
    /// instruction; the original text when the markers are absent.
    static func summaryBody(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let head = trimmed.range(of: "The conversation is summarized below:\n\n") else {
            return trimmed
        }
        let rest = trimmed[head.upperBound...]
        if let tail = rest.range(of: "\n\nContinue the conversation from where it left off") {
            return String(rest[..<tail.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct RemotePendingPermission: Equatable {
    let id: String
    let tool: String
    let input: String
    let inputValue: JSONValue?
}

struct RemotePendingQuestion: Equatable {
    let id: String
    /// Parsed structured questions; empty when the Mac sent a shape this
    /// build cannot decode, in which case `raw` stays available as fallback.
    let questions: [RemoteQuestion]
    let raw: String
}

struct RemoteModelEntry: Identifiable, Hashable, Sendable {
    let providerId: String
    let providerName: String
    let modelId: String
    let modelName: String
    let thinkingLevels: [String]
    let contextWindow: Int

    var id: String { "\(providerId)/\(modelId)" }
}

struct RemoteModelSelection: Equatable, Sendable {
    let providerId: String
    let modelId: String
    let thinking: String

    init(providerId: String, modelId: String, thinking: String) {
        self.providerId = providerId
        self.modelId = modelId
        self.thinking = thinking
    }

    init?(item: JSONValue?) {
        guard let providerId = item?["providerId"]?.stringValue,
              let modelId = item?["modelId"]?.stringValue
        else { return nil }
        self.providerId = providerId
        self.modelId = modelId
        self.thinking = item?["thinking"]?.stringValue ?? ""
    }
}
