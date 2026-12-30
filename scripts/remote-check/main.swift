// Toolchain-free checks for the phone's pure remote logic: tool summaries,
// invest citations, error copy, and ChatItem history decoding.
//
//   swiftc -swift-version 6 \
//     ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift \
//     ios/BnoteMobile/Core/Transport/RelayWire.swift \
//     ios/BnoteMobile/Core/Transport/SecureChannel.swift \
//     ios/BnoteMobile/Core/Transport/RelayClient.swift \
//     ios/BnoteMobile/Core/Remote/RemoteLink.swift \
//     ios/BnoteMobile/Core/Security/KeychainStore.swift \
//     ios/BnoteMobile/Core/Remote/ServerEndpoints.swift \
//     ios/BnoteMobile/Core/Remote/RemoteErrorCopy.swift \
//     ios/BnoteMobile/Core/Remote/RemoteToolLabel.swift \
//     ios/BnoteMobile/Core/Remote/RemoteCitations.swift \
//     ios/BnoteMobile/Core/Remote/RemoteSessionTypes.swift \
//     ios/BnoteMobile/Core/Remote/RemoteSessionStore.swift \
//     ios/BnoteMobile/Core/Remote/StreamPacer.swift \
//     ios/BnoteMobile/Core/Remote/CodeStore.swift \
//     ios/BnoteMobile/Core/Remote/InvestStore.swift \
//     scripts/remote-check/main.swift -o /tmp/remote-check
//   /tmp/remote-check

import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("remote-check: " + message + "\n").utf8))
    exit(1)
}

func expect(_ condition: Bool, _ message: String) {
    if !condition { fail(message) }
}

func object(_ pairs: KeyValuePairs<String, JSONValue>) -> JSONValue {
    var map: [String: JSONValue] = [:]
    for (key, value) in pairs { map[key] = value }
    return .object(map)
}

// MARK: - Error copy

do {
    let disabled = RemoteErrorCopy.text(code: "INVEST_DISABLED", message: "invest research access is off")
    expect(disabled.contains("投资研究"), "INVEST_DISABLED copy names invest access")
    expect(RemoteErrorCopy.text(code: "WORKDIR_BUSY", message: nil).contains("项目"), "WORKDIR_BUSY copy")
    let unknown = RemoteErrorCopy.text(code: "NEW_CODE", message: "detail here")
    expect(unknown.contains("NEW_CODE") && unknown.contains("detail here"), "unknown code keeps detail")
    let err = RelayClient.RelayError.relay("BAD_PARAMS", "scope")
    expect(err.relayCode == "BAD_PARAMS", "relayCode")
    expect(err.localizedDescription.contains("scope"), "BAD_PARAMS forwards server message")
    expect(RelayClient.RelayError.relay("INTERNAL", nil).localizedDescription == "Mac 内部错误", "INTERNAL default")
    expect(RelayClient.RelayError.notConnected.relayCode == nil, "non-relay error code")
}

// MARK: - Tool summaries

do {
    let read = RemoteToolLabel.summary(
        name: "Read",
        input: object(["file_path": .string("src/lib.rs")]),
        running: true
    )
    expect(read.kind == "正在读取" && read.primary == "src/lib.rs", "Read running")
    let readDone = RemoteToolLabel.summary(
        name: "read_file",
        input: object(["file_path": .string("src/lib.rs")]),
        running: false
    )
    expect(readDone.kind == "已读取", "legacy read_file done")

    let bash = RemoteToolLabel.summary(
        name: "Bash",
        input: object(["command": .string("cargo   test\n  --lib")]),
        running: false
    )
    expect(bash.kind == "已执行" && bash.primary == "cargo test --lib", "Bash collapses whitespace")

    let agent = RemoteToolLabel.summary(
        name: "Agent",
        input: object(["description": .string("探索目录")]),
        running: false
    )
    expect(agent.kind == "子代理" && agent.primary == "探索目录", "Agent summary")

    let mcp = RemoteToolLabel.summary(
        name: "mcp__github__list_issues",
        input: nil,
        running: false
    )
    expect(mcp.kind == "已调用 MCP" && mcp.primary == "github · list_issues", "MCP summary")

    let unknown = RemoteToolLabel.summary(name: "Custom", input: nil, running: true)
    expect(unknown.kind == "正在调用" && unknown.primary.isEmpty, "unknown running")
    let unknownDone = RemoteToolLabel.summary(name: "Custom", input: nil, running: false)
    expect(unknownDone.kind == "Custom" && unknownDone.primary.isEmpty, "unknown done uses canonical name")

    let report = RemoteToolLabel.outputText(name: "Agent", output: "报告正文\nagentId: abc123\n")
    expect(report == "报告正文", "Agent trailer is hidden, got \(report)")
    let plain = RemoteToolLabel.outputText(name: "Read", output: "keep\nagentId: text\n")
    expect(plain == "keep\nagentId: text\n", "other tools keep output verbatim")
    expect(RemoteToolLabel.isSilentTool("ToolSearch"), "ToolSearch is silent")
    expect(!RemoteToolLabel.isSilentTool("read_file"), "Read is not silent")
}

