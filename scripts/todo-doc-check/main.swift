// Checks the daily document model against the fixed template shared with the
// Mac app (`bnote/src/daily/model.ts`, locked down by its model.test.ts).
//
//   swiftc ios/BnoteMobile/Core/Todo/TodoDoc.swift \
//          scripts/todo-doc-check/main.swift -o /tmp/todo-doc-check
//   /tmp/todo-doc-check

import Foundation

let today = "2026-11-19"

func docOf(_ entries: String...) -> String {
    "# 2026-11-19\n\n\(entries.joined(separator: "\n"))\n\n下午写点别的。"
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("todo-doc-check: " + message + "\n").utf8))
    exit(1)
}

func expect(_ condition: Bool, _ message: String) {
    if !condition { fail(message) }
}

// parseDailyRegion
do {
    let doc = docOf("- [ ] 买牛奶", "- [x] 写周报 ✅ 2026-11-18", "- 无勾选的普通项")
    let region = TodoDoc.parseDailyRegion(doc.components(separatedBy: "\n"))
    expect(region.anchor == 1, "anchor")
    expect(region.entries == [
        .init(start: 3, end: 3),
        .init(start: 4, end: 4),
        .init(start: 5, end: 5),
    ], "entries")
    expect(region.lastListLine == 5, "lastListLine")
}
do {
    let doc = "- [ ] 买牛奶\n\n正文开始"
    let lines = doc.components(separatedBy: "\n")
    let region = TodoDoc.parseDailyRegion(lines)
    expect(region.entries == [.init(start: 1, end: 1)], "region with prose")
    expect(region.lastListLine == 1, "lastListLine with prose")
    expect(TodoDoc.restOfDoc(lines) == "正文开始", "restOfDoc")
}

// entriesOf
do {
    let entries = TodoDoc.entriesOf(docOf("- [ ] 买牛奶", "- [x] 写周报 ✅ 2026-11-18").components(separatedBy: "\n"))
    expect(entries.map(\.identity) == ["买牛奶", "写周报"], "identities")
    expect(entries.map(\.done) == [false, true], "done")
    expect(entries[1].boxed, "boxed")
}

// entriesOf: nested items
do {
    let doc = "# 2026-11-19\n\n- [ ] 买牛奶\n  - [ ] 优惠时段去\n  - [x] 带购物袋 ✅ 2026-11-18\n    - [ ] 布袋\n- [ ] 写周报"
    let entries = TodoDoc.entriesOf(doc.components(separatedBy: "\n"))
    expect(entries.count == 2, "top-level count")
    expect(entries[0].children.map(\.identity) == ["优惠时段去", "带购物袋"], "children identities")
    expect(entries[0].children.map(\.done) == [false, true], "children done")
    expect(entries[0].children[1].children.map(\.identity) == ["布袋"], "grandchildren")
    expect(entries[0].children[0].parentIdentity == "买牛奶", "child parent identity")
    expect(entries[0].children[1].parentIdentity == "买牛奶", "nested child parent identity")
    expect(entries[0].children[1].children[0].parentIdentity == "带购物袋", "grandchild parent identity")
}

// Sub-item operations (mobile-only; the document text stays plain markdown).
do {
    let doc = "# 2026-11-19\n\n- [ ] 买牛奶\n  - [ ] 优惠时段去\n  - [x] 带购物袋 ✅ 2026-11-18\n    - [ ] 布袋\n- [ ] 写周报\n\n正文"

    let toggled = try TodoDoc.toggleEntry(doc, identity: "优惠时段去", parent: "买牛奶", done: true, today: today)
    expect(toggled.contains("  - [x] 优惠时段去 ✅ \(today)"), "toggle child keeps indent")
    expect(toggled.contains("- [ ] 买牛奶"), "toggle child leaves the parent")

    let edited = try TodoDoc.editEntry(doc, identity: "优惠时段去", parent: "买牛奶", newText: "随时去")
    expect(edited.contains("  - [ ] 随时去"), "edit child")

    let deleted = try TodoDoc.deleteEntry(doc, identity: "带购物袋", parent: "买牛奶")
    expect(!deleted.contains("带购物袋") && !deleted.contains("布袋"), "delete child takes its subtree")
    expect(deleted.contains("  - [ ] 优惠时段去"), "delete child keeps the sibling")
    expect(deleted.contains("- [ ] 写周报"), "delete child keeps other top-level entries")

    let added = TodoDoc.addChildEntry(doc, parent: "买牛奶", text: "顺便取快递")
    expect(added.contains("  - [ ] 顺便取快递\n- [ ] 写周报"), "add child appends under its parent")
    let nested = TodoDoc.addChildEntry(doc, parent: "带购物袋", text: "两个")
    expect(nested.contains("    - [ ] 两个\n- [ ] 写周报"), "add grandchild under a nested parent")
    expect(
        TodoDoc.addChildEntry(doc, parent: "写周报", text: "先列提纲").contains("- [ ] 写周报\n  - [ ] 先列提纲"),
        "add child to a childless entry"
    )

    do {
        _ = try TodoDoc.toggleEntry(doc, identity: "布袋", parent: "买牛奶", done: true, today: today)
        fail("a grandchild is not a direct child of the root")
    } catch {}
}

