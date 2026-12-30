import XCTest
@testable import BnoteMobile

/// Block parsing and header-title rules for the remote chat panel.
final class MarkdownParserTests: XCTestCase {
    func testHeadingsParagraphsAndRules() {
        let blocks = MarkdownParser.parse("""
        ## 六、Hooks

        第一行
        第二行

        ---

        ### 小标题 ###
        """)
        XCTAssertEqual(blocks, [
            .heading(level: 2, text: "六、Hooks"),
            .paragraph("第一行\n第二行"),
            .rule,
            .heading(level: 3, text: "小标题"),
        ])

        XCTAssertEqual(
            MarkdownParser.parse("标题\n==="),
            [.heading(level: 1, text: "标题")]
        )
        XCTAssertEqual(
            MarkdownParser.parse("标题\n---"),
            [.heading(level: 2, text: "标题")]
        )
    }

    func testFencedCodeBlocksKeepContentAndUnclosedFence() {
        let closed = MarkdownParser.parse("""
        ```swift
        let x = 1

        print(x)
        ```
        结束
        """)
        XCTAssertEqual(closed, [
            .codeBlock(language: "swift", code: "let x = 1\n\nprint(x)"),
            .paragraph("结束"),
        ])

        let streaming = MarkdownParser.parse("前文\n```json\n{\"a\": 1")
        XCTAssertEqual(streaming, [
            .paragraph("前文"),
            .codeBlock(language: "json", code: "{\"a\": 1"),
        ])
    }

    func testListsNestingTasksAndContinuation() {
        let blocks = MarkdownParser.parse("""
        - 第一项
          - 子项
        - [x] 已完成
        - [ ] 未完成
        续行
        1. 有序一
        2. 有序二
        """)
        guard case .list(let items) = blocks.first, blocks.count == 1 else {
            return XCTFail("expected one list, got \(blocks)")
        }
        XCTAssertEqual(items.count, 6)
        XCTAssertEqual(items[0], MarkdownListItem(depth: 0, marker: .bullet, ordinal: nil, checked: nil, text: "第一项"))
        XCTAssertEqual(items[1], MarkdownListItem(depth: 1, marker: .bullet, ordinal: nil, checked: nil, text: "子项"))
        XCTAssertEqual(items[2], MarkdownListItem(depth: 0, marker: .bullet, ordinal: nil, checked: true, text: "已完成"))
        XCTAssertEqual(items[3], MarkdownListItem(depth: 0, marker: .bullet, ordinal: nil, checked: false, text: "未完成\n续行"))
        XCTAssertEqual(items[4], MarkdownListItem(depth: 0, marker: .ordered, ordinal: 1, checked: nil, text: "有序一"))
        XCTAssertEqual(items[5], MarkdownListItem(depth: 0, marker: .ordered, ordinal: 2, checked: nil, text: "有序二"))
    }

    func testQuoteParsesInnerBlocks() {
        let blocks = MarkdownParser.parse("""
        > 引用 **第一段**
        > - 引用列表
        """)
        XCTAssertEqual(blocks, [
            .quote([
                .paragraph("引用 **第一段**"),
                .list([MarkdownListItem(depth: 0, marker: .bullet, ordinal: nil, checked: nil, text: "引用列表")]),
            ]),
        ])
    }

    func testPipeTablesAlignColumns() {
        let blocks = MarkdownParser.parse("""
        | 名称 | 数量 | 备注 |
        | :--- | :---: | ---: |
        | a | 1 | 左对齐 |
        | b \\| c | 2 | 转义 |
        """)
        XCTAssertEqual(blocks, [
            .table(MarkdownTable(
                headers: ["名称", "数量", "备注"],
                alignments: [.leading, .center, .trailing],
                rows: [
                    ["a", "1", "左对齐"],
                    ["b | c", "2", "转义"],
                ]
            )),
        ])
    }

    func testSessionTitlesNeverShowOpaqueIds() {
        let id = String(repeating: "ab", count: 16)
        XCTAssertTrue(RemoteSessionTitle.isOpaqueIdentifier(id))
        XCTAssertFalse(RemoteSessionTitle.isOpaqueIdentifier("Hello"))
        XCTAssertEqual(RemoteSessionTitle.display(title: id, transcriptId: id), "新会话")
        XCTAssertEqual(RemoteSessionTitle.display(title: "修复登录"), "修复登录")
        XCTAssertEqual(
            RemoteSessionTitle.header(projectName: "cc", title: id, transcriptId: id),
            "cc"
        )
        XCTAssertEqual(
            RemoteSessionTitle.header(projectName: "", title: id, transcriptId: id),
            "代码会话"
        )
        XCTAssertEqual(
            RemoteSessionTitle.header(projectName: nil, title: "修复登录"),
            "修复登录"
        )
    }

    func testDocumentBlockOffsetsPointAtBlockStarts() {
        let source = """
        # 标题

        第一段
        第二行

        ```swift
        let x = 1
        ```

        - 一
        - 二
        """
        let document = MarkdownParser.parseDocument(source)
        XCTAssertEqual(document.blocks.count, document.blockOffsets.count)
        XCTAssertEqual(document.blocks.count, 4)
        let bytes = Array(source.utf8)
        for (block, offset) in zip(document.blocks, document.blockOffsets) {
            let start = String(decoding: bytes[offset...], as: UTF8.self)
            switch block {
            case .heading(let level, _):
                XCTAssertEqual(level, 1)
                XCTAssertTrue(start.hasPrefix("# 标题"), start)
            case .paragraph:
                XCTAssertTrue(start.hasPrefix("第一段"), start)
            case .codeBlock:
                XCTAssertTrue(start.hasPrefix("```swift"), start)
            case .list:
                XCTAssertTrue(start.hasPrefix("- 一"), start)
            default:
                XCTFail("unexpected block \(block)")
            }
        }
    }

