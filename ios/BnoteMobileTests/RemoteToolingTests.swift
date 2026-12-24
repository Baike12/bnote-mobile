import XCTest
@testable import BnoteMobile

/// Pure phone-side remote logic: tool summaries, invest citations, error copy,
/// and ChatItem history decoding. Mirrors `scripts/remote-check`.
final class RemoteToolingTests: XCTestCase {
    private func object(_ pairs: KeyValuePairs<String, JSONValue>) -> JSONValue {
        var map: [String: JSONValue] = [:]
        for (key, value) in pairs { map[key] = value }
        return .object(map)
    }

    func testRelayErrorCarriesServerMessageAndInvestCode() {
        let disabled = RelayClient.RelayError.relay("INVEST_DISABLED", "off in settings")
        XCTAssertEqual(disabled.relayCode, "INVEST_DISABLED")
        XCTAssertTrue(disabled.localizedDescription.contains("投资研究"))
        let bad = RelayClient.RelayError.relay("BAD_PARAMS", "scope")
        XCTAssertEqual(bad.relayCode, "BAD_PARAMS")
        XCTAssertTrue(bad.localizedDescription.contains("scope"))
        XCTAssertEqual(
            RelayClient.RelayError.relay("INTERNAL", nil).localizedDescription,
            "Mac 内部错误"
        )
        XCTAssertNil(RelayClient.RelayError.notConnected.relayCode)
    }

    func testToolSummariesMirrorDesktopLabels() {
        let read = RemoteToolLabel.summary(
            name: "Read",
            input: object(["file_path": .string("src/lib.rs")]),
            running: true
        )
        XCTAssertEqual(read.kind, "正在读取")
        XCTAssertEqual(read.primary, "src/lib.rs")

        let done = RemoteToolLabel.summary(
            name: "read_file",
            input: object(["file_path": .string("src/lib.rs")]),
            running: false
        )
        XCTAssertEqual(done.kind, "已读取")

        let bash = RemoteToolLabel.summary(
            name: "Bash",
            input: object(["command": .string("cargo   test\n  --lib")]),
            running: false
        )
        XCTAssertEqual(bash.primary, "cargo test --lib")

        let mcp = RemoteToolLabel.summary(name: "mcp__github__list_issues", input: nil, running: false)
        XCTAssertEqual(mcp.kind, "已调用 MCP")
        XCTAssertEqual(mcp.primary, "github · list_issues")

        let unknown = RemoteToolLabel.summary(name: "Custom", input: nil, running: false)
        XCTAssertEqual(unknown.kind, "Custom")
        XCTAssertTrue(unknown.primary.isEmpty)

        let report = RemoteToolLabel.outputText(name: "Agent", output: "报告正文\nagentId: abc123\n")
        XCTAssertEqual(report, "报告正文")
        let plain = RemoteToolLabel.outputText(name: "Read", output: "keep\nagentId: text\n")
        XCTAssertEqual(plain, "keep\nagentId: text\n")
        XCTAssertTrue(RemoteToolLabel.isSilentTool("ToolSearch"))
        XCTAssertFalse(RemoteToolLabel.isSilentTool("read_file"))
    }

    func testStructuredQuestionParsingAndAnswerFormat() {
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
        XCTAssertEqual(questions.count, 2)
        XCTAssertEqual(questions[0].options[0].description, "快")
        XCTAssertEqual(questions[0].options[1].preview, "B 预览")
        XCTAssertEqual(RemoteQuestions.parse(.array([object(["question": .string("")])])), [])

        var single = RemoteQuestions.toggle(
            question: questions[0],
            draft: RemoteQuestionDraft(),
            label: "A"
        )
        XCTAssertEqual(single.selected, ["A"])
        single = RemoteQuestions.setCustom(question: questions[0], draft: single, custom: "自定义")
        XCTAssertTrue(single.selected.isEmpty)
        XCTAssertEqual(single.custom, "自定义")
        single = RemoteQuestions.toggle(question: questions[0], draft: single, label: "B")
        XCTAssertEqual(single.selected, ["B"])
        XCTAssertTrue(single.custom.isEmpty)

        var multi = RemoteQuestions.toggle(
            question: questions[1],
            draft: RemoteQuestionDraft(),
            label: "编译"
        )
        multi = RemoteQuestions.toggle(question: questions[1], draft: multi, label: "测试")
        multi = RemoteQuestions.setCustom(question: questions[1], draft: multi, custom: " 额外 ")
        XCTAssertEqual(RemoteQuestions.answerValues(multi), ["编译", "测试", "额外"])

        let drafts = [0: single, 1: multi]
        XCTAssertTrue(RemoteQuestions.allAnswered(questions, drafts: drafts))
        XCTAssertEqual(
            RemoteQuestions.formatAnswers(questions: questions, drafts: drafts),
            "选哪个方案？\n→ B\n\n要哪些检查？\n→ 编译, 测试, 额外"
        )
        XCTAssertEqual(
            RemoteQuestions.formatAnswers(questions: questions, drafts: [1: multi]),
            "要哪些检查？\n→ 编译, 测试, 额外"
        )
    }

