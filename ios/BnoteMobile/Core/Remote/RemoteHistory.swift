import Foundation

/// History decoding and JSON pretty-printing for the shared remote models.
extension RemoteSessionStore {
    // MARK: - History decoding

    /// Decodes `ChatItem` history, pairing each `tool_use` with its
    /// `tool_result` so restored tool cards carry their output and error state.
    nonisolated static func rows(fromHistory items: [JSONValue]) -> [RemoteChatRow] {
        var results: [String: (output: String, isError: Bool, diffStats: RemoteDiffStats?)] = [:]
        for item in items where item["type"]?.stringValue == "message" {
            for block in item["content"]?.arrayValue ?? []
            where block["type"]?.stringValue == "tool_result" {
                let id = block["tool_use_id"]?.stringValue ?? ""
                guard !id.isEmpty else { continue }
                results[id] = (
                    output: block["content"]?.stringValue ?? "",
                    isError: block["is_error"]?.boolValue ?? false,
                    diffStats: RemoteDiffStats(item: block["diffStats"])
                )
            }
        }
        var result: [RemoteChatRow] = []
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
                    if role == "user", RemoteCompaction.isSummaryText(text) {
                        // The compaction summary lives in model history as a
                        // user-role message; render it as a boundary, not a
                        // giant user bubble.
                        result.append(RemoteChatRow(
                            id: id,
                            kind: .compact,
                            text: RemoteCompaction.summaryBody(text),
                            toolName: nil,
                            toolDone: true,
                            toolFailed: false
                        ))
                        continue
                    }
                    result.append(RemoteChatRow(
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
                    let name = block["name"]?.stringValue ?? "tool"
                    if RemoteToolLabel.isSilentTool(name) { continue }
                    let toolId = block["id"]?.stringValue ?? ""
                    let paired = results[toolId]
                    result.append(RemoteChatRow(
                        id: id,
                        kind: .tool,
                        text: paired?.output ?? "",
                        toolName: name,
                        toolDone: true,
                        toolFailed: paired?.isError ?? false,
                        toolInput: block["input"],
                        toolDiffStats: paired?.diffStats
                    ))
                default:
                    continue
                }
            }
        }
        return result
    }

    nonisolated static func pretty(_ value: JSONValue?) -> String {
        guard let value else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(value),
              let text = String(data: data, encoding: .utf8)
        else { return "" }
        return text
    }
}