// MARK: - Structured questions

do {
    let raw: JSONValue = .array([
        object([
            "question": .string("选哪个方案？"),
            "header": .string("方案"),
            "multiSelect": .bool(false),
            "options": .array([
                object(["label": .string("A"), "description": .string("快")]),
                object(["label": .string("B"), "preview": .string("B 预览")]),
            ]),
        ]),
        object([
            "question": .string("要哪些检查？"),
            "multiSelect": .bool(true),
            "options": .array([
                object(["label": .string("编译")]),
                object(["label": .string("测试")]),
            ]),
        ]),
    ])
    let questions = RemoteQuestions.parse(raw)
    expect(questions.count == 2, "two questions parsed, got \(questions.count)")
    expect(questions[0].header == "方案" && !questions[0].multiSelect, "header and single-select")
    expect(questions[0].options[0].description == "快", "option description")
    expect(questions[0].options[1].preview == "B 预览", "option preview")
    expect(RemoteQuestions.parse(.array([object(["question": .string("")])])).isEmpty, "empty question skipped")

    let single = questions[0]
    var draft = RemoteQuestions.toggle(question: single, draft: RemoteQuestionDraft(), label: "A")
    expect(draft.selected == ["A"] && draft.custom.isEmpty, "single pick")
    draft = RemoteQuestions.setCustom(question: single, draft: draft, custom: "自定义")
    expect(draft.selected.isEmpty && draft.custom == "自定义", "single custom clears option")
    draft = RemoteQuestions.toggle(question: single, draft: draft, label: "B")
    expect(draft.selected == ["B"] && draft.custom.isEmpty, "single option clears custom")
    expect(RemoteQuestions.answerValues(draft) == ["B"], "single answer values")

    let multi = questions[1]
    var multiDraft = RemoteQuestions.toggle(question: multi, draft: RemoteQuestionDraft(), label: "编译")
    multiDraft = RemoteQuestions.toggle(question: multi, draft: multiDraft, label: "测试")
    multiDraft = RemoteQuestions.setCustom(question: multi, draft: multiDraft, custom: " 额外 ")
    expect(multiDraft.selected == ["编译", "测试"], "multi keeps picks on custom")
    expect(RemoteQuestions.answerValues(multiDraft) == ["编译", "测试", "额外"], "multi values")

    var drafts: [Int: RemoteQuestionDraft] = [0: draft, 1: multiDraft]
    expect(RemoteQuestions.allAnswered(questions, drafts: drafts), "all answered")
    expect(RemoteQuestions.allAnswered(questions, drafts: [:]) == false, "none answered")
    let answer = RemoteQuestions.formatAnswers(questions: questions, drafts: drafts)
    expect(answer == "选哪个方案？\n→ B\n\n要哪些检查？\n→ 编译, 测试, 额外", "formatted answers: \(answer)")
    drafts[0] = RemoteQuestionDraft()
    expect(
        RemoteQuestions.formatAnswers(questions: questions, drafts: drafts) == "要哪些检查？\n→ 编译, 测试, 额外",
        "only answered questions appear"
    )
}

// MARK: - Context usage and diffs