    func testUsageFormattingDiffStatsAndQueueParsing() {
        XCTAssertEqual(RemoteUsageFormat.tokenCount(517), "517")
        XCTAssertEqual(RemoteUsageFormat.tokenCount(3_100), "3.1k")
        XCTAssertEqual(RemoteUsageFormat.tokenCount(2_000), "2k")
        XCTAssertEqual(RemoteUsageFormat.tokenCount(380_000), "380k")
        XCTAssertEqual(RemoteUsageFormat.tokenCount(1_200_000), "1.2M")
        let usage = RemoteUsage(item: object([
            "input": .number(71_800),
            "output": .number(0),
            "cacheRead": .number(5_000),
        ]))
        XCTAssertEqual(RemoteUsageFormat.contextLabel(usage: usage, limit: 420_000), "71.8k/420k")
        XCTAssertEqual(RemoteUsageFormat.contextLabel(usage: nil, limit: 420_000), "—/420k")
        XCTAssertEqual(RemoteUsageFormat.contextLabel(usage: usage, limit: 0), "71.8k/—")

        let stats = RemoteDiffStats(item: object(["added": .number(4), "removed": .number(2)]))
        XCTAssertEqual(stats, RemoteDiffStats(added: 4, removed: 2))
        XCTAssertNil(RemoteDiffStats(item: object(["added": .number(1)])))

        let queued = RemoteQueuedInput(item: object([
            "id": .number(7),
            "text": .string("下一条"),
            "imageCount": .number(2),
        ]))
        XCTAssertEqual(queued?.id, 7)
        XCTAssertEqual(queued?.imageCount, 2)

        let selection = RemoteModelSelection(item: object([
            "providerId": .string("p1"),
            "modelId": .string("m1"),
            "thinking": .string("high"),
        ]))
        XCTAssertEqual(
            selection,
            RemoteModelSelection(providerId: "p1", modelId: "m1", thinking: "high")
        )
    }

    func testComputerSummaryNeverEchoesTypedText() {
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
        XCTAssertEqual(type.kind, "正在输入")
        XCTAssertFalse(type.title.contains(secret))
        XCTAssertFalse(type.title.contains("sk-"))
        XCTAssertTrue(type.primary.contains("元素 #4"))
        XCTAssertTrue(type.primary.contains("替换内容"))
        XCTAssertTrue(type.primary.contains("\(secret.count) 字"))
    }

    func testComputerSummaryMarksSystemInputAndCoordinates() {
        let click = RemoteToolLabel.summary(
            name: "Computer",
            input: object([
                "action": .string("click"),
                "element_id": .number(3),
                "app": .string("TextEdit"),
                "use_system_input": .bool(true),
            ]),
            running: true
        )
        XCTAssertEqual(click.kind, "正在点击")
        XCTAssertTrue(click.primary.hasPrefix("系统输入 · "))
        XCTAssertTrue(click.primary.contains("元素 #3"))
        XCTAssertTrue(click.primary.contains("TextEdit"))

        let coordinate = RemoteToolLabel.summary(
            name: "computer_use",
            input: object(["action": .string("click"), "x": .number(12.5), "y": .number(40)]),
            running: false
        )
        XCTAssertEqual(coordinate.kind, "点击")
        XCTAssertEqual(coordinate.primary, "(12.5, 40)")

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
        XCTAssertEqual(drag.primary, "(1, 2) → (3, 4)")
    }

    func testInvestToolSummaries() {
        let instruments = RemoteToolLabel.summary(
            name: "invest_instruments",
            input: object(["sector": .string("801120")]),
            running: true
        )
        XCTAssertEqual(instruments.kind, "正在查找标的")
        XCTAssertEqual(instruments.primary, "板块 801120")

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
        XCTAssertEqual(indicators.primary, "RSI, MACD")

        let history = RemoteToolLabel.summary(
            name: "invest_price_history",
            input: object(["period": .string("week")]),
            running: false
        )
        XCTAssertEqual(history.primary, "当前标的 · 周线")

        let forecast = RemoteToolLabel.summary(
            name: "invest_record_forecast",
            input: object(["direction": .string("看多")]),
            running: true
        )
        XCTAssertEqual(forecast.kind, "正在记录预测")
        XCTAssertEqual(forecast.primary, "看多")
    }

