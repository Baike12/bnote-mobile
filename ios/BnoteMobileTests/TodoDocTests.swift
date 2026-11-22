import XCTest
@testable import BnoteMobile

/// The document model is the interop contract with the web page and the Mac,
/// so these cases mirror `b-todo/web/src/todoDoc.test.ts` exactly.
final class TodoDocTests: XCTestCase {
    private let today = "2026-11-19"

    private func docOf(_ entries: String...) -> String {
        "# 2026-11-19\n\n\(entries.joined(separator: "\n"))\n\n下午写点别的。"
    }

    private func lines(_ doc: String) -> [String] {
        doc.components(separatedBy: "\n")
    }

    func testRegionBoundaries() {
        let doc = docOf("- [ ] 买牛奶", "- [x] 写周报 ✅ 2026-11-18", "- 无勾选的普通项")
        let region = TodoDoc.parseDailyRegion(lines(doc))
        XCTAssertEqual(region.headerEnd, 1)
        XCTAssertEqual(region.entries, [
            .init(start: 3, end: 3),
            .init(start: 4, end: 4),
            .init(start: 5, end: 5),
        ])
        XCTAssertEqual(region.lastListLine, 5)
    }

    func testRegionStopsAtProse() {
        let doc = "- [ ] 买牛奶\n\n正文开始"
        let region = TodoDoc.parseDailyRegion(lines(doc))
        XCTAssertEqual(region.entries, [.init(start: 1, end: 1)])
        XCTAssertEqual(region.lastListLine, 1)
        XCTAssertEqual(TodoDoc.restOfDoc(lines(doc)), "正文开始")
    }

    func testEntriesUseStampStrippedIdentity() {
        let entries = TodoDoc.entriesOf(lines(docOf("- [ ] 买牛奶", "- [x] 写周报 ✅ 2026-11-18")))
        XCTAssertEqual(entries.map(\.identity), ["买牛奶", "写周报"])
        XCTAssertEqual(entries.map(\.done), [false, true])
        XCTAssertTrue(entries[1].boxed)
    }

    func testToggleWritesAndStripsStamp() throws {
        let doc = docOf("- [x] 写周报 ✅ 2026-11-18")
        let out = try TodoDoc.toggleEntry(doc, identity: "写周报", done: false, today: today)
        XCTAssertTrue(out.contains("- [ ] 写周报\n"))
        XCTAssertFalse(out.contains("✅"))
        let done = try TodoDoc.toggleEntry(out, identity: "写周报", done: true, today: today)
        XCTAssertTrue(done.contains("- [x] 写周报 ✅ \(today)"))
    }

    func testTogglePlainBulletAndIndent() throws {
        let plain = try TodoDoc.toggleEntry(
            docOf("- 无勾选的普通项"),
            identity: "无勾选的普通项",
            done: true,
            today: today
        )
        XCTAssertTrue(plain.contains("- [x] 无勾选的普通项 ✅ \(today)"))

        let doc = "# 2026-11-19\n\n- [ ] 买牛奶\n  - [ ] 优惠时段去\n\n正文"
        let out = try TodoDoc.toggleEntry(doc, identity: "买牛奶", done: true, today: today)
        XCTAssertTrue(out.contains("- [x] 买牛奶 ✅ \(today)"))
        XCTAssertThrowsError(try TodoDoc.toggleEntry(doc, identity: "不存在的", done: true, today: today))
    }

    func testAddEntryShapes() {
        let doc = docOf("- [ ] 买牛奶")
        XCTAssertTrue(TodoDoc.addEntry(doc, text: "取快递", position: .append)
            .contains("- [ ] 买牛奶\n- [ ] 取快递"))
        XCTAssertTrue(TodoDoc.addEntry(doc, text: "取快递", position: .prepend)
            .contains("- [ ] 取快递\n- [ ] 买牛奶"))
        XCTAssertEqual(TodoDoc.addEntry("", text: "第一条", position: .append), "- [ ] 第一条\n")
        XCTAssertEqual(
            TodoDoc.addEntry("# 2026-11-19\n", text: "第一条", position: .append),
            "# 2026-11-19\n\n- [ ] 第一条\n"
        )
        let prose = "# 2026-11-19\n\n今天想做的事：\n- 记录一下"
        let head = lines(TodoDoc.addEntry(prose, text: "第一条", position: .append)).prefix(3)
        XCTAssertEqual(head.joined(separator: "\n"), "# 2026-11-19\n\n- [ ] 第一条")
    }