do {
    expect(RemoteUsageFormat.tokenCount(517) == "517", "token count under 1k")
    expect(RemoteUsageFormat.tokenCount(3_100) == "3.1k", "token count decimal k")
    expect(RemoteUsageFormat.tokenCount(2_000) == "2k", "token count whole k")
    expect(RemoteUsageFormat.tokenCount(380_000) == "380k", "token count whole hundreds k")
    expect(RemoteUsageFormat.tokenCount(1_200_000) == "1.2M", "token count M")
    expect(RemoteUsageFormat.tokenCount(-1) == "—", "negative token count")
    let usage = RemoteUsage(item: object([
        "input": .number(71_800),
        "output": .number(0),
        "cacheRead": .number(5_000),
    ]))
    expect(usage?.used == 71_800 && usage?.cacheRead == 5_000, "usage parse")
    expect(RemoteUsageFormat.contextLabel(usage: usage, limit: 420_000) == "71.8k/420k", "context label")
    expect(RemoteUsageFormat.contextLabel(usage: nil, limit: 420_000) == "—/420k", "context label without usage")
    expect(RemoteUsageFormat.contextLabel(usage: usage, limit: 0) == "71.8k/—", "context label without limit")

    let stats = RemoteDiffStats(item: object(["added": .number(4), "removed": .number(2)]))
    expect(stats == RemoteDiffStats(added: 4, removed: 2), "diff stats parse")
    expect(RemoteDiffStats(added: 0, removed: 0).isEmpty, "empty diff stats")
    expect(RemoteDiffStats(item: object(["added": .number(1)])) == nil, "partial diff stats rejected")

    let queued = RemoteQueuedInput(item: object([
        "id": .number(7),
        "text": .string("下一条"),
        "imageCount": .number(2),
    ]))
    expect(queued?.id == 7 && queued?.text == "下一条" && queued?.imageCount == 2, "queued input parse")
    let selection = RemoteModelSelection(item: object([
        "providerId": .string("p1"),
        "modelId": .string("m1"),
        "thinking": .string("high"),
    ]))
    expect(selection == RemoteModelSelection(providerId: "p1", modelId: "m1", thinking: "high"), "selection parse")
}

// Computer Use: typed text is never echoed.
do {
    let secret = "sk-secret-token-123"
    let type = RemoteToolLabel.summary(
        name: "Computer",
        input: object([
            "action": .string("type"),
            "element_id": .number(4),
            "text": .string(secret),
            "clear": .bool(true),
        ]),
        running: true
    )
    expect(type.kind == "正在输入", "Computer type kind")
    expect(!type.primary.contains(secret) && !type.title.contains("sk-"), "Computer type never echoes text")
    expect(type.primary.contains("元素 #4") && type.primary.contains("替换内容"), "Computer type target")
    expect(type.primary.contains("\(secret.count) 字"), "Computer type length")

    let systemClick = RemoteToolLabel.summary(
        name: "Computer",
        input: object([
            "action": .string("click"),
            "element_id": .number(3),
            "app": .string("TextEdit"),
            "use_system_input": .bool(true),
        ]),
        running: true
    )
    expect(systemClick.kind == "正在点击", "Computer click kind")
    expect(systemClick.primary.hasPrefix("系统输入 · "), "Computer system input prefix")
    expect(systemClick.primary.contains("元素 #3") && systemClick.primary.contains("TextEdit"), "Computer click target")

    let coord = RemoteToolLabel.summary(
        name: "computer_use",
        input: object(["action": .string("click"), "x": .number(12.5), "y": .number(40)]),
        running: false
    )
    expect(coord.kind == "点击" && coord.primary == "(12.5, 40)", "Computer coordinate click")

    let snapshot = RemoteToolLabel.summary(
        name: "Computer",
        input: object(["action": .string("snapshot")]),
        running: false
    )
    expect(snapshot.kind == "窗口快照" && snapshot.primary == "前台窗口", "Computer snapshot default target")

    let drag = RemoteToolLabel.summary(
        name: "Computer",
        input: object([
            "action": .string("drag"),
            "from_x": .number(1),
            "from_y": .number(2),
            "to_x": .number(3),
            "to_y": .number(4),
        ]),
        running: false
    )
    expect(drag.kind == "拖拽" && drag.primary == "(1, 2) → (3, 4)", "Computer drag path")

    let key = RemoteToolLabel.summary(
        name: "Computer",
        input: object(["action": .string("key"), "keys": .string("cmd+c")]),
        running: false
    )
    expect(key.kind == "按键" && key.primary == "cmd+c", "Computer key chord")
}

