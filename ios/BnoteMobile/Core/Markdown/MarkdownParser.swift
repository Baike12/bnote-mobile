import Foundation

/// One block-level Markdown node. Inline formatting stays as source text and
/// is interpreted by the renderer (`InlineMarkdownText`), so the parser is a
/// pure value-returning function that both the app and tests can share.
enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case codeBlock(language: String?, code: String)
    case quote([MarkdownBlock])
    case list([MarkdownListItem])
    case table(MarkdownTable)
    case rule
}

struct MarkdownListItem: Equatable, Sendable {
    enum Marker: Equatable, Sendable {
        case bullet
        case ordered
    }

    let depth: Int
    let marker: Marker
    let ordinal: Int?
    /// Task-list state for `- [ ]` / `- [x]`; nil for ordinary items.
    let checked: Bool?
    let text: String
}

struct MarkdownTable: Equatable, Sendable {
    enum Alignment: Equatable, Sendable {
        case leading
        case center
        case trailing
    }

    let headers: [String]
    let alignments: [Alignment]
    let rows: [[String]]
}

/// A compact GFM-ish Markdown block parser tuned for chat transcripts:
/// headings, paragraphs, fenced code, blockquotes, nested lists and task
/// lists, pipe tables, and thematic breaks. Unclosed fences (mid-stream)
/// render as code instead of leaking backticks.
enum MarkdownParser {
    static func parse(_ source: String) -> [MarkdownBlock] {
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return parseBlocks(lines)
    }

    // MARK: - Blocks

