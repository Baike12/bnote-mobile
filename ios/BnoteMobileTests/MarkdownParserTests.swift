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
}