// Invest tools mirror the desktop labels.
do {
    let instruments = RemoteToolLabel.summary(
        name: "invest_instruments",
        input: object(["sector": .string("801120")]),
        running: true
    )
    expect(instruments.kind == "正在查找标的" && instruments.primary == "板块 801120", "invest_instruments sector")

    let watch = RemoteToolLabel.summary(
        name: "invest_instruments",
        input: object(["watch": .bool(true)]),
        running: false
    )
    expect(watch.kind == "标的" && watch.primary == "自选", "invest_instruments watch")

    let indicators = RemoteToolLabel.summary(
        name: "invest_indicators",
        input: object([
            "indicators": .array([
                object(["name": .string("rsi")]),
                object(["name": .string("macd")]),
            ]),
        ]),
        running: false
    )
    expect(indicators.kind == "技术指标" && indicators.primary == "RSI, MACD", "invest_indicators names")

    let history = RemoteToolLabel.summary(
        name: "invest_price_history",
        input: object(["period": .string("week")]),
        running: false
    )
    expect(history.kind == "K线" && history.primary == "当前标的 · 周线", "invest_price_history period")

    let docs = RemoteToolLabel.summary(
        name: "invest_docs",
        input: object(["query": .string("估值方法")]),
        running: false
    )
    expect(docs.kind == "本地文档" && docs.primary == "估值方法", "invest_docs query")

    let quote = RemoteToolLabel.summary(
        name: "invest_quote",
        input: object(["scope": .string("stock:600519")]),
        running: false
    )
    expect(quote.kind == "行情" && quote.primary == "stock:600519", "invest_quote scope")

    let forecast = RemoteToolLabel.summary(
        name: "invest_record_forecast",
        input: object(["direction": .string("看多")]),
        running: true
    )
    expect(forecast.kind == "正在记录预测" && forecast.primary == "看多", "invest_record_forecast")
}

// MARK: - Citations

do {
    let records = RemoteCitations.evidenceRecords(outputs: [
        "[e1] invest_quote · 贵州茅台(600519) · 本地行情库 · 截至 2026-12-22\nbody",
        "[e1] duplicate should be ignored",
        "line one is not a header\n[e2] body line is data",
        "[e3] 专家报告 · 基本面研究 · 模型分析   \n",
    ])
    expect(records.count == 2, "evidence records: only first-line headers, no duplicates")
    expect(records["e1"] == "invest_quote · 贵州茅台(600519) · 本地行情库 · 截至 2026-12-22", "e1 descriptor")
    expect(records["e3"] == "专家报告 · 基本面研究 · 模型分析", "e3 descriptor trimmed")
    expect(records["e2"] == nil, "body line is data")

    let ids = RemoteCitations.citedIds(text: "a [e3, e1] b [e2-e4] c [e4–e2] d [e1; e3]", exists: { records[$0] != nil || $0 == "e4" })
    expect(ids == ["e3", "e1", "e2", "e4"], "cited ids first appearance with ranges, got \(ids)")
    let known = RemoteCitations.citedIds(text: "x [e1-e5] y [e9]", exists: { $0 == "e1" || $0 == "e3" || $0 == "e5" })
    expect(known == ["e1", "e3", "e5", "e9"], "range keeps endpoints and existing middles, got \(known)")

    let sources = RemoteCitations.citeSources(
        text: "先看 [e2]，再看 [e1, e2] 和 [e9]",
        records: ["e1": "desc one", "e2": "desc two"]
    )
    expect(sources == [
        CitationSource(id: "e2", n: 1, descriptor: "desc two"),
        CitationSource(id: "e1", n: 2, descriptor: "desc one"),
    ], "citeSources numbers by first appearance and drops unknown")

    let numbered = RemoteCitations.numberCitations(
        text: "A [e7, e12] B [e1-e2] C [e99] D[unknown] E [e2]",
        sources: [
            CitationSource(id: "e1", n: 1, descriptor: "one"),
            CitationSource(id: "e2", n: 2, descriptor: "two"),
            CitationSource(id: "e7", n: 3, descriptor: "seven"),
            CitationSource(id: "e12", n: 4, descriptor: "twelve"),
        ]
    )
    expect(numbered == "A [3, 4] B [1, 2] C D[unknown] E [2]", "numberCitations got \(numbered)")

    let cited = RemoteCitations.citedIn(text: "only [e2]", sources: sources)
    expect(cited == [CitationSource(id: "e2", n: 1, descriptor: "desc two")], "citedIn filters")
}

