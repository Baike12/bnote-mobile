import XCTest
@testable import BnoteMobile

/// The document model is the interop contract with the Mac; these cases
/// mirror the Rust daily-sync tests.
final class TodoDocTests: XCTestCase {
    private let today = "2026-11-19"

    private func docOf(_ entries: String...) -> String {
        "# 2026-11-19\n\n\(entries.joined(separator: "\n"))\n\n下午写点别的。"
    }

    private func lines(_ doc: String) -> [String] {
        doc.components(separatedBy: "\n")
    }

    /// The canonical fixed template: title, 待办 with its three lists, 足迹.
    private func templated(
        today: [String] = [],
        temp: [String] = [],
        history: [String] = []
    ) -> String {
        var lines = ["# 2026-11-19", "", "# 待办", "", "## 今日待办"]
        if !today.isEmpty { lines.append(contentsOf: today) }
        lines.append(contentsOf: ["", "## 临时待办"])
        if !temp.isEmpty { lines.append(contentsOf: temp) }
        lines.append(contentsOf: ["", "## 历史待办"])
        if !history.isEmpty { lines.append(contentsOf: history) }
        lines.append(contentsOf: ["", "# 足迹", ""])
        return lines.joined(separator: "\n")
    }

    func testRegionBoundaries() {
        let doc = docOf("- [ ] 买牛奶", "- [x] 写周报 ✅ 2026-11-18", "- 无勾选的普通项")
        let region = TodoDoc.parseDailyRegion(lines(doc))
        XCTAssertEqual(region.anchor, 1)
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

    func testEntriesBuildTheNestedTree() {
        let doc = "# 2026-11-19\n\n- [ ] 买牛奶\n  - [ ] 优惠时段去\n  - [x] 带购物袋 ✅ 2026-11-18\n    - [ ] 布袋\n- [ ] 写周报"
        let entries = TodoDoc.entriesOf(lines(doc))
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].children.map(\.identity), ["优惠时段去", "带购物袋"])
        XCTAssertEqual(entries[0].children.map(\.done), [false, true])
        XCTAssertEqual(entries[0].children[1].children.map(\.identity), ["布袋"])
        XCTAssertEqual(entries[0].children[0].parentIdentity, "买牛奶")
        XCTAssertEqual(entries[0].children[1].children[0].parentIdentity, "带购物袋")
        XCTAssertNil(entries[0].parentIdentity)
    }

    func testScaffoldIsTheFixedTemplate() {
        XCTAssertEqual(TodoDoc.dailyScaffold(day: today), templated())
    }

    func testTemplateParsesThreeSections() {
        let doc = templated(
            today: ["- [ ] 甲", "- [x] 乙 ✅ 2026-11-18"],
            temp: ["- [ ] 随手记"],
            history: ["- [ ] 昨天没做完"]
        )
        let all = lines(doc)
        XCTAssertNotNil(TodoDoc.parseDailyDoc(all).shell)
        XCTAssertEqual(TodoDoc.entriesOf(all, section: .today).map(\.identity), ["甲", "乙"])
        XCTAssertEqual(TodoDoc.entriesOf(all, section: .temp).map(\.identity), ["随手记"])
        XCTAssertEqual(TodoDoc.entriesOf(all, section: .history).map(\.identity), ["昨天没做完"])
        XCTAssertEqual(TodoDoc.entriesOf(all).map(\.section), [.today, .today, .temp, .history])
    }

    func testNumberedHeadingsStillResolveTheTemplate() {
        let doc = "# 2026-11-19\n\n# 1 待办\n\n## 1.1 今日待办\n\n- [ ] 甲\n\n"
            + "## 1.2 临时待办\n\n## 1.3 历史待办\n\n# 2 足迹\n"
        let all = lines(doc)
        XCTAssertNotNil(TodoDoc.parseDailyDoc(all).shell)
        XCTAssertEqual(TodoDoc.entriesOf(all, section: .today).map(\.identity), ["甲"])
    }

    func testOpsTargetTheirOwnSection() throws {
        let doc = templated(today: ["- [ ] 甲"], temp: ["- [ ] 甲"], history: ["- [ ] 乙"])
        let toggled = try TodoDoc.toggleEntry(doc, identity: "甲", section: .temp, done: true, today: today)
        XCTAssertEqual(TodoDoc.entriesOf(lines(toggled), section: .today).map(\.done), [false])
        XCTAssertEqual(TodoDoc.entriesOf(lines(toggled), section: .temp).map(\.done), [true])

        XCTAssertEqual(
            try TodoDoc.deleteEntry(doc, identity: "乙", section: .history),
            templated(today: ["- [ ] 甲"], temp: ["- [ ] 甲"])
        )
    }

    func testSectionScopedOpsFallBackToAnotherSection() throws {
        // A pending op replayed after another device moved the entry still lands.
        let moved = templated(temp: ["- [ ] 甲"])
        let out = try TodoDoc.toggleEntry(moved, identity: "甲", section: .today, done: true, today: today)
        XCTAssertTrue(out.contains("- [x] 甲 ✅ \(today)"))
    }

    func testMoveStaysInsideItsSection() {
        let doc = templated(today: ["- [ ] 甲", "- [ ] 乙"], temp: ["- [ ] 丙"])
        XCTAssertEqual(
            TodoDoc.moveEntry(doc, identity: "甲", toIndex: 1, section: .today),
            templated(today: ["- [ ] 乙", "- [ ] 甲"], temp: ["- [ ] 丙"])
        )
        XCTAssertEqual(
            TodoDoc.moveEntry(doc, identity: "丙", toIndex: 0, section: .temp),
            doc
        )
    }

    func testChildOpsAddressTheNestedItem() throws {
        let doc = "# 2026-11-19\n\n- [ ] 买牛奶\n  - [ ] 优惠时段去\n  - [x] 带购物袋 ✅ 2026-11-18\n    - [ ] 布袋\n- [ ] 写周报\n\n正文"

        let toggled = try TodoDoc.toggleEntry(doc, identity: "优惠时段去", parent: "买牛奶", done: true, today: today)
        XCTAssertTrue(toggled.contains("  - [x] 优惠时段去 ✅ \(today)"))
        XCTAssertTrue(toggled.contains("- [ ] 买牛奶\n"))

        let edited = try TodoDoc.editEntry(doc, identity: "优惠时段去", parent: "买牛奶", newText: "随时去")
        XCTAssertTrue(edited.contains("  - [ ] 随时去"))

        let deleted = try TodoDoc.deleteEntry(doc, identity: "带购物袋", parent: "买牛奶")
        XCTAssertFalse(deleted.contains("带购物袋"))
        XCTAssertFalse(deleted.contains("布袋"))
        XCTAssertTrue(deleted.contains("  - [ ] 优惠时段去"))
        XCTAssertTrue(deleted.contains("- [ ] 写周报"))

        XCTAssertThrowsError(
            try TodoDoc.toggleEntry(doc, identity: "布袋", parent: "买牛奶", done: true, today: today)
        )
    }

    func testAddChildAppendsUnderItsParent() {
        let doc = "# 2026-11-19\n\n- [ ] 买牛奶\n  - [ ] 优惠时段去\n  - [x] 带购物袋 ✅ 2026-11-18\n    - [ ] 布袋\n- [ ] 写周报\n\n正文"
        XCTAssertTrue(TodoDoc.addChildEntry(doc, parent: "买牛奶", text: "顺便取快递")
            .contains("  - [ ] 顺便取快递\n- [ ] 写周报"))
        XCTAssertTrue(TodoDoc.addChildEntry(doc, parent: "带购物袋", text: "两个")
            .contains("    - [ ] 两个\n- [ ] 写周报"))
        XCTAssertTrue(TodoDoc.addChildEntry(doc, parent: "写周报", text: "先列提纲")
            .contains("- [ ] 写周报\n  - [ ] 先列提纲"))
    }

    func testOpsRoundTripThroughCacheCoding() throws {
        let ops: [TodoDoc.Op] = [
            .toggle(identity: "子项", done: true, parent: "父项", section: .today),
            .add(text: "顶级"),
            .addChild(parent: "父项", text: "子项", section: .temp),
            .move(identity: "甲", toIndex: 1, section: .history),
            .edit(identity: "子项", newText: "新的", parent: "父项", section: .temp),
            .delete(identity: "子项", parent: "父项", section: .history),
        ]
        let data = try JSONEncoder().encode(ops)
        XCTAssertEqual(try JSONDecoder().decode([TodoDoc.Op].self, from: data), ops)

        // A cache written before lists existed carries no section and still decodes.
        let legacy = Data(#"[{"type":"toggle","identity":"甲","done":true}]"#.utf8)
        XCTAssertEqual(
            try JSONDecoder().decode([TodoDoc.Op].self, from: legacy),
            [.toggle(identity: "甲", done: true)]
        )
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
        // A legacy note grows the fixed template around its head list and the
        // new todo lands in 临时待办; nothing already written moves.
        let legacy = "# 2026-11-19\n\n- [ ] 甲\n\n下午写点别的。"
        XCTAssertEqual(
            TodoDoc.addEntry(legacy, text: "随手记", day: today),
            "# 2026-11-19\n\n# 待办\n\n## 今日待办\n\n- [ ] 甲\n\n## 临时待办\n- [ ] 随手记\n\n## 历史待办\n\n# 足迹\n\n下午写点别的。"
        )

        XCTAssertEqual(
            TodoDoc.addEntry("", text: "第一条", day: today),
            templated(temp: ["- [ ] 第一条"])
        )
        XCTAssertEqual(
            TodoDoc.addEntry(templated(today: ["- [ ] 甲"], temp: ["- [ ] 随手记"]), text: "新的", day: today),
            templated(today: ["- [ ] 甲"], temp: ["- [ ] 随手记", "- [ ] 新的"])
        )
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
        XCTAssertTrue(try TodoDoc.apply(doc, op: .add(text: "新项"), day: today, today: today)
            .contains("## 临时待办\n- [ ] 新项"))
        XCTAssertTrue(try TodoDoc.apply(doc, op: .toggle(identity: "甲", done: true), day: today, today: today)
            .contains("- [x] 甲 ✅"))
        XCTAssertTrue(try TodoDoc.apply(doc, op: .edit(identity: "甲", newText: "乙"), day: today, today: today)
            .contains("[ ] 乙"))
        XCTAssertFalse(try TodoDoc.apply(doc, op: .delete(identity: "甲"), day: today, today: today).contains("甲"))
        let two = docOf("- [ ] 甲", "- [ ] 乙")
        XCTAssertTrue(try TodoDoc.apply(two, op: .move(identity: "甲", toIndex: 1), day: today, today: today)
            .contains("- [ ] 乙\n- [ ] 甲"))
    }
}
