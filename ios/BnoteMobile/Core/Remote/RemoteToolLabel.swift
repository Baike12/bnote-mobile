import Foundation

/// One-line Chinese label for a tool card, mirroring the desktop's
/// `src/components/agent/toolSummary.ts`. Pure input → label so it runs while
/// streaming and is testable without a UI.
struct ToolSummary: Equatable, Sendable {
    let kind: String
    let primary: String

    var title: String {
        primary.isEmpty ? kind : "\(kind) · \(primary)"
    }
}

enum RemoteToolLabel {
    private static let legacyNames: [String: String] = [
        "read_file": "Read",
        "write_file": "Write",
        "edit_file": "Edit",
        "list_files": "LS",
        "glob": "Glob",
        "grep": "Grep",
        "bash": "Bash",
        "bash_output": "TaskOutput",
        "bash_kill": "TaskStop",
        "todo": "TodoWrite",
        "task": "Agent",
        "todo_read": "TodoRead",
        "task_create": "TaskCreate",
        "task_update": "TaskUpdate",
        "task_list": "TaskList",
        "task_get": "TaskGet",
        "send_message": "SendMessage",
        "ask_user_question": "AskUserQuestion",
        "read_url": "WebFetch",
        "skill": "Skill",
        "computer": "Computer",
        "computer_use": "Computer",
    ]

    private static let periodLabels: [String: String] = ["week": "周线", "month": "月线"]

    static func canonical(_ name: String) -> String {
        legacyNames[name] ?? name
    }

    /// Meta-tools absorbed silently, mirroring desktop `isSilentTool`: the
    /// model loads a deferred schema with `ToolSearch`, but the call is an
    /// implementation detail and never becomes a transcript row.
    static func isSilentTool(_ name: String) -> Bool {
        canonical(name) == "ToolSearch"
    }

    /// `mcp__<server>__<tool>` split at the double underscore.
    static func mcpParts(_ name: String) -> (server: String, tool: String)? {
        guard name.hasPrefix("mcp__") else { return nil }
        let rest = String(name.dropFirst(5))
        guard let range = rest.range(of: "__") else { return nil }
        let server = String(rest[..<range.lowerBound])
        let tool = String(rest[range.upperBound...])
        guard !server.isEmpty, !tool.isEmpty else { return nil }
        return (server, tool)
    }

    /// An `Agent` tool result is addressed to the model and carries its
    /// `agentId:` trailer; the card shows the report itself (the raw output
    /// stays intact for citations).
    static func outputText(name: String, output: String) -> String {
        guard canonical(name) == "Agent" else { return output }
        var text = output
            .components(separatedBy: "\n")
            .filter { !$0.hasPrefix("agentId: ") }
            .joined(separator: "\n")
        while text.hasSuffix("\n") { text.removeLast() }
        return text
    }

