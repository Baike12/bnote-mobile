import Foundation

/// A line-for-line port of `b-todo/web/src/todoDoc.ts` (which is itself a port
/// of bnote's desktop model). The document shape is the interop contract
/// between the phone, the web page and the Mac app, so every rule here —
/// region boundaries, identity text, the done stamp — must stay byte-compatible.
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

    // MARK: - Region

    struct RegionEntry: Sendable, Equatable {
        var start: Int
        var end: Int
    }

    struct Region: Sendable, Equatable {
        /// 1 when the file starts with an H1; 0 otherwise.
        let headerEnd: Int
        let entries: [RegionEntry]
        let lastListLine: Int
    }

    static func parseDailyRegion(_ lines: [String]) -> Region {
        let headerEnd = (!lines.isEmpty && headerRE(lines[0])) ? 1 : 0
        var index = headerEnd
        while index < lines.count && isBlank(lines[index]) { index += 1 }

        var entries: [RegionEntry] = []
        var current: Int?
        var lastListLine = headerEnd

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
        return Region(headerEnd: headerEnd, entries: entries, lastListLine: lastListLine)
    }

    /// One top-level entry as the UI renders it.
    struct Entry: Sendable, Identifiable, Equatable {
        let identity: String
        let done: Bool
        let boxed: Bool
        let text: String
        let children: [String]
        let start: Int
        let end: Int
        var id: String { "\(identity)#\(start)" }
    }

    static func entriesOf(_ lines: [String]) -> [Entry] {
        let region = parseDailyRegion(lines)
        return region.entries.map { entry in
            let root = parseListLine(lines[entry.start - 1])
            let done = root?.box == "x" || root?.box == "X"
            return Entry(
                identity: root.map(todoText) ?? trim(lines[entry.start - 1]),
                done: done,
                boxed: root?.box != nil,
                text: root.map { trim(stripStamp($0.text).base) } ?? trim(lines[entry.start - 1]),
                children: Array(lines[entry.start..<entry.end]),
                start: entry.start,
                end: entry.end
            )
        }
    }

    /// Everything after the todo region (the prose part of the diary).
    static func restOfDoc(_ lines: [String]) -> String {
        let region = parseDailyRegion(lines)
        let rest = Array(lines[region.lastListLine...])
        var first = 0
        while first < rest.count && isBlank(rest[first]) { first += 1 }
        return trimTrailing(rest[first...].joined(separator: "\n"))
    }

    // MARK: - Operations

    /// Ops are identity-addressed so a 409 replay can re-apply them to fresh
    /// content from another device.
    enum Op: Sendable, Equatable {
        case toggle(identity: String, done: Bool)
        case add(text: String)
        case move(identity: String, toIndex: Int)
        case edit(identity: String, newText: String)
        case delete(identity: String)
    }

    static func apply(_ doc: String, op: Op, today: String) throws -> String {
        switch op {
        case .toggle(let identity, let done):
            return try toggleEntry(doc, identity: identity, done: done, today: today)
        case .add(let text):
            return addEntry(doc, text: text, position: .append)
        case .move(let identity, let toIndex):
            return moveEntry(doc, identity: identity, toIndex: toIndex)
        case .edit(let identity, let newText):
            return try editEntry(doc, identity: identity, newText: newText)
        case .delete(let identity):
            return try deleteEntry(doc, identity: identity)
        }
    }

    static func toggleEntry(_ doc: String, identity: String, done: Bool, today: String) throws -> String {
        var lines = doc.components(separatedBy: "\n")
        guard let entry = findEntry(lines, identity: identity) else {
            throw DocError.entryNotFound(identity)
        }
        let index = entry.start - 1
        guard let parsed = parseListLine(lines[index]) else { return doc }

        let stamp = stripStamp(parsed.text)
        let base = trimTrailing(stamp.base)
        let wantBox = done ? "x" : " "
        let head = done ? " ✅ \(today)" : ""
        if parsed.box != nil {
            lines[index] = "\(parsed.indent)\(parsed.marker)\(parsed.gap)[\(wantBox)] \(base)\(head)"
        } else {
            lines[index] = "\(parsed.indent)- [\(wantBox)] \(base)\(head)"
        }
        return lines.joined(separator: "\n")
    }

    enum Position { case append, prepend }

    static func addEntry(_ doc: String, text: String, position: Position) -> String {
        let block = ["- [ ] \(text)"]
        var lines = doc.components(separatedBy: "\n")
        let region = parseDailyRegion(lines)
        if !region.entries.isEmpty {
            let at = position == .append ? region.lastListLine : region.entries[0].start - 1
            lines.insert(contentsOf: block, at: at)
        } else if region.headerEnd >= 1 {
            lines.insert(contentsOf: [""] + block, at: region.headerEnd)
        } else if doc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines = block + [""]
        } else {
            lines.insert(contentsOf: block + [""], at: 0)
        }
        return lines.joined(separator: "\n")
    }

    static func moveEntry(_ doc: String, identity: String, toIndex: Int) -> String {
        var lines = doc.components(separatedBy: "\n")
        let region = parseDailyRegion(lines)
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
        let after = parseDailyRegion(lines)
        let at = toIndex < after.entries.count ? after.entries[toIndex].start - 1 : after.lastListLine
        lines.insert(contentsOf: block, at: at)
        return lines.joined(separator: "\n")
    }

    static func editEntry(_ doc: String, identity: String, newText: String) throws -> String {
        var lines = doc.components(separatedBy: "\n")
        guard let entry = findEntry(lines, identity: identity) else {
            throw DocError.entryNotFound(identity)
        }
        let index = entry.start - 1
        guard let parsed = parseListLine(lines[index]) else { return doc }
        let stamp = stripStamp(parsed.text)
        let keptStamp = stamp.stamp.map { $0 } ?? ""
        let box = parsed.box.map(String.init) ?? " "
        lines[index] = "\(parsed.indent)\(parsed.marker)\(parsed.gap)[\(box)] \(trim(newText))\(keptStamp)"
        return lines.joined(separator: "\n")
    }

    static func deleteEntry(_ doc: String, identity: String) throws -> String {
        var lines = doc.components(separatedBy: "\n")
        guard let entry = findEntry(lines, identity: identity) else {
            throw DocError.entryNotFound(identity)
        }
        let from = entry.start - 1
        var count = entry.end - entry.start + 1
        let afterIndex = from + count
        if afterIndex < lines.count, isBlank(lines[afterIndex]) { count += 1 }
        lines.removeSubrange(from..<(from + count))

        // Nothing left in the region and a blank line now trails the header:
        // drop the blank so the file is `# title\nprose`, not `# title\n\nprose`.
        let region = parseDailyRegion(lines)
        if region.entries.isEmpty, region.headerEnd >= 1, region.headerEnd < lines.count {
            var allBlank = true
            for index in region.headerEnd..<lines.count where !isBlank(lines[index]) {
                allBlank = false
                break
            }
            if allBlank { lines.removeSubrange(region.headerEnd..<lines.count) }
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

    private static func headerRE(_ line: String) -> Bool {
        line.hasPrefix("# ")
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

    private static func findEntry(_ lines: [String], identity: String) -> RegionEntry? {
        let region = parseDailyRegion(lines)
        for entry in region.entries {
            guard let root = parseListLine(lines[entry.start - 1]) else { continue }
            if todoText(root) == identity { return entry }
        }
        return nil
    }
}