    func testEvidenceRecordsUseOnlyFirstLineHeaders() {
        let records = RemoteCitations.evidenceRecords(outputs: [
            "[e1] invest_quote · 贵州茅台(600519) · 本地行情库 · 截至 2026-12-22\nbody",
            "[e1] duplicate should be ignored",
            "line one is not a header\n[e2] body line is data",
            "[e3] 专家报告 · 基本面研究 · 模型分析   \n",
        ])
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records["e1"], "invest_quote · 贵州茅台(600519) · 本地行情库 · 截至 2026-12-22")
        XCTAssertEqual(records["e3"], "专家报告 · 基本面研究 · 模型分析")
        XCTAssertNil(records["e2"])
    }

    func testCitationsNumberByFirstAppearanceAndExpandRanges() {
        let records = ["e1": "desc one", "e2": "desc two"]
        let ids = RemoteCitations.citedIds(
            text: "a [e3, e1] b [e2-e4] c [e4–e2] d [e1; e3]",
            exists: { records[$0] != nil || $0 == "e4" }
        )
        XCTAssertEqual(ids, ["e3", "e1", "e2", "e4"])

        let sources = RemoteCitations.citeSources(
            text: "先看 [e2]，再看 [e1, e2] 和 [e9]",
            records: records
        )
        XCTAssertEqual(sources, [
            CitationSource(id: "e2", n: 1, descriptor: "desc two"),
            CitationSource(id: "e1", n: 2, descriptor: "desc one"),
        ])

        let numbered = RemoteCitations.numberCitations(
            text: "A [e7, e12] B [e1-e2] C [e99] D[unknown] E [e2]",
            sources: [
                CitationSource(id: "e1", n: 1, descriptor: "one"),
                CitationSource(id: "e2", n: 2, descriptor: "two"),
                CitationSource(id: "e7", n: 3, descriptor: "seven"),
                CitationSource(id: "e12", n: 4, descriptor: "twelve"),
            ]
        )
        XCTAssertEqual(numbered, "A [3, 4] B [1, 2] C D[unknown] E [2]")
    }

    func testRenderedRowsShareTurnNumbersAndFilterSourcesPerRow() {
        let tool = RemoteChatRow(
            id: "t1",
            kind: .tool,
            text: "[e1] invest_quote · 贵州茅台(600519) · 本地行情库\nclose 1500",
            toolName: "invest_quote",
            toolDone: true,
            toolFailed: false
        )
        let user = RemoteChatRow(
            id: "u1",
            kind: .user,
            text: "怎么看",
            toolName: nil,
            toolDone: true,
            toolFailed: false
        )
        let answer = RemoteChatRow(
            id: "a1",
            kind: .assistant,
            text: "收盘价 [e1]",
            toolName: nil,
            toolDone: true,
            toolFailed: false
        )
        let rendered = RemoteCitations.renderedRows([user, tool, answer])
        XCTAssertEqual(rendered["a1"]?.text, "收盘价 [1]")
        XCTAssertEqual(rendered["a1"]?.sources, [
            CitationSource(id: "e1", n: 1, descriptor: "invest_quote · 贵州茅台(600519) · 本地行情库"),
        ])
        XCTAssertTrue(RemoteCitations.renderedRows([user, answer]).isEmpty)
    }

    func testHistoryPairsToolResultsWithToolUses() {
        let summaryText = "This session is being continued from a previous conversation that ran out of context. The conversation is summarized below:\n\n摘要正文\n\nContinue the conversation from where it left off without asking the user any further questions. Resume directly."
        XCTAssertTrue(RemoteCompaction.isSummaryText(summaryText))
        XCTAssertEqual(RemoteCompaction.summaryBody(summaryText), "摘要正文")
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
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0].kind, .user)
        XCTAssertEqual(rows[1].toolName, "Read")
        XCTAssertEqual(rows[1].text, "file body")
        XCTAssertEqual(rows[1].toolFailed, false)
        XCTAssertEqual(rows[1].toolInput?["file_path"]?.stringValue, "a.ts")
        XCTAssertEqual(rows[1].toolDiffStats, RemoteDiffStats(added: 3, removed: 1))
        XCTAssertEqual(rows[2].toolName, "Bash")
        XCTAssertEqual(rows[2].text, "boom")
        XCTAssertEqual(rows[2].toolFailed, true)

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
        XCTAssertEqual(withCompact.count, 2)
        XCTAssertEqual(withCompact[0].kind, .compact)
        XCTAssertEqual(withCompact[0].text, "摘要正文")
        XCTAssertEqual(withCompact[1].text, "继续")
    }
}