    static func summary(name: String, input: JSONValue?, running: Bool) -> ToolSummary {
        let canonicalName = canonical(name)
        let object = input?.objectValue ?? [:]
        if let mcp = mcpParts(name) {
            return ToolSummary(
                kind: running ? "正在调用 MCP" : "已调用 MCP",
                primary: "\(mcp.server) · \(mcp.tool)"
            )
        }
        switch canonicalName {
        case "Read":
            return fileRow("正在读取", "已读取", pathOf(object), running: running)
        case "Write":
            return fileRow("正在写入", "已写入", pathOf(object), running: running)
        case "Edit", "NotebookEdit":
            return fileRow("正在编辑", "已编辑", pathOf(object), running: running)
        case "Bash":
            return ToolSummary(
                kind: running ? "正在执行" : "已执行",
                primary: collapse(string(object["command"]))
            )
        case "Glob", "Grep":
            return ToolSummary(
                kind: running ? "正在搜索" : "已搜索",
                primary: string(object["pattern"])
            )
        case "LS":
            let path = string(object["path"])
            return ToolSummary(kind: running ? "正在读取" : "已读取", primary: path.isEmpty ? "项目文件" : path)
        case "WebFetch":
            return ToolSummary(kind: running ? "正在获取" : "已获取", primary: string(object["url"]))
        case "TodoWrite":
            let count = object["todos"]?.arrayValue?.count ?? 0
            return ToolSummary(kind: running ? "更新任务清单" : "任务清单", primary: "\(count) 项")
        case "TodoRead":
            return ToolSummary(kind: "查看任务清单", primary: "")
        case "Agent":
            return ToolSummary(
                kind: running ? "派发子代理" : "子代理",
                primary: firstNonEmpty(
                    string(object["description"]),
                    string(object["subagent_type"]),
                    "通用"
                )
            )
        case "SendMessage":
            return ToolSummary(kind: running ? "正在发消息" : "发消息", primary: string(object["to"]))
        case "TaskCreate":
            return ToolSummary(kind: "任务", primary: string(object["subject"]))
        case "TaskUpdate", "TaskGet":
            return ToolSummary(
                kind: "任务",
                primary: firstNonEmpty(string(object["taskId"]), string(object["task_id"]), "")
            )
        case "TaskList":
            return ToolSummary(kind: "任务", primary: "全部任务")
        case "TaskOutput":
            let id = firstNonEmpty(string(object["task_id"]), string(object["id"]), "")
            return ToolSummary(
                kind: running ? "正在读取输出" : "后台输出",
                primary: id.isEmpty ? "" : "#\(id)"
            )
        case "TaskStop":
            let id = firstNonEmpty(string(object["task_id"]), string(object["id"]), "")
            return ToolSummary(kind: "停止任务", primary: id.isEmpty ? "" : "#\(id)")
        case "Skill":
            return ToolSummary(
                kind: running ? "正在加载技能" : "技能",
                primary: firstNonEmpty(string(object["skill"]), string(object["name"]), "")
            )
        case "AskUserQuestion":
            return ToolSummary(kind: "提问", primary: "等待你的选择")
        case "EnterPlanMode":
            return ToolSummary(kind: running ? "进入计划模式" : "计划模式", primary: "")
        case "ExitPlanMode":
            return ToolSummary(kind: running ? "提交计划" : "计划", primary: "")
        case "preview_html":
            return fileRow("正在预览", "预览", pathOf(object), running: running)
        case "read_study_content":
            return ToolSummary(kind: running ? "正在读取" : "已读取", primary: "当前材料")
        case "read_skill":
            return ToolSummary(kind: running ? "正在读取技能" : "技能", primary: "当前标的")
        case "Computer":
            return computerSummary(object, running: running)
        case "invest_instruments":
            let sector = string(object["sector"])
            return ToolSummary(
                kind: running ? "正在查找标的" : "标的",
                primary: firstNonEmpty(
                    string(object["query"]),
                    sector.isEmpty ? "" : "板块 \(sector)",
                    object["watch"]?.boolValue == true ? "自选" : "全部"
                )
            )
        case "invest_quote":
            return ToolSummary(
                kind: running ? "正在读取行情" : "行情",
                primary: scopeOrCurrent(object)
            )
        case "invest_price_history":
            let scope = scopeOrCurrent(object)
            let period = periodLabels[string(object["period"])] ?? ""
            return ToolSummary(
                kind: running ? "正在读取K线" : "K线",
                primary: [scope, period].filter { !$0.isEmpty }.joined(separator: " · ")
            )
        case "invest_technicals":
            return ToolSummary(
                kind: running ? "正在计算技术面" : "技术面",
                primary: scopeOrCurrent(object)
            )
        case "invest_indicators":
            let names = (object["indicators"]?.arrayValue ?? []).compactMap { item -> String? in
                let name = string(item["name"]).uppercased()
                return name.isEmpty ? nil : name
            }.joined(separator: ", ")
            return ToolSummary(kind: running ? "正在计算指标" : "技术指标", primary: names)
        case "invest_calc":
            return ToolSummary(kind: running ? "正在计算" : "计算", primary: string(object["expression"]))
        case "invest_returns_risk":
            return ToolSummary(
                kind: running ? "正在计算风险收益" : "风险收益",
                primary: scopeOrCurrent(object)
            )
        case "invest_fundamentals":
            return ToolSummary(
                kind: running ? "正在读取财务" : "财务数据",
                primary: scopeOrCurrent(object)
            )
        case "invest_fund_flow":
            return ToolSummary(
                kind: running ? "正在读取资金流" : "资金流向",
                primary: scopeOrCurrent(object)
            )
        case "invest_events":
            return ToolSummary(
                kind: running ? "正在读取事件" : "事件",
                primary: scopeOrCurrent(object)
            )
        case "invest_docs":
            return ToolSummary(
                kind: running ? "正在查阅文档" : "本地文档",
                primary: firstNonEmpty(
                    string(object["path"]),
                    string(object["query"]),
                    string(object["scope"]),
                    "本地文档"
                )
            )
        case "invest_record_forecast":
            return ToolSummary(kind: running ? "正在记录预测" : "预测", primary: string(object["direction"]))
        default:
            return ToolSummary(kind: running ? "正在调用" : canonicalName, primary: "")
        }
    }