    func testMoveKeepsSubtreeAndNoOps() {
        let doc = docOf("- [ ] 甲", "- [ ] 乙", "- [ ] 丙")
        XCTAssertTrue(TodoDoc.moveEntry(doc, identity: "甲", toIndex: 2).contains("- [ ] 乙\n- [ ] 丙\n- [ ] 甲"))
        XCTAssertTrue(TodoDoc.moveEntry(doc, identity: "丙", toIndex: 0).contains("- [ ] 丙\n- [ ] 甲\n- [ ] 乙"))
        let withChild = docOf("- [ ] 甲\n  - 子项", "- [ ] 乙")
        let moved = TodoDoc.moveEntry(withChild, identity: "甲", toIndex: 1)
        XCTAssertTrue(moved.contains("  - 子项"))
        XCTAssertGreaterThan(moved.range(of: "甲")?.lowerBound ?? moved.startIndex,
                             moved.range(of: "乙")?.lowerBound ?? moved.startIndex)
        XCTAssertEqual(TodoDoc.moveEntry(doc, identity: "乙", toIndex: 1), doc)
    }

    func testEditKeepsBoxAndStamp() throws {
        let doc = docOf("- [x] 写周报 ✅ 2026-11-18")
        let out = try TodoDoc.editEntry(doc, identity: "写周报", newText: "写季度总结")
        XCTAssertTrue(out.contains("- [x] 写季度总结 ✅ 2026-11-18"))
    }

    func testDeleteRemovesBlockAndCollapsesHeader() throws {
        let doc = docOf("- [ ] 甲", "- [ ] 乙")
        let out = try TodoDoc.deleteEntry(doc, identity: "甲")
        XCTAssertFalse(out.contains("甲"))
        XCTAssertTrue(out.contains("- [ ] 乙"))
        XCTAssertTrue(out.contains("下午写点别的。"))
        XCTAssertEqual(
            try TodoDoc.deleteEntry("# 2026-11-19\n\n- [ ] 甲\n\n正文", identity: "甲"),
            "# 2026-11-19\n\n正文"
        )
    }

    func testApplyDispatchesEveryOp() throws {
        let doc = docOf("- [ ] 甲")
        XCTAssertTrue(try TodoDoc.apply(doc, op: .add(text: "新项"), today: today).contains("- [ ] 新项"))
        XCTAssertTrue(try TodoDoc.apply(doc, op: .toggle(identity: "甲", done: true), today: today)
            .contains("- [x] 甲 ✅"))
        XCTAssertTrue(try TodoDoc.apply(doc, op: .edit(identity: "甲", newText: "乙"), today: today)
            .contains("[ ] 乙"))
        XCTAssertFalse(try TodoDoc.apply(doc, op: .delete(identity: "甲"), today: today).contains("甲"))
        let two = docOf("- [ ] 甲", "- [ ] 乙")
        XCTAssertTrue(try TodoDoc.apply(two, op: .move(identity: "甲", toIndex: 1), today: today)
            .contains("- [ ] 乙\n- [ ] 甲"))
    }

    func testPairInviteParsingRejectsWrongShapes() throws {
        let room = String(repeating: "ab", count: 16)
        let keyHex = String(repeating: "cd", count: 32)
        let codeHex = String(repeating: "ef", count: 16)
        let link = "bnote-mobile://pair?v=1&relay=wss%3A%2F%2F101.96.243.197%2Fbnote-relay%2Fws"
            + "&room=\(room)&mac_ed=\(keyHex)&mac_x=\(keyHex)&code=\(codeHex)&exp=\(Int(Date().timeIntervalSince1970) + 60)"
        let invite = try PairInvite.parse(link)
        XCTAssertEqual(invite.room, room)
        XCTAssertEqual(invite.macEd.count, 32)
        XCTAssertThrowsError(try PairInvite.parse("https://example.com"))
        XCTAssertThrowsError(try PairInvite.parse(link.replacingOccurrences(of: "wss%3A", with: "ws%3A")))
    }
}
