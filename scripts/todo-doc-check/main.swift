// Mirrors `b-todo/web/src/todoDoc.test.ts`; the web page is the spec.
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
    expect(region.headerEnd == 1, "headerEnd")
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

// addEntry
do {
    let doc = docOf("- [ ] 买牛奶")
    expect(TodoDoc.addEntry(doc, text: "取快递", position: .append).contains("- [ ] 买牛奶\n- [ ] 取快递"), "append")
    expect(TodoDoc.addEntry(doc, text: "取快递", position: .prepend).contains("- [ ] 取快递\n- [ ] 买牛奶"), "prepend")
}
do {
    expect(TodoDoc.addEntry("", text: "第一条", position: .append) == "- [ ] 第一条\n", "empty scaffold")
    expect(TodoDoc.addEntry("# 2026-11-19\n", text: "第一条", position: .append) == "# 2026-11-19\n\n- [ ] 第一条\n", "header scaffold")
}
do {
    let doc = "# 2026-11-19\n\n今天想做的事：\n- 记录一下"
    let head = TodoDoc.addEntry(doc, text: "第一条", position: .append)
        .components(separatedBy: "\n").prefix(3).joined(separator: "\n")
    expect(head == "# 2026-11-19\n\n- [ ] 第一条", "insert after header")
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
    expect(try TodoDoc.apply(doc, op: .add(text: "新项"), today: today).contains("- [ ] 新项"), "apply add")
    expect(try TodoDoc.apply(doc, op: .toggle(identity: "甲", done: true), today: today).contains("- [x] 甲 ✅"), "apply toggle")
    expect(try TodoDoc.apply(doc, op: .edit(identity: "甲", newText: "乙"), today: today).contains("[ ] 乙"), "apply edit")
    expect(try TodoDoc.apply(doc, op: .delete(identity: "甲"), today: today).contains("甲") == false, "apply delete")
    let two = docOf("- [ ] 甲", "- [ ] 乙")
    expect(try TodoDoc.apply(two, op: .move(identity: "甲", toIndex: 1), today: today).contains("- [ ] 乙\n- [ ] 甲"), "apply move")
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