    @MainActor
    func testIncrementalCacheMatchesFullParseWhileStreaming() {
        let source = """
        ## 标题

        第一段 **加粗** 与 `代码`。
        第二行。

        ```swift
        let a = 1
        let b = 2
        ```

        - 列表一
          - 子项
        - 列表二

        | A | B |
        | --- | ---: |
        | 1 | 2 |

        > 引用

        结尾段落
        """
        let id = "stream-\(UUID().uuidString)"
        defer { MarkdownDocumentCache.shared.removeAll() }
        // Feed growing prefixes of mixed sizes (per character and in chunks).
        var index = source.startIndex
        var chunk = 1
        while index < source.endIndex {
            let end = source.index(index, offsetBy: chunk, limitedBy: source.endIndex) ?? source.endIndex
            let prefix = String(source[..<end])
            let cached = MarkdownDocumentCache.shared.blocks(for: id, text: prefix)
            XCTAssertEqual(cached, MarkdownParser.parse(prefix), "prefix length \(prefix.count)")
            index = end
            chunk = chunk == 1 ? 3 : (chunk == 3 ? 7 : 1)
        }
    }

    @MainActor
    func testIncrementalCacheRebuildsOnNonAppendEdit() {
        let id = "edit-\(UUID().uuidString)"
        defer { MarkdownDocumentCache.shared.removeAll() }
        let first = MarkdownDocumentCache.shared.blocks(for: id, text: "第一段\n\n第二段")
        XCTAssertEqual(first, [.paragraph("第一段"), .paragraph("第二段")])
        let replaced = MarkdownDocumentCache.shared.blocks(for: id, text: "第一段\n\n# 标题")
        XCTAssertEqual(replaced, [.paragraph("第一段"), .heading(level: 1, text: "标题")])
    }

    func testInlineMarkupFastPathOnlySkipsPlainProse() {
        XCTAssertFalse(InlineMarkdownText.hasInlineMarkup("普通的一段中文，没有标记。"))
        XCTAssertFalse(InlineMarkdownText.hasInlineMarkup("plain English text 123"))
        XCTAssertTrue(InlineMarkdownText.hasInlineMarkup("**加粗**"))
        XCTAssertTrue(InlineMarkdownText.hasInlineMarkup("`code`"))
        XCTAssertTrue(InlineMarkdownText.hasInlineMarkup("[链接](https://example.com)"))
        XCTAssertTrue(InlineMarkdownText.hasInlineMarkup("~~删除~~"))
        XCTAssertTrue(InlineMarkdownText.hasInlineMarkup("a &amp; b"))
        XCTAssertTrue(InlineMarkdownText.hasInlineMarkup("\\*转义"))
    }

    @MainActor
    func testTranscriptRendererCachesRowsAndMarksStreamingTail() {
        let tool = RemoteChatRow(
            id: "t1",
            kind: .tool,
            text: "[e1] invest_quote · 贵州茅台\nclose 1500",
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
        var answer = RemoteChatRow(
            id: "a1",
            kind: .assistant,
            text: "收盘价 [e1]",
            toolName: nil,
            toolDone: true,
            toolFailed: false
        )
        let renderer = RemoteTranscriptRenderer()
        let first = renderer.items(rows: [user, tool, answer], streamingRowId: "a1")
        let firstAnswer = first.filter {
            if case .assistantBlock = $0 { return true }
            return false
        }
        XCTAssertEqual(firstAnswer.count, 1)
        if case .assistantBlock(_, let block, let isLast, let sources, let isStreaming) = firstAnswer[0] {
            XCTAssertEqual(block, .paragraph("收盘价 [1]"))
            XCTAssertTrue(isLast)
            XCTAssertTrue(isStreaming)
            XCTAssertEqual(sources.map(\.descriptor), ["invest_quote · 贵州茅台"])
        } else {
            XCTFail("expected assistant block")
        }
        // Unchanged rows keep the very same item values across frames.
        let second = renderer.items(rows: [user, tool, answer], streamingRowId: "a1")
        XCTAssertEqual(first, second)
        // The streaming row grows: only its tail item changes, and the turn's
        // numbering matches the pure citation renderer.
        answer.text += " 与 [e1] 复核。"
        let third = renderer.items(rows: [user, tool, answer], streamingRowId: "a1")
        let pure = RemoteCitations.renderedRows([user, tool, answer])
        let thirdAnswer = third.filter {
            if case .assistantBlock = $0 { return true }
            return false
        }
        if case .assistantBlock(_, let block, _, let sources, let isStreaming) = thirdAnswer[0] {
            XCTAssertEqual(block, .paragraph(pure["a1"]?.text ?? ""))
            XCTAssertEqual(sources, pure["a1"]?.sources ?? [])
            XCTAssertTrue(isStreaming)
        } else {
            XCTFail("expected assistant block")
        }
        // When the turn ends the last block becomes selectable again.
        let finished = renderer.items(rows: [user, tool, answer], streamingRowId: nil)
        if case .assistantBlock(_, _, _, _, let isStreaming) = finished.last {
            XCTAssertFalse(isStreaming)
        } else {
            XCTFail("expected assistant block")
        }
    }
}
