import Foundation

/// The daily document model, byte-compatible with the Mac app's
/// `src/daily/model.ts`. A day is a fixed document: a `# date` title, a
/// `# 待办` block with its three `##` lists (今日待办 / 临时待办 / 历史待办),
/// and a closing `# 足迹`.
///
/// The provenance rule is the same on every client: 今日待办 holds what was
/// deliberately sent from a note or a project card, 临时待办 the quick
/// captures (this app's add bar), 历史待办 what rolled over unfinished from the
/// previous day. A note written before the template (title plus one list)
/// still parses - its head list is 今日待办 - and the first add installs the
/// template around the existing content without moving anything.
enum TodoDoc {
    enum DocError: Error, CustomStringConvertible {
        case entryNotFound(String)
        var description: String {
            switch self {
            case .entryNotFound(let identity): return "todoDoc: entry not found: \(identity)"
            }
        }
    }

    // MARK: - Line model

    struct ListLine: Sendable, Equatable {
        let indent: String
        let marker: String
        let gap: String
        /// nil = plain bullet, " " or "x"/"X" = checkbox state.
        let box: Character?
        let text: String
    }

    static func parseListLine(_ line: String) -> ListLine? {
        guard let regex = listLineRE,
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line))
        else { return nil }
        guard let indent = group(match, 1, in: line),
              let marker = group(match, 2, in: line),
              let gap = group(match, 3, in: line),
              let content = group(match, 4, in: line)
        else { return nil }

        var box: Character?
        var text = content
        if let boxRegex = boxRE,
           let boxMatch = boxRegex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
           let boxText = group(boxMatch, 1, in: content),
           let character = boxText.first,
           let range = Range(boxMatch.range, in: content)
        {
            box = character
            text = String(content[range.upperBound...])
        }
        return ListLine(indent: indent, marker: marker, gap: gap, box: box, text: text)
    }

    /// Identity text: done stamp stripped, both ends trimmed.
    static func todoText(_ line: ListLine) -> String {
        trim(stripStamp(line.text).base)
    }

    // MARK: - The fixed template

    /// The three todo lists of a daily note, in document order.
    enum Section: String, Sendable, CaseIterable, Codable {
        case today, temp, history

        /// The `##` heading that owns the list (document content, not UI copy).
        var heading: String {
            switch self {
            case .today: return "今日待办"
            case .temp: return "临时待办"
            case .history: return "历史待办"
            }
        }
    }

    private enum ShellKey { case day, today, temp, history, footprint }

    private struct ShellPart {
        let key: ShellKey
        let level: Int
        let title: String
    }

    /// Every heading of the fixed template, in document order - the one
    /// definition the parser, the upgrade and the writers all read.
    private static let shellParts: [ShellPart] = [
        ShellPart(key: .day, level: 1, title: "待办"),
        ShellPart(key: .today, level: 2, title: "今日待办"),
        ShellPart(key: .temp, level: 2, title: "临时待办"),
        ShellPart(key: .history, level: 2, title: "历史待办"),
        ShellPart(key: .footprint, level: 1, title: "足迹"),
    ]

    /// Heading lines (1-based) of the complete template.
    struct Shell: Sendable, Equatable {
        let day: Int
        let today: Int
        let temp: Int
        let history: Int
        let footprint: Int
    }

    /// A day document split into its todo lists.
    struct DailyDoc: Sendable, Equatable {
        /// The five headings when the whole template is in place; nil for a
        /// note written before it.
        let shell: Shell?
        /// The three lists; on a legacy note the head list is `today` and the
        /// other two are empty.
        let regions: [Section: Region]

        func region(_ section: Section) -> Region {
            regions[section] ?? TodoDoc.emptyRegion
        }
    }

    // MARK: - Region

    struct RegionEntry: Sendable, Equatable {
        var start: Int
        var end: Int
    }

    struct Region: Sendable, Equatable {
        /// Line the region hangs from (1-based): a section heading, or the title
        /// of a note written before the template; 0 when there is neither.
        let anchor: Int
        let entries: [RegionEntry]
        /// Last list line of the region; equals the anchor when it is empty.
        let lastListLine: Int
    }

    private static let emptyRegion = Region(anchor: 0, entries: [], lastListLine: 0)

    /// The list hanging from `anchor`: blank lines, then a run of list lines
    /// where a top-level entry starts at indent 0 and deeper lines belong to the
    /// current entry. The first non-blank non-list line (the next heading) ends
    /// it.
    private static func listRegionAfter(_ lines: [String], anchor: Int) -> Region {
        var index = anchor
        while index < lines.count && isBlank(lines[index]) { index += 1 }

        var entries: [RegionEntry] = []
        var current: Int?
        var lastListLine = anchor

        while index < lines.count {
            let text = lines[index]
            if isBlank(text) {
                if index + 1 < lines.count, parseListLine(lines[index + 1]) != nil {
                    index += 1
                    continue
                }
                break
            }
            guard let parsed = parseListLine(text) else { break }
            if parsed.indent.isEmpty {
                current = entries.count
                entries.append(RegionEntry(start: index + 1, end: index + 1))
            } else if let current {
                entries[current].end = index + 1
            } else {
                break
            }
            lastListLine = index + 1
            index += 1
        }
        return Region(anchor: anchor, entries: entries, lastListLine: lastListLine)
    }

    /// The list at the head of a note without the template (title plus list);
    /// 今日待办 of a template-less file.
    static func parseDailyRegion(_ lines: [String]) -> Region {
        listRegionAfter(lines, anchor: legacyAnchor(lines))
    }

    /// Parses a day document into the fixed template's pieces. A note written
    /// before the template parses with its head list as 今日待办.
    static func parseDailyDoc(_ lines: [String]) -> DailyDoc {
        let found = locate(lines)
        guard let day = found[.day], let today = found[.today], let temp = found[.temp],
              let history = found[.history], let footprint = found[.footprint]
        else {
            return DailyDoc(shell: nil, regions: [
                .today: parseDailyRegion(lines),
                .temp: emptyRegion,
                .history: emptyRegion,
            ])
        }
        return DailyDoc(
            shell: Shell(day: day, today: today, temp: temp, history: history, footprint: footprint),
            regions: [
                .today: listRegionAfter(lines, anchor: today),
                .temp: listRegionAfter(lines, anchor: temp),
                .history: listRegionAfter(lines, anchor: history),
            ]
        )
    }

    /// Initial content of a new daily note: the fixed template, empty. Byte-identical
    /// to the Mac app's `dailyScaffold`.
    static func dailyScaffold(day: String) -> String {
        var lines = ["# " + day]
        for part in shellParts {
            lines.append("")
            lines.append(String(repeating: "#", count: part.level) + " " + part.title)
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// Installs the fixed template around the existing content of a note
    /// written before it. Nothing is moved or deleted: the legacy head list ends
    /// up under 今日待办 (the missing headings are inserted above it) and every
    /// later heading is appended after the previous section's list. Mirrors the
    /// Mac app's `dailyShellChanges`, so both writers emit the same bytes.
    static func upgradedDoc(_ doc: String, day: String) -> String {
        if trim(doc).isEmpty { return dailyScaffold(day: day) }
        var lines = doc.components(separatedBy: "\n")
        let found = locate(lines)
        if shellParts.allSatisfy({ found[$0.key] != nil }) { return doc }

        let title = legacyAnchor(lines)
        // A note without `## 今日待办` means "the list under the title is
        // 今日待办", so the sections after it belong below that list - not
        // wedged between the title and the placeholder headings.
        let legacyEnd = found[.today] == nil ? parseDailyRegion(lines).lastListLine : 0
        var segments: [(after: Int, lines: [String])] = []
        var anchorAt = title
        var pending: [String] = []

        func flush() {
            guard !pending.isEmpty else { return }
            var block: [String] = []
            // Inserting after a line starts with "\n\n" on the Mac side: one
            // newline ends that line, the other produces the separator blank.
            if anchorAt >= 1 { block.append("") }
            for (index, heading) in pending.enumerated() {
                if index > 0 { block.append("") }
                block.append(heading)
            }
            segments.append((anchorAt, block))
            pending = []
        }

        for part in shellParts {
            if let line = found[part.key] {
                flush()
                anchorAt = part.level == 2 ? listRegionAfter(lines, anchor: line).lastListLine : line
                continue
            }
            if part.key == .temp, !pending.isEmpty, legacyEnd > title {
                flush()
                anchorAt = legacyEnd
            }
            pending.append(String(repeating: "#", count: part.level) + " " + part.title)
        }
        flush()

        for segment in segments.sorted(by: { $0.after > $1.after }) {
            lines.insert(contentsOf: segment.lines, at: min(segment.after, lines.count))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Entries

    /// One list item as the UI renders it. A top-level entry (`parentIdentity`
    /// nil) owns every deeper list line in its block as `children`; children own
    /// their own children the same way, so nesting is unbounded.
    struct Entry: Sendable, Identifiable, Equatable {
        let identity: String
        let done: Bool
        let boxed: Bool
        let text: String
        let children: [Entry]
        /// Identity of the owning item; nil for a top-level entry. Ops carry it
        /// so a child is found under the right parent when the document was
        /// changed by another device.
        let parentIdentity: String?
        /// The template list the item belongs to.
        let section: Section
        let start: Int
        let end: Int
        var id: String { "\(start)-\(identity)" }
    }

    /// Top-level entries of one section; all three in document order when
    /// `section` is nil.
    static func entriesOf(_ lines: [String], section: Section? = nil) -> [Entry] {
        let daily = parseDailyDoc(lines)
        var result: [Entry] = []
        for key in section.map({ [$0] }) ?? Section.allCases {
            result.append(contentsOf: entries(lines, region: daily.region(key), section: key))
        }
        return result
    }

    private static func entries(_ lines: [String], region: Region, section: Section) -> [Entry] {
        region.entries.compactMap { entry in
            guard let root = parseListLine(lines[entry.start - 1]) else { return nil }
            let identity = todoText(root)
            let children = items(
                lines,
                from: entry.start,
                to: entry.end - 1,
                parentIndent: indentWidth(root.indent),
                parentIdentity: identity,
                section: section
            )
            return makeEntry(
                root,
                children: children,
                parentIdentity: nil,
                section: section,
                start: entry.start,
                end: entry.end
            )
        }
    }

    /// Everything after the last todo list (the prose below the template).
    static func restOfDoc(_ lines: [String]) -> String {
        let after = max(parseDailyDoc(lines).region(.history).lastListLine, parseDailyRegion(lines).lastListLine)
        let rest = Array(lines[after...])
        var first = 0
        while first < rest.count && isBlank(rest[first]) { first += 1 }
        return trimTrailing(rest[first...].joined(separator: "\n"))
    }

    // MARK: - Operations

    /// Ops are identity-addressed so a 409 replay can re-apply them to fresh
    /// content from another device. `parent` narrows a target to the subtree of
    /// one owning item; `section` scopes it to one list (a missing match falls
    /// back to the other two, so a replay still lands after a move elsewhere).
    /// Both are nil for a top-level entry of an unspecified list.
    enum Op: Sendable, Equatable {
        case toggle(identity: String, done: Bool, parent: String? = nil, section: Section? = nil)
        case add(text: String)
        case addChild(parent: String, text: String, section: Section? = nil)
        case move(identity: String, toIndex: Int, section: Section? = nil)
        case edit(identity: String, newText: String, parent: String? = nil, section: Section? = nil)
        case delete(identity: String, parent: String? = nil, section: Section? = nil)
    }

    /// `day` is the day document's date (used only when an add creates the
    /// template); `today` is the date a completion stamp records.
    static func apply(_ doc: String, op: Op, day: String, today: String) throws -> String {
        switch op {
        case .toggle(let identity, let done, let parent, let section):
            return try toggleEntry(
                doc,
                identity: identity,
                parent: parent,
                section: section,
                done: done,
                today: today
            )
        case .add(let text):
            return addEntry(doc, text: text, day: day)
        case .addChild(let parent, let text, let section):
            return addChildEntry(doc, parent: parent, text: text, section: section)
        case .move(let identity, let toIndex, let section):
            return moveEntry(doc, identity: identity, toIndex: toIndex, section: section)
        case .edit(let identity, let newText, let parent, let section):
            return try editEntry(
                doc,
                identity: identity,
                parent: parent,
                section: section,
                newText: newText
            )
        case .delete(let identity, let parent, let section):
            return try deleteEntry(doc, identity: identity, parent: parent, section: section)
        }
    }

    static func toggleEntry(
        _ doc: String,
        identity: String,
        parent: String? = nil,
        section: Section? = nil,
        done: Bool,
        today: String
    ) throws -> String {
        var lines = doc.components(separatedBy: "\n")
        guard let target = findTarget(lines, identity: identity, parent: parent, section: section) else {
            throw DocError.entryNotFound(identity)
        }
        let parsed = target.parsed

        let stamp = stripStamp(parsed.text)
        let base = trimTrailing(stamp.base)
        let wantBox = done ? "x" : " "
        let head = done ? " ✅ \(today)" : ""
        if parsed.box != nil {
            lines[target.index] = "\(parsed.indent)\(parsed.marker)\(parsed.gap)[\(wantBox)] \(base)\(head)"
        } else {
            lines[target.index] = "\(parsed.indent)- [\(wantBox)] \(base)\(head)"
        }
        return lines.joined(separator: "\n")
    }

    /// Appends one todo to 临时待办, the quick-capture list. The fixed template
    /// is installed first when the note predates it, so an old note and an
    /// empty day both end up as the canonical document; the entry sits directly
    /// below the section heading, with no blank line.
    static func addEntry(_ doc: String, text: String, day: String) -> String {
        let base = upgradedDoc(doc, day: day)
        var lines = base.components(separatedBy: "\n")
        let region = parseDailyDoc(lines).region(.temp)
        let block = "- [ ] \(text)"
        if region.entries.isEmpty {
            guard region.anchor >= 1 else { return base }
            lines.insert(block, at: region.anchor)
        } else {
            lines.insert(block, at: region.lastListLine)
        }
        return lines.joined(separator: "\n")
    }

    /// Appends a checkbox line under `parent`, reusing the indent of the
    /// parent's existing children (two spaces when it has none).
    static func addChildEntry(
        _ doc: String,
        parent: String,
        text: String,
        section: Section? = nil
    ) -> String {
        var lines = doc.components(separatedBy: "\n")
        guard let target = findTarget(lines, identity: parent, parent: nil, section: section) else {
            return doc
        }

        var end = target.index
        var probe = target.index + 1
        while probe < lines.count {
            if isBlank(lines[probe]) { break }
            guard let parsed = parseListLine(lines[probe]),
                  indentWidth(parsed.indent) > target.indent
            else { break }
            end = probe
            probe += 1
        }

        let childIndent: String
        if end > target.index,
           let first = parseListLine(lines[target.index + 1])
        {
            childIndent = first.indent
        } else {
            childIndent = target.parsed.indent + "  "
        }
        lines.insert("\(childIndent)- [ ] \(text)", at: end + 1)
        return lines.joined(separator: "\n")
    }

    /// Reorders one entry inside its own list (lists never trade entries).
    static func moveEntry(
        _ doc: String,
        identity: String,
        toIndex: Int,
        section: Section? = nil
    ) -> String {
        var lines = doc.components(separatedBy: "\n")
        let daily = parseDailyDoc(lines)
        let resolved = section ?? Section.allCases.first { key in
            daily.region(key).entries.contains { entry in
                guard let root = parseListLine(lines[entry.start - 1]) else { return false }
                return todoText(root) == identity
            }
        }
        guard let key = resolved else { return doc }
        let region = daily.region(key)
        let from = region.entries.firstIndex { entry in
            guard let root = parseListLine(lines[entry.start - 1]) else { return false }
            return todoText(root) == identity
        }
        guard let from, toIndex >= 0, toIndex < region.entries.count, from != toIndex else {
            return doc
        }
        let entry = region.entries[from]
        let block = Array(lines[(entry.start - 1)...(entry.end - 1)])
        lines.removeSubrange((entry.start - 1)...(entry.end - 1))

        // A single blank separator that followed the block goes with it.
        let afterIndex = entry.start - 1
        if afterIndex < lines.count, isBlank(lines[afterIndex]), afterIndex + 1 <= region.lastListLine {
            lines.remove(at: afterIndex)
        }

        // Indices are computed after removal, so no from/to adjustment is needed.
        let after = parseDailyDoc(lines).region(key)
        let at = toIndex < after.entries.count ? after.entries[toIndex].start - 1 : after.lastListLine
        lines.insert(contentsOf: block, at: at)
        return lines.joined(separator: "\n")
    }

    static func editEntry(
        _ doc: String,
        identity: String,
        parent: String? = nil,
        section: Section? = nil,
        newText: String
    ) throws -> String {
        var lines = doc.components(separatedBy: "\n")
        guard let target = findTarget(lines, identity: identity, parent: parent, section: section) else {
            throw DocError.entryNotFound(identity)
        }
        let parsed = target.parsed
        let stamp = stripStamp(parsed.text)
        let keptStamp = stamp.stamp.map { $0 } ?? ""
        let box = parsed.box.map(String.init) ?? " "
        lines[target.index] = "\(parsed.indent)\(parsed.marker)\(parsed.gap)[\(box)] \(trim(newText))\(keptStamp)"
        return lines.joined(separator: "\n")
    }

    static func deleteEntry(
        _ doc: String,
        identity: String,
        parent: String? = nil,
        section: Section? = nil
    ) throws -> String {
        var lines = doc.components(separatedBy: "\n")
        guard let target = findTarget(lines, identity: identity, parent: parent, section: section) else {
            throw DocError.entryNotFound(identity)
        }

        let from = target.index
        let isRoot = from == target.root.start - 1
        var count: Int
        if isRoot {
            // A top-level entry takes its whole block with it.
            count = target.root.end - target.root.start + 1
        } else {
            // A nested item takes only its own subtree; siblings stay.
            var end = from
            var probe = from + 1
            let blockEnd = target.root.end - 1
            while probe <= blockEnd {
                if isBlank(lines[probe]) {
                    probe += 1
                    continue
                }
                guard let parsed = parseListLine(lines[probe]),
                      indentWidth(parsed.indent) > target.indent
                else { break }
                end = probe
                probe += 1
            }
            count = end - from + 1
        }
        // In the fixed template the blank after a section's last entry separates
        // it from the next heading; deleting that entry keeps the blank. A
        // legacy note's head list has no such separator, so its blank goes too.
        let keepsSeparator =
            parseDailyDoc(lines).shell != nil && target.root.end == target.lastListLine
        let afterIndex = from + count
        if isRoot, !keepsSeparator, afterIndex < lines.count, isBlank(lines[afterIndex]) {
            // A single blank separator that followed the block goes with it.
            count += 1
        }
        lines.removeSubrange(from..<(from + count))

        // A legacy note with its list gone collapses to `# title\nprose`; the
        // template keeps its headings, so this never runs on a fixed document.
        if parseDailyDoc(lines).shell == nil {
            let region = parseDailyRegion(lines)
            if region.entries.isEmpty, region.anchor >= 1, region.anchor < lines.count {
                var allBlank = true
                for index in region.anchor..<lines.count where !isBlank(lines[index]) {
                    allBlank = false
                    break
                }
                if allBlank { lines.removeSubrange(region.anchor..<lines.count) }
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Today as `YYYY-MM-DD` in the device's local clock (mirrors bnote's
    /// `todayStamp`; the calendar is local, not UTC).
    static func todayStamp(_ date: Date = Date()) -> String {
        let calendar = Calendar.current
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            parts.year ?? 0,
            parts.month ?? 0,
            parts.day ?? 0
        )
    }

    /// The date a day document is keyed by. `noon` keeps DST transitions from
    /// moving the civil date (the same rule the web page uses).
    static func dayKey(_ date: Date = Date()) -> String {
        let calendar = Calendar.current
        var parts = calendar.dateComponents([.year, .month, .day], from: date)
        parts.hour = 12
        let noon = calendar.date(from: parts) ?? date
        return todayStamp(noon)
    }

    // MARK: - Internals

    private static let listLineRE = try? NSRegularExpression(pattern: #"^([ \t]*)([-*+]|\d+[.)])([ \t]+)(.*)$"#)
    private static let boxRE = try? NSRegularExpression(pattern: #"^\[([ xX])\][ \t]?"#)
    private static let stampRE = try? NSRegularExpression(pattern: #"(\s*✅\s*\d{4}-\d{2}-\d{2})\s*$"#)
    private static let headingRE = try? NSRegularExpression(pattern: #"^(#{1,6})[ \t]+(.*)$"#)
    /// A heading numbering prefix (`1.1 `), stripped so the lookup survives
    /// heading auto-numbering on the Mac.
    private static let numberingRE = try? NSRegularExpression(pattern: #"^\d+(\.\d+)*[ \t]+"#)

    private static func headerRE(_ line: String) -> Bool {
        line.hasPrefix("# ")
    }

    /// Level and title of an ATX heading; a numbering prefix is stripped.
    private static func heading(_ line: String) -> (level: Int, title: String)? {
        guard let regex = headingRE,
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let hashes = group(match, 1, in: line),
              let rest = group(match, 2, in: line)
        else { return nil }
        var title = rest
        if let numbering = numberingRE,
           let numbered = numbering.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
           let range = Range(numbered.range, in: title)
        {
            title = String(title[range.upperBound...])
        }
        return (hashes.count, trim(title))
    }

    /// Line (1-based) of every template heading the document carries.
    private static func locate(_ lines: [String]) -> [ShellKey: Int] {
        var found: [ShellKey: Int] = [:]
        for (index, line) in lines.enumerated() {
            guard let h = heading(line) else { continue }
            for part in shellParts where found[part.key] == nil && h.level == part.level && h.title == part.title {
                found[part.key] = index + 1
            }
        }
        return found
    }

    private static func legacyAnchor(_ lines: [String]) -> Int {
        (!lines.isEmpty && headerRE(lines[0])) ? 1 : 0
    }

    private static func isBlank(_ line: String) -> Bool {
        line.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" }
    }

    private static func trim(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func trimTrailing(_ text: String) -> String {
        var end = text.endIndex
        while end > text.startIndex {
            let previous = text.index(before: end)
            let character = text[previous]
            guard character == " " || character == "\t" || character == "\r" || character == "\n" else { break }
            end = previous
        }
        return String(text[..<end])
    }

    private static func group(_ match: NSTextCheckingResult, _ index: Int, in text: String) -> String? {
        guard index < match.numberOfRanges else { return nil }
        let range = match.range(at: index)
        guard range.location != NSNotFound, let swiftRange = Range(range, in: text) else { return nil }
        return String(text[swiftRange])
    }

    /// Splits a list line's text into the part before the completion stamp and
    /// the stamp itself (including the whitespace the stamp regex captures).
    private static func stripStamp(_ text: String) -> (base: String, stamp: String?) {
        guard let regex = stampRE,
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let swiftRange = Range(match.range, in: text)
        else { return (text, nil) }
        return (String(text[..<swiftRange.lowerBound]), String(text[swiftRange]))
    }

    /// A resolved operation target: the list line, its indentation and the
    /// top-level block it lives in.
    private struct Target {
        let index: Int
        let parsed: ListLine
        let indent: Int
        let root: RegionEntry
        /// Last list line of the section the target lives in.
        let lastListLine: Int
    }

    /// Finds the item an op addresses. Top-level entries win when `parent` is
    /// nil; with a `parent`, the line must sit below an item of that identity.
    /// A scoped search that misses falls back to every list: another device may
    /// have moved the item between 今日待办 / 临时待办 / 历史待办.
    private static func findTarget(
        _ lines: [String],
        identity: String,
        parent: String?,
        section: Section?
    ) -> Target? {
        let daily = parseDailyDoc(lines)
        if let section,
           let found = search(daily.region(section), lines, identity: identity, parent: parent)
        {
            return found
        }
        for key in Section.allCases {
            if let found = search(daily.region(key), lines, identity: identity, parent: parent) {
                return found
            }
        }
        return nil
    }

    private static func search(
        _ region: Region,
        _ lines: [String],
        identity: String,
        parent: String?
    ) -> Target? {
        var nested: Target?
        for root in region.entries {
            for index in (root.start - 1)..<root.end {
                guard let parsed = parseListLine(lines[index]), todoText(parsed) == identity else {
                    continue
                }
                let target = Target(
                    index: index,
                    parsed: parsed,
                    indent: indentWidth(parsed.indent),
                    root: root,
                    lastListLine: region.lastListLine
                )
                if index == root.start - 1 {
                    if parent == nil { return target }
                    continue
                }
                if let parent {
                    if parentIdentity(lines, index: index, rootStart: root.start - 1) == parent {
                        return target
                    }
                } else if nested == nil {
                    nested = target
                }
            }
        }
        return nested
    }

    /// Identity of the line's immediate owner, nil when it has none. The walk
    /// stops at the start of the containing block so it never reaches an
    /// earlier entry.
    private static func parentIdentity(_ lines: [String], index: Int, rootStart: Int) -> String? {
        guard let start = parseListLine(lines[index]) else { return nil }
        let depth = indentWidth(start.indent)
        var probe = index - 1
        while probe >= rootStart {
            guard let parsed = parseListLine(lines[probe]) else {
                probe -= 1
                continue
            }
            let indent = indentWidth(parsed.indent)
            if indent < depth { return todoText(parsed) }
            probe -= 1
        }
        return nil
    }

    /// Indent as columns; a tab counts as four so mixed indentation still
    /// orders parent before child.
    private static func indentWidth(_ indent: String) -> Int {
        indent.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
    }

    private static func makeEntry(
        _ parsed: ListLine,
        children: [Entry],
        parentIdentity: String?,
        section: Section,
        start: Int,
        end: Int
    ) -> Entry {
        let text = trim(stripStamp(parsed.text).base)
        return Entry(
            identity: text,
            done: parsed.box == "x" || parsed.box == "X",
            boxed: parsed.box != nil,
            text: text,
            children: children,
            parentIdentity: parentIdentity,
            section: section,
            start: start,
            end: end
        )
    }

    /// Sibling items with a deeper indent than `parentIndent` in `from...to`,
    /// recursively owning the lines below each of them.
    private static func items(
        _ lines: [String],
        from: Int,
        to: Int,
        parentIndent: Int,
        parentIdentity: String?,
        section: Section
    ) -> [Entry] {
        var result: [Entry] = []
        var index = from
        while index <= to {
            if isBlank(lines[index]) {
                index += 1
                continue
            }
            guard let parsed = parseListLine(lines[index]) else { break }
            let indent = indentWidth(parsed.indent)
            if indent <= parentIndent { break }

            var last = index
            var probe = index + 1
            while probe <= to {
                if isBlank(lines[probe]) {
                    probe += 1
                    continue
                }
                guard let next = parseListLine(lines[probe]) else { break }
                if indentWidth(next.indent) <= indent { break }
                last = probe
                probe += 1
            }

            let children = self.items(
                lines,
                from: index + 1,
                to: last,
                parentIndent: indent,
                parentIdentity: todoText(parsed),
                section: section
            )
            result.append(makeEntry(
                parsed,
                children: children,
                parentIdentity: parentIdentity,
                section: section,
                start: index + 1,
                end: last + 1
            ))
            index = last + 1
        }
        return result
    }
}