    // MARK: - Computer Use

    /// Summaries never echo typed text: `Computer` `type` can carry secrets.
    private static func computerSummary(_ object: [String: JSONValue], running: Bool) -> ToolSummary {
        let action = string(object["action"])
        let app = firstNonEmpty(string(object["app"]), string(object["bundle_id"]), "")
        let systemPrefix = object["use_system_input"]?.boolValue == true ? "系统输入 · " : ""
        let kind: String
        let detail: String
        switch action {
        case "list_apps":
            kind = running ? "正在查看应用" : "应用列表"
            detail = "Mac 上的应用"
        case "list_windows":
            kind = running ? "正在查看窗口" : "窗口列表"
            detail = app.isEmpty ? "当前应用" : app
        case "snapshot":
            kind = running ? "正在观察窗口" : "窗口快照"
            detail = app.isEmpty ? "前台窗口" : app
        case "activate":
            kind = running ? "正在激活应用" : "激活应用"
            detail = app.isEmpty ? "目标应用" : app
        case "launch":
            kind = running ? "正在启动应用" : "启动应用"
            detail = app.isEmpty ? "目标应用" : app
        case "click":
            kind = running ? "正在点击" : "点击"
            var parts: [String] = []
            if let count = object["click_count"]?.intValue, count > 1 {
                parts.append(count >= 3 ? "三连击" : "双击")
            }
            if let element = object["element_id"]?.intValue {
                parts.append("元素 #\(element)")
            } else if let x = object["x"]?.doubleValue, let y = object["y"]?.doubleValue {
                parts.append("(\(coordinate(x)), \(coordinate(y)))")
            }
            if !app.isEmpty { parts.append(app) }
            detail = parts.isEmpty ? "当前窗口" : parts.joined(separator: " · ")
        case "type":
            kind = running ? "正在输入" : "输入文本"
            let count = string(object["text"]).count
            var parts: [String] = []
            if let element = object["element_id"]?.intValue { parts.append("元素 #\(element)") }
            parts.append(object["clear"]?.boolValue == true ? "替换内容" : "输入内容")
            parts.append("\(count) 字")
            detail = parts.joined(separator: " · ")
        case "key":
            kind = running ? "正在按键" : "按键"
            detail = firstNonEmpty(string(object["keys"]), "快捷键", "")
        case "scroll":
            kind = running ? "正在滚动" : "滚动"
            let direction: String
            switch string(object["direction"]) {
            case "up": direction = "向上"
            case "down": direction = "向下"
            case "left": direction = "向左"
            case "right": direction = "向右"
            default: direction = "滚动"
            }
            let amount = object["amount"]?.intValue ?? 3
            detail = "\(direction) · \(amount) 行"
        case "drag":
            kind = running ? "正在拖拽" : "拖拽"
            detail = firstNonEmpty(dragPath(object), "当前窗口", "")
        default:
            kind = running ? "正在操作应用" : "操作应用"
            detail = action.isEmpty ? "Computer" : action
        }
        return ToolSummary(kind: kind, primary: systemPrefix + detail)
    }

    // MARK: - Helpers

    private static func fileRow(
        _ live: String,
        _ done: String,
        _ path: String,
        running: Bool
    ) -> ToolSummary {
        ToolSummary(kind: running ? live : done, primary: path)
    }

    private static func pathOf(_ object: [String: JSONValue]) -> String {
        firstNonEmpty(
            string(object["file_path"]),
            string(object["path"]),
            string(object["notebook_path"]),
            ""
        )
    }

    private static func scopeOrCurrent(_ object: [String: JSONValue]) -> String {
        firstNonEmpty(string(object["scope"]), "当前标的", "")
    }

    private static func string(_ value: JSONValue?) -> String {
        value?.stringValue ?? ""
    }

    private static func firstNonEmpty(_ values: String...) -> String {
        for value in values where !value.isEmpty { return value }
        return ""
    }

    private static func collapse(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func coordinate(_ value: Double) -> String {
        if value.rounded() == value { return String(Int(value)) }
        return String(format: "%.1f", value)
    }

    private static func dragPath(_ object: [String: JSONValue]) -> String {
        guard let fx = object["from_x"]?.doubleValue,
              let fy = object["from_y"]?.doubleValue,
              let tx = object["to_x"]?.doubleValue,
              let ty = object["to_y"]?.doubleValue
        else { return "" }
        return "(\(coordinate(fx)), \(coordinate(fy))) → (\(coordinate(tx)), \(coordinate(ty)))"
    }
}