// Rendered rows: citations are numbered per turn and only on rows with evidence.
do {
    let tool = RemoteChatRow(
        id: "t1",
        kind: .tool,
        text: "[e1] invest_quote · 贵州茅台(600519) · 本地行情库\nclose 1500",
        toolName: "invest_quote",
        toolDone: true,
        toolFailed: false
    )
    let user = RemoteChatRow(id: "u1", kind: .user, text: "怎么看", toolName: nil, toolDone: true, toolFailed: false)
    let answer = RemoteChatRow(id: "a1", kind: .assistant, text: "收盘价 [e1]", toolName: nil, toolDone: true, toolFailed: false)
    let rendered = RemoteCitations.renderedRows([user, tool, answer])
    expect(rendered["a1"]?.text == "收盘价 [1]", "rendered answer numbering got \(String(describing: rendered["a1"]?.text))")
    expect(rendered["a1"]?.sources == [
        CitationSource(id: "e1", n: 1, descriptor: "invest_quote · 贵州茅台(600519) · 本地行情库"),
    ], "rendered answer sources")

    let plain = RemoteCitations.renderedRows([user, answer])
    expect(plain.isEmpty, "no evidence headers leaves text untouched")
}

// MARK: - ChatItem history decoding

do {
    let summaryText = "This session is being continued from a previous conversation that ran out of context. The conversation is summarized below:\n\n摘要正文\n\nContinue the conversation from where it left off without asking the user any further questions. Resume directly."
    expect(RemoteCompaction.isSummaryText(summaryText), "summary preamble detected")
    expect(RemoteCompaction.summaryBody(summaryText) == "摘要正文", "summary body extracted")
    expect(RemoteCompaction.summaryBody("plain") == "plain", "non-summary passthrough")
    let history: [JSONValue] = [
        object([
            "type": .string("message"),
            "role": .string("user"),
            "content": .array([object(["type": .string("text"), "text": .string("改一下")])]),
        ]),
        object([
            "type": .string("message"),
            "role": .string("assistant"),
            "content": .array([
                object([
                    "type": .string("tool_use"),
                    "id": .string("call-1"),
                    "name": .string("Read"),
                    "input": object(["file_path": .string("a.ts")]),
                ]),
                object([
                    "type": .string("tool_use"),
                    "id": .string("call-2"),
                    "name": .string("Bash"),
                    "input": object(["command": .string("ls")]),
                ]),
                object(["type": .string("thinking"), "text": .string("hidden")]),
            ]),
        ]),
        object([
            "type": .string("message"),
            "role": .string("user"),
            "content": .array([
                object([
                    "type": .string("tool_result"),
                    "tool_use_id": .string("call-1"),
                    "content": .string("file body"),
                    "is_error": .bool(false),
                    "diffStats": object(["added": .number(3), "removed": .number(1)]),
                ]),
                object([
                    "type": .string("tool_result"),
                    "tool_use_id": .string("call-2"),
                    "content": .string("boom"),
                    "is_error": .bool(true),
                ]),
                object([
                    "type": .string("tool_result"),
                    "tool_use_id": .string("call-3"),
                    "content": .string("schema"),
                    "is_error": .bool(false),
                ]),
            ]),
        ]),
        object([
            "type": .string("message"),
            "role": .string("assistant"),
            "content": .array([
                object([
                    "type": .string("tool_use"),
                    "id": .string("call-3"),
                    "name": .string("ToolSearch"),
                    "input": object(["query": .string("mcp")]),
                ]),
            ]),
        ]),
    ]
    let rows = RemoteSessionStore.rows(fromHistory: history)
    expect(rows.count == 3, "history pairs tool results and skips thinking, got \(rows.count)")
    expect(rows[0].kind == .user && rows[0].text == "改一下", "history user row")
    expect(rows[1].kind == .tool && rows[1].toolName == "Read" && rows[1].text == "file body", "history tool output")
    expect(rows[1].toolFailed == false && rows[1].toolInput?["file_path"]?.stringValue == "a.ts", "history tool input")
    expect(rows[1].toolDiffStats == RemoteDiffStats(added: 3, removed: 1), "history tool diff stats")
    expect(rows[2].kind == .tool && rows[2].toolName == "Bash" && rows[2].text == "boom", "history tool error output")
    expect(rows[2].toolFailed == true, "history tool error flag")

    let withCompact = RemoteSessionStore.rows(fromHistory: [
        object([
            "type": .string("message"),
            "role": .string("user"),
            "content": .array([object(["type": .string("text"), "text": .string(summaryText)])]),
        ]),
        object([
            "type": .string("message"),
            "role": .string("assistant"),
            "content": .array([object(["type": .string("text"), "text": .string("继续")])]),
        ]),
    ])
    expect(withCompact.count == 2, "summary + continuation rows")
    expect(withCompact[0].kind == .compact && withCompact[0].text == "摘要正文", "summary becomes compact row")
    expect(withCompact[1].kind == .assistant && withCompact[1].text == "继续", "continuation")
}