// toggleEntry
do {
    let doc = docOf("- [x] 写周报 ✅ 2026-11-18")
    let out = try TodoDoc.toggleEntry(doc, identity: "写周报", done: false, today: today)
    expect(out.contains("- [ ] 写周报\n"), "uncheck text")
    expect(!out.contains("✅"), "uncheck removes stamp")
    let done = try TodoDoc.toggleEntry(out, identity: "写周报", done: true, today: today)
    expect(done.contains("- [x] 写周报 ✅ \(today)"), "check stamps today")
}
do {
    let doc = docOf("- 无勾选的普通项")
    let out = try TodoDoc.toggleEntry(doc, identity: "无勾选的普通项", done: true, today: today)
    expect(out.contains("- [x] 无勾选的普通项 ✅ \(today)"), "plain bullet becomes checkbox")
}
do {
    let doc = "# 2026-11-19\n\n- [ ] 买牛奶\n  - [ ] 优惠时段去\n\n正文"
    let out = try TodoDoc.toggleEntry(doc, identity: "买牛奶", done: true, today: today)
    expect(out.contains("- [x] 买牛奶 ✅ \(today)"), "indent preserved")
    do {
        _ = try TodoDoc.toggleEntry(doc, identity: "不存在的", done: true, today: today)
        fail("unknown identity should throw")
    } catch {}
}

// The fixed template (shared with the Mac app's daily model)
func templated(_ today: [String] = [], _ temp: [String] = [], _ history: [String] = []) -> String {
    var lines = ["# 2026-11-19", "", "# 待办", "", "## 今日待办"]
    if !today.isEmpty { lines.append(contentsOf: today) }
    lines.append(contentsOf: ["", "## 临时待办"])
    if !temp.isEmpty { lines.append(contentsOf: temp) }
    lines.append(contentsOf: ["", "## 历史待办"])
    if !history.isEmpty { lines.append(contentsOf: history) }
    lines.append(contentsOf: ["", "# 足迹", ""])
    return lines.joined(separator: "\n")
}

do {
    expect(TodoDoc.dailyScaffold(day: "2026-11-19") == templated(), "scaffold is the fixed template")
    let doc = templated(["- [ ] 甲"], ["- [ ] 随手记"], ["- [ ] 昨天没做完"])
    let all = doc.components(separatedBy: "\n")
    expect(TodoDoc.parseDailyDoc(all).shell != nil, "template shell")
    expect(TodoDoc.entriesOf(all, section: .today).map(\.identity) == ["甲"], "today list")
    expect(TodoDoc.entriesOf(all, section: .temp).map(\.identity) == ["随手记"], "temp list")
    expect(TodoDoc.entriesOf(all, section: .history).map(\.identity) == ["昨天没做完"], "history list")
    expect(TodoDoc.entriesOf(all).map(\.section) == [.today, .temp, .history], "every section in order")
}
do {
    let doc = "# 2026-11-19\n\n# 1 待办\n\n## 1.1 今日待办\n\n- [ ] 甲\n\n"
        + "## 1.2 临时待办\n\n## 1.3 历史待办\n\n# 2 足迹\n"
    expect(TodoDoc.parseDailyDoc(doc.components(separatedBy: "\n")).shell != nil, "numbered headings")
}

// addEntry: quick capture lands in 临时待办, upgrading an older note in place.
do {
    let legacy = "# 2026-11-19\n\n- [ ] 甲\n\n下午写点别的。"
    let out = TodoDoc.addEntry(legacy, text: "随手记", day: "2026-11-19")
    expect(
        out == "# 2026-11-19\n\n# 待办\n\n## 今日待办\n\n- [ ] 甲\n\n## 临时待办\n- [ ] 随手记\n\n## 历史待办\n\n# 足迹\n\n下午写点别的。",
        "legacy upgrade + temp capture: \(out)"
    )
}
do {
    expect(
        TodoDoc.addEntry("", text: "第一条", day: "2026-11-19") == templated([], ["- [ ] 第一条"]),
        "add on an empty day creates the template"
    )
    expect(
        TodoDoc.addEntry(templated(["- [ ] 甲"], ["- [ ] 随手记"]), text: "新的", day: "2026-11-19")
            == templated(["- [ ] 甲"], ["- [ ] 随手记", "- [ ] 新的"]),
        "add appends to the temp list"
    )
}

