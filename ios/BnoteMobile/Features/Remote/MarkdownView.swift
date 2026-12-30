import SwiftUI

/// Parsed-block cache keyed by a stable row id, so re-rendering the
/// transcript (and streaming the next token) only re-parses the row whose
/// text actually changed. When the text only grew (streaming appends), the
/// completed blocks keep their parsed values and only the last top-level
/// block is reparsed.
@MainActor
final class MarkdownDocumentCache {
    static let shared = MarkdownDocumentCache()

    private struct Entry {
        let source: String
        let blocks: [MarkdownBlock]
        /// UTF-8 byte offset in `source` where the last top-level block starts.
        let tailOffset: Int
        /// CRLF sources are rare; they skip the incremental path so the byte
        /// offsets stay aligned with the normalized text.
        let hasCR: Bool
    }

    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private let limit = 256

    func blocks(for id: String, text: String) -> [MarkdownBlock] {
        if let entry = entries[id] {
            if entry.source == text { return entry.blocks }
            if let updated = incrementallyUpdated(entry, to: text) {
                entries[id] = updated
                return updated.blocks
            }
        }
        let document = MarkdownParser.parseDocument(text)
        let entry = Entry(
            source: text,
            blocks: document.blocks,
            tailOffset: document.blockOffsets.last ?? 0,
            hasCR: text.contains("\r")
        )
        if entries[id] == nil {
            order.append(id)
        }
        entries[id] = entry
        while order.count > limit {
            let evicted = order.removeFirst()
            entries[evicted] = nil
        }
        return entry.blocks
    }

    private func incrementallyUpdated(_ previous: Entry, to text: String) -> Entry? {
        guard !previous.blocks.isEmpty, !previous.hasCR else { return nil }
        guard text.utf8.count >= previous.source.utf8.count,
              text.utf8.starts(with: previous.source.utf8)
        else { return nil }
        let start = text.utf8.index(text.utf8.startIndex, offsetBy: previous.tailOffset)
        let tail = String(text[start...])
        // `previous` had no CR, so a CR can only have arrived with the append.
        guard !tail.contains("\r") else { return nil }
        let parsed = MarkdownParser.parseDocument(tail)
        var blocks = Array(previous.blocks.dropLast())
        blocks.append(contentsOf: parsed.blocks)
        let tailOffset: Int
        if let last = parsed.blockOffsets.last {
            tailOffset = previous.tailOffset + last
        } else {
            tailOffset = previous.tailOffset
        }
        return Entry(source: text, blocks: blocks, tailOffset: tailOffset, hasCR: false)
    }

    func removeAll() {
        entries.removeAll()
        order.removeAll()
    }
}

/// Renders assistant Markdown: headings, paragraphs with inline formatting,
/// fenced code blocks, blockquotes, nested lists and task lists, pipe tables,
/// and thematic breaks. Structured blocks are native SwiftUI views so code
/// stays monospaced and selectable and tables align in columns.
struct MarkdownView: View {
    enum Style {
        case body
        case footnote
    }

    let text: String
    var style: Style = .body
    var cacheKey: String? = nil