// A compact boundary closes the citation turn so numbering restarts below it.
do {
    let tool = RemoteChatRow(
        id: "t1",
        kind: .tool,
        text: "[e1] invest_quote · 贵州茅台(600519)\nclose 1500",
        toolName: "invest_quote",
        toolDone: true,
        toolFailed: false
    )
    let answer = RemoteChatRow(id: "a1", kind: .assistant, text: "收盘价 [e1]", toolName: nil, toolDone: true, toolFailed: false)
    let compact = RemoteChatRow(id: "c1", kind: .compact, text: "摘要", toolName: nil, toolDone: true, toolFailed: false)
    let after = RemoteChatRow(id: "a2", kind: .assistant, text: "引用 [e1]", toolName: nil, toolDone: true, toolFailed: false)
    let rendered = RemoteCitations.renderedRows([tool, answer, compact, after])
    expect(rendered["a1"]?.text == "收盘价 [1]", "turn before compact numbered")
    expect(rendered["a2"]?.text == "引用 [1]", "turn after compact restarts citation numbering")
    expect(rendered["a2"]?.sources == [
        CitationSource(id: "e1", n: 1, descriptor: "invest_quote · 贵州茅台(600519)"),
    ], "post-compact turn cites its own numbering")
}

// Stream pacing: queued deltas reveal over frames; a structural event waits
// behind the text; immediate events bypass; reset drops what was not shown.
do {
    final class ManualClock: FrameClock {
        var time: Double = 0
        var pending: (@MainActor (Double) -> Void)?
        func schedule(_ frame: @escaping @MainActor (Double) -> Void) { pending = frame }
        func cancel() { pending = nil }
        func now() -> Double { time }
        func fire() {
            time += 16
            let frame = pending
            pending = nil
            frame?(time)
        }
    }
    let clock = ManualClock()
    var shown = ""
    var events: [String] = []
    let pacer = StreamPacer(
        clock: clock,
        dispatchDelta: { _, chunk in shown += chunk },
        dispatchEvent: { event in events.append(event["t"]?.stringValue ?? "") }
    )
    pacer.acceptDelta(.text, "hello world")
    pacer.acceptEvent(.object(["t": .string("barrier")]), immediate: false)
    pacer.acceptEvent(.object(["t": .string("now")]), immediate: true)
    expect(shown.isEmpty, "delta waits for the display frame")
    expect(events == ["now"], "immediate event bypasses the queue")
    clock.fire()
    expect(!shown.isEmpty && shown.count < "hello world".count, "first frame reveals a prefix")
    expect(events == ["now"], "barrier waits behind the queued text")
    var frames = 1
    while events.count < 2 && frames < 20 {
        clock.fire()
        frames += 1
    }
    expect(shown == "hello world", "all text revealed")
    expect(events == ["now", "barrier"], "barrier dispatched after the text")
    expect(frames < 20, "burst drains over a handful of frames")

    pacer.acceptDelta(.text, "dropped")
    pacer.reset()
    clock.fire()
    expect(shown == "hello world", "reset drops unrevealed text")
}

print("remote-check: ok")