// moveEntry
do {
    let doc = docOf("- [ ] 甲", "- [ ] 乙", "- [ ] 丙")
    expect(TodoDoc.moveEntry(doc, identity: "甲", toIndex: 2).contains("- [ ] 乙\n- [ ] 丙\n- [ ] 甲"), "move down")
    expect(TodoDoc.moveEntry(doc, identity: "丙", toIndex: 0).contains("- [ ] 丙\n- [ ] 甲\n- [ ] 乙"), "move up")
    let withChild = docOf("- [ ] 甲\n  - 子项", "- [ ] 乙")
    let moved = TodoDoc.moveEntry(withChild, identity: "甲", toIndex: 1)
    let child = moved.range(of: "子项")
    let first = moved.range(of: "甲")
    expect(child != nil && first != nil, "subtree moves")
    expect(moved.contains("  - 子项"), "subtree text kept")
    expect(TodoDoc.moveEntry(doc, identity: "乙", toIndex: 1) == doc, "same index is a no-op")

    let lists = templated(["- [ ] 甲", "- [ ] 乙"], ["- [ ] 丙"])
    expect(
        TodoDoc.moveEntry(lists, identity: "甲", toIndex: 1, section: .today)
            == templated(["- [ ] 乙", "- [ ] 甲"], ["- [ ] 丙"]),
        "move stays inside its list"
    )
}

// Section-scoped ops
do {
    let doc = templated(["- [ ] 甲"], ["- [ ] 甲"])
    let toggled = try TodoDoc.toggleEntry(doc, identity: "甲", section: .temp, done: true, today: today)
    let all = toggled.components(separatedBy: "\n")
    expect(TodoDoc.entriesOf(all, section: .today).map(\.done) == [false], "today untouched")
    expect(TodoDoc.entriesOf(all, section: .temp).map(\.done) == [true], "temp toggled")

    let moved = templated([], ["- [ ] 甲"])
    let landed = try TodoDoc.toggleEntry(moved, identity: "甲", section: .today, done: true, today: today)
    expect(landed.contains("- [x] 甲 ✅ \(today)"), "a missing section falls back to the other lists")
}

// editEntry
do {
    let doc = docOf("- [x] 写周报 ✅ 2026-11-18")
    let out = try TodoDoc.editEntry(doc, identity: "写周报", newText: "写季度总结")
    expect(out.contains("- [x] 写季度总结 ✅ 2026-11-18"), "edit keeps box and stamp")
}

// deleteEntry
do {
    let doc = docOf("- [ ] 甲", "- [ ] 乙")
    let out = try TodoDoc.deleteEntry(doc, identity: "甲")
    expect(!out.contains("甲"), "delete removes entry")
    expect(out.contains("- [ ] 乙"), "delete keeps other")
    expect(out.contains("下午写点别的。"), "delete keeps prose")
    let twice = try TodoDoc.deleteEntry(out, identity: "乙")
    expect(twice == "# 2026-11-19\n\n下午写点别的。", "collapse to header + prose: \(twice)")
}
do {
    let out = try TodoDoc.deleteEntry("# 2026-11-19\n\n- [ ] 甲\n\n正文", identity: "甲")
    expect(out == "# 2026-11-19\n\n正文", "bare header")
}

// applyOp
do {
    let doc = docOf("- [ ] 甲")
    expect(try TodoDoc.apply(doc, op: .add(text: "新项"), day: today, today: today)
        .contains("## 临时待办\n- [ ] 新项"), "apply add")
    expect(try TodoDoc.apply(doc, op: .toggle(identity: "甲", done: true), day: today, today: today)
        .contains("- [x] 甲 ✅"), "apply toggle")
    expect(try TodoDoc.apply(doc, op: .edit(identity: "甲", newText: "乙"), day: today, today: today)
        .contains("[ ] 乙"), "apply edit")
    expect(try TodoDoc.apply(doc, op: .delete(identity: "甲"), day: today, today: today)
        .contains("甲") == false, "apply delete")
    let two = docOf("- [ ] 甲", "- [ ] 乙")
    expect(try TodoDoc.apply(two, op: .move(identity: "甲", toIndex: 1), day: today, today: today)
        .contains("- [ ] 乙\n- [ ] 甲"), "apply move")
}

// todayStamp
do {
    var components = DateComponents()
    components.year = 2026; components.month = 11; components.day = 19; components.hour = 23; components.minute = 5
    let date = Calendar.current.date(from: components) ?? Date()
    expect(TodoDoc.todayStamp(date) == "2026-11-19", "todayStamp")
    components.month = 1; components.day = 3; components.hour = 1
    let early = Calendar.current.date(from: components) ?? Date()
    expect(TodoDoc.todayStamp(early) == "2026-01-03", "todayStamp padding")
}

print("todo-doc-check: all cases passed")