    var body: some View {
        let blocks = cacheKey.map {
            MarkdownDocumentCache.shared.blocks(for: $0, text: text)
        } ?? MarkdownParser.parse(text)
        VStack(alignment: .leading, spacing: style == .footnote ? 6 : 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block, compact: style == .footnote)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Inline Markdown (bold, italic, strikethrough, inline code, links) built
/// from Foundation's inline parser and restyled for SwiftUI's Text.
///
/// Plain prose (no inline syntax characters) skips the parser entirely: most
/// streamed paragraphs are plain text, and Foundation's inline parser costs
/// ~30× more than a plain `Text`. Parsed runs are cached by source so blocks
/// scrolled back into view reuse their attributed text.
struct InlineMarkdownText: View {
    let source: String
    var textStyle: Font.TextStyle = .body
    var weight: Font.Weight? = nil

    var body: some View {
        if Self.hasInlineMarkup(source) {
            Text(InlineMarkdownCache.shared.attributed(source, textStyle: textStyle, weight: weight))
        } else {
            Text(source)
                .font(.system(textStyle, weight: weight))
        }
    }

    /// Characters that can start inline Markdown syntax. Without any of them
    /// Foundation's inline parser would return the source unchanged.
    nonisolated static func hasInlineMarkup(_ source: String) -> Bool {
        for scalar in source.unicodeScalars {
            switch scalar {
            case "*", "_", "`", "~", "[", "]", "<", ">", "\\", "&":
                return true
            default:
                continue
            }
        }
        return false
    }

    static func buildAttributed(
        _ source: String,
        textStyle: Font.TextStyle,
        weight: Font.Weight?
    ) -> AttributedString {
        var attributed = (try? AttributedString(
            markdown: source,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        )) ?? AttributedString(source)

        for run in attributed.runs {
            let intent = run.inlinePresentationIntent
            let isCode = intent?.contains(.code) ?? false
            let isStrong = intent?.contains(.stronglyEmphasized) ?? false
            let isEmphasis = intent?.contains(.emphasized) ?? false
            let isStrike = intent?.contains(.strikethrough) ?? false
            let isLink = run.link != nil

            var font: Font
            if isCode {
                font = .system(textStyle, design: .monospaced, weight: isStrong ? .bold : weight)
            } else {
                font = .system(textStyle, design: .default, weight: isStrong ? .bold : weight)
            }
            if isEmphasis { font = font.italic() }
            attributed[run.range].font = font
            if isStrike {
                attributed[run.range].strikethroughStyle = .single
            }
            if isCode {
                attributed[run.range].foregroundColor = Color.orange
            }
            if isLink {
                attributed[run.range].foregroundColor = Color.accentColor
                attributed[run.range].underlineStyle = .single
            }
        }
        return attributed
    }
}

@MainActor
final class InlineMarkdownCache {
    static let shared = InlineMarkdownCache()

    private struct Key: Hashable {
        let source: String
        let textStyle: Font.TextStyle
        let weight: Font.Weight?
    }

    private var entries: [Key: AttributedString] = [:]
    private var order: [Key] = []
    private let limit = 512

    func attributed(
        _ source: String,
        textStyle: Font.TextStyle,
        weight: Font.Weight?
    ) -> AttributedString {
        let key = Key(source: source, textStyle: textStyle, weight: weight)
        if let cached = entries[key] { return cached }
        let built = InlineMarkdownText.buildAttributed(source, textStyle: textStyle, weight: weight)
        if entries[key] == nil {
            order.append(key)
            if order.count > limit {
                let evicted = order.removeFirst()
                entries[evicted] = nil
            }
        }
        entries[key] = built
        return built
    }
}

struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let compact: Bool
    var selectable: Bool = true

    private var bodyStyle: Font.TextStyle { compact ? .footnote : .body }

    var body: some View {
        if selectable {
            content.textSelection(.enabled)
        } else {
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        switch block {
        case .heading(let level, let text):
            heading(level: level, text: text)
        case .paragraph(let text):
            InlineMarkdownText(source: text, textStyle: bodyStyle)
                .lineSpacing(3)
        case .codeBlock(let language, let code):
            codeBlock(language: language, code: code)
        case .quote(let blocks):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, inner in
                    MarkdownBlockView(block: inner, compact: compact, selectable: selectable)
                }
            }
            .padding(.leading, 11)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 3)
            }
            .foregroundStyle(.secondary)
        case .list(let items):
            VStack(alignment: .leading, spacing: compact ? 4 : 5) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    listRow(item)
                }
            }
        case .table(let table):
            tableView(table)
        case .rule:
            Divider().padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private func heading(level: Int, text: String) -> some View {
        let spec: (Font.TextStyle, Font.Weight?) = switch level {
        case 1: (.title2, .bold)
        case 2: (.title3, .bold)
        case 3: (.headline, nil)
        case 4: (.subheadline, .semibold)
        default: (.footnote, .semibold)
        }
        InlineMarkdownText(source: text, textStyle: spec.0, weight: spec.1)
            .padding(.top, level <= 2 ? 4 : 0)
    }

    private func codeBlock(language: String?, code: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let language, !language.isEmpty {
                Text(language)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(compact ? .footnote : .callout, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.15), lineWidth: 0.5)
        )
    }

    private func listRow(_ item: MarkdownListItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            marker(for: item)
                .frame(minWidth: 18, alignment: .trailing)
            InlineMarkdownText(source: item.text, textStyle: bodyStyle)
        }
        .padding(.leading, CGFloat(item.depth) * 16)
    }

    @ViewBuilder
    private func marker(for item: MarkdownListItem) -> some View {
        if let checked = item.checked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: compact ? 12 : 14))
                .foregroundStyle(checked ? Color.accentColor : Color.secondary)
        } else if item.marker == .ordered {
            Text("\(item.ordinal ?? 1).")
                .font(.system(bodyStyle, design: .monospaced))
                .foregroundStyle(.secondary)
        } else {
            Text("•")
                .font(.system(bodyStyle))
                .foregroundStyle(.secondary)
        }
    }

    private func tableView(_ table: MarkdownTable) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                GridRow {
                    ForEach(Array(table.headers.enumerated()), id: \.offset) { index, cell in
                        tableCell(cell, alignment: alignment(table.alignments, index), header: true)
                    }
                }
                ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { index, cell in
                            tableCell(cell, alignment: alignment(table.alignments, index), header: false)
                        }
                    }
                }
            }
            .padding(10)
        }
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func tableCell(_ source: String, alignment: MarkdownTable.Alignment, header: Bool) -> some View {
        InlineMarkdownText(
            source: source,
            textStyle: .footnote,
            weight: header ? .semibold : nil
        )
        .frame(minWidth: 40, alignment: frameAlignment(alignment))
    }

    private func alignment(
        _ alignments: [MarkdownTable.Alignment],
        _ index: Int
    ) -> MarkdownTable.Alignment {
        alignments.indices.contains(index) ? alignments[index] : .leading
    }

    private func frameAlignment(_ alignment: MarkdownTable.Alignment) -> Alignment {
        switch alignment {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}