    private static func parseBlocks(_ lines: [String]) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if isBlank(line) {
                index += 1
                continue
            }
            if let fence = fenceOpen(line) {
                let (code, next) = collectFence(lines, from: index + 1, marker: fence.marker, length: fence.length)
                blocks.append(.codeBlock(
                    language: fence.info.isEmpty ? nil : fence.info.split(whereSeparator: \.isWhitespace).first.map(String.init),
                    code: code
                ))
                index = next
                continue
            }
            if let heading = atxHeading(line) {
                blocks.append(.heading(level: heading.level, text: heading.text))
                index += 1
                continue
            }
            if isRule(line) {
                blocks.append(.rule)
                index += 1
                continue
            }
            if quoteContent(line) != nil {
                var inner: [String] = []
                while index < lines.count, let content = quoteContent(lines[index]) {
                    inner.append(content)
                    index += 1
                }
                blocks.append(.quote(parseBlocks(inner)))
                continue
            }
            if let first = listItem(line) {
                let (items, next) = collectList(lines, from: index, first: first)
                blocks.append(.list(items))
                index = next
                continue
            }
            if let table = tableStart(lines, at: index) {
                let (value, next) = collectTable(lines, from: index + 2, headers: table.headers, alignments: table.alignments)
                blocks.append(.table(value))
                index = next
                continue
            }
            if index + 1 < lines.count, let level = setextUnderline(lines[index + 1]) {
                blocks.append(.heading(level: level, text: line.trimmingCharacters(in: .whitespaces)))
                index += 2
                continue
            }
            // Paragraph until a blank line or the start of another block.
            var paragraph: [String] = []
            while index < lines.count, !isBlank(lines[index]) {
                if !paragraph.isEmpty, isBlockStart(lines, at: index) { break }
                paragraph.append(lines[index].trimmingCharacters(in: .whitespaces))
                index += 1
            }
            if !paragraph.isEmpty {
                blocks.append(.paragraph(paragraph.joined(separator: "\n")))
            }
        }
        return blocks
    }

    private static func isBlockStart(_ lines: [String], at index: Int) -> Bool {
        let line = lines[index]
        if fenceOpen(line) != nil { return true }
        if atxHeading(line) != nil { return true }
        if isRule(line) { return true }
        if quoteContent(line) != nil { return true }
        if listItem(line) != nil { return true }
        if tableStart(lines, at: index) != nil { return true }
        if index + 1 < lines.count, setextUnderline(lines[index + 1]) != nil { return true }
        return false
    }

    // MARK: - Fenced code

    private static func fenceOpen(_ line: String) -> (marker: Character, length: Int, info: String)? {
        let (indent, rest) = splitIndent(line)
        guard indent <= 3, let first = rest.first, first == "`" || first == "~" else { return nil }
        let run = rest.prefix { $0 == first }
        guard run.count >= 3 else { return nil }
        let info = rest.dropFirst(run.count).trimmingCharacters(in: .whitespaces)
        if first == "`" && info.contains("`") { return nil }
        return (first, run.count, info)
    }

    private static func fenceClose(_ line: String, marker: Character, length: Int) -> Bool {
        let (indent, rest) = splitIndent(line)
        guard indent <= 3, let first = rest.first, first == marker else { return false }
        let run = rest.prefix { $0 == marker }
        guard run.count >= length else { return false }
        return rest.dropFirst(run.count).allSatisfy { $0 == " " || $0 == "\t" }
    }

    private static func collectFence(
        _ lines: [String],
        from start: Int,
        marker: Character,
        length: Int
    ) -> (code: String, next: Int) {
        var code: [String] = []
        var index = start
        while index < lines.count {
            if fenceClose(lines[index], marker: marker, length: length) {
                return (code.joined(separator: "\n"), index + 1)
            }
            code.append(lines[index])
            index += 1
        }
        return (code.joined(separator: "\n"), index)
    }

    // MARK: - Headings

    private static func atxHeading(_ line: String) -> (level: Int, text: String)? {
        let (indent, rest) = splitIndent(line)
        guard indent <= 3 else { return nil }
        let hashes = rest.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count) else { return nil }
        let after = rest.dropFirst(hashes.count)
        guard after.isEmpty || after.first == " " || after.first == "\t" else { return nil }
        var text = after.trimmingCharacters(in: .whitespaces)
        // Drop an optional closing run of `#` preceded by a space.
        if let last = text.last, last == "#" {
            let trimmedHashes = text.reversed().prefix { $0 == "#" }
            let before = text.dropLast(trimmedHashes.count)
            if before.isEmpty || before.last == " " || before.last == "\t" {
                text = before.trimmingCharacters(in: .whitespaces)
            }
        }
        return (hashes.count, text)
    }

    private static func setextUnderline(_ line: String) -> Int? {
        let (indent, rest) = splitIndent(line)
        guard indent <= 3, let first = rest.first, first == "=" || first == "-" else { return nil }
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 1, trimmed.allSatisfy({ $0 == first }) else { return nil }
        return first == "=" ? 1 : 2
    }

    // MARK: - Rules and quotes

    private static func isRule(_ line: String) -> Bool {
        let (indent, rest) = splitIndent(line)
        guard indent <= 3 else { return false }
        let compact = rest.filter { $0 != " " && $0 != "\t" }
        guard compact.count >= 3, let first = compact.first, first == "*" || first == "-" || first == "_" else {
            return false
        }
        return compact.allSatisfy { $0 == first }
    }

    private static func quoteContent(_ line: String) -> String? {
        let (indent, rest) = splitIndent(line)
        guard indent <= 3, rest.first == ">" else { return nil }
        var content = rest.dropFirst()
        if content.first == " " || content.first == "\t" { content = content.dropFirst() }
        return String(content)
    }

    // MARK: - Lists

    private struct ListMarker {
        let indent: Int
        let marker: MarkdownListItem.Marker
        let ordinal: Int?
        let rest: String
    }

    private static func listItem(_ line: String) -> ListMarker? {
        let indent = leadingSpaces(line)
        let rest = line.dropFirst(indent)
        guard let first = rest.first else { return nil }
        if first == "-" || first == "*" || first == "+" {
            let after = rest.dropFirst()
            if after.isEmpty {
                return ListMarker(indent: indent, marker: .bullet, ordinal: nil, rest: "")
            }
            guard after.first == " " || after.first == "\t" else { return nil }
            return ListMarker(
                indent: indent,
                marker: .bullet,
                ordinal: nil,
                rest: after.trimmingCharacters(in: .whitespaces)
            )
        }
        if first.isNumber {
            let digits = rest.prefix { $0.isNumber }
            guard digits.count <= 9 else { return nil }
            let afterDigits = rest.dropFirst(digits.count)
            guard let delimiter = afterDigits.first, delimiter == "." || delimiter == ")" else { return nil }
            let after = afterDigits.dropFirst()
            if after.isEmpty {
                return ListMarker(indent: indent, marker: .ordered, ordinal: Int(digits), rest: "")
            }
            guard after.first == " " || after.first == "\t" else { return nil }
            return ListMarker(
                indent: indent,
                marker: .ordered,
                ordinal: Int(digits),
                rest: after.trimmingCharacters(in: .whitespaces)
            )
        }
        return nil
    }

    private static func collectList(
        _ lines: [String],
        from start: Int,
        first: ListMarker
    ) -> (items: [MarkdownListItem], next: Int) {
        var items: [MarkdownListItem] = []
        var indentStack: [Int] = []
        var index = start
        let baseIndent = first.indent

        while index < lines.count {
            let line = lines[index]
            if isBlank(line) {
                var lookahead = index + 1
                while lookahead < lines.count, isBlank(lines[lookahead]) { lookahead += 1 }
                // A blank line continues the list only when another item follows.
                if lookahead < lines.count, let next = listItem(lines[lookahead]), next.indent >= baseIndent {
                    index = lookahead
                    continue
                }
                break
            }
            if let marker = listItem(line) {
                while let top = indentStack.last, marker.indent < top { indentStack.removeLast() }
                if indentStack.isEmpty {
                    indentStack.append(marker.indent)
                } else if marker.indent > indentStack[indentStack.count - 1] {
                    indentStack.append(marker.indent)
                }
                var text = marker.rest
                var checked: Bool?
                if marker.marker == .bullet, let task = taskCheckbox(text) {
                    checked = task.checked
                    text = task.text
                }
                items.append(MarkdownListItem(
                    depth: indentStack.count - 1,
                    marker: marker.marker,
                    ordinal: marker.ordinal,
                    checked: checked,
                    text: text
                ))
                index += 1
                continue
            }
            let indent = leadingSpaces(line)
            // Indented or lazy continuation of the previous item.
            if (indent > baseIndent || !isBlockStart(lines, at: index)), let last = items.popLast() {
                let continuation = line.trimmingCharacters(in: .whitespaces)
                items.append(MarkdownListItem(
                    depth: last.depth,
                    marker: last.marker,
                    ordinal: last.ordinal,
                    checked: last.checked,
                    text: last.text.isEmpty ? continuation : last.text + "\n" + continuation
                ))
                index += 1
                continue
            }
            break
        }
        return (items, index)
    }

    private static func taskCheckbox(_ text: String) -> (checked: Bool, text: String)? {
        guard text.count >= 3, text.hasPrefix("[") else { return nil }
        let chars = Array(text)
        guard chars[1] == " " || chars[1] == "x" || chars[1] == "X", chars[2] == "]" else { return nil }
        guard chars.count == 3 || chars[3] == " " || chars[3] == "\t" else { return nil }
        let rest = chars.count <= 4 ? "" : String(chars[4...]).trimmingCharacters(in: .whitespaces)
        return (chars[1] != " ", rest)
    }

    // MARK: - Tables

    private static func tableStart(
        _ lines: [String],
        at index: Int
    ) -> (headers: [String], alignments: [MarkdownTable.Alignment])? {
        guard index + 1 < lines.count,
              let headers = tableCells(lines[index]),
              !headers.isEmpty,
              let delimiter = tableCells(lines[index + 1]),
              delimiter.count == headers.count
        else { return nil }
        var alignments: [MarkdownTable.Alignment] = []
        for cell in delimiter {
            guard let alignment = tableDelimiter(cell) else { return nil }
            alignments.append(alignment)
        }
        return (headers, alignments)
    }

    private static func collectTable(
        _ lines: [String],
        from start: Int,
        headers: [String],
        alignments: [MarkdownTable.Alignment]
    ) -> (table: MarkdownTable, next: Int) {
        var rows: [[String]] = []
        var index = start
        while index < lines.count, !isBlank(lines[index]), let cells = tableCells(lines[index]) {
            var row = Array(cells.prefix(headers.count))
            while row.count < headers.count { row.append("") }
            rows.append(row)
            index += 1
        }
        return (MarkdownTable(headers: headers, alignments: alignments, rows: rows), index)
    }

    private static func tableDelimiter(_ cell: String) -> MarkdownTable.Alignment? {
        let trimmed = cell.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.contains("-") else { return nil }
        guard trimmed.allSatisfy({ $0 == "-" || $0 == ":" }) else { return nil }
        let leading = trimmed.hasPrefix(":")
        let trailing = trimmed.hasSuffix(":")
        if leading && trailing { return .center }
        if trailing { return .trailing }
        return .leading
    }

    private static func tableCells(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        var body = trimmed
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|"), !body.hasSuffix("\\|") { body.removeLast() }
        var cells: [String] = []
        var current = ""
        var escaped = false
        for character in body {
            if escaped {
                if character == "|" { current.append("|") } else {
                    current.append("\\")
                    current.append(character)
                }
                escaped = false
                continue
            }
            if character == "\\" {
                escaped = true
                continue
            }
            if character == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
        }
        if escaped { current.append("\\") }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    // MARK: - Line helpers

    private static func leadingSpaces(_ line: String) -> Int {
        var count = 0
        for character in line {
            if character == " " { count += 1 } else { break }
        }
        return count
    }

    private static func splitIndent(_ line: String) -> (Int, Substring) {
        let indent = leadingSpaces(line)
        return (indent, line.dropFirst(indent))
    }

    private static func isBlank(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).isEmpty
    }
}
