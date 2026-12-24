import Foundation

/// One cited source: its number in the turn and the evidence header it stands
/// for.
struct CitationSource: Identifiable, Hashable, Sendable {
    let id: String
    let n: Int
    let descriptor: String
}

/// A text row after turn-level citation numbering.
struct RenderedCitationText: Equatable, Sendable {
    let text: String
    let sources: [CitationSource]
}

/// Invest evidence citations, mirroring the desktop's
/// `src/invest/citations.ts`: the backend prints `[eN] <descriptor>` on the
/// first line of every research tool result, the model cites `[e7]` or
/// `[e7, e12]`, and the phone numbers them `[1]`, `[2]` by first appearance.
/// Pure string functions so streaming and restored history render identically.
enum RemoteCitations {
    private static let headerRegex = try? NSRegularExpression(pattern: #"^\[(e[1-9]\d*)\] (.+)$"#)
    private static let groupPattern =
        #"\[\s*(e[1-9]\d*(?:\s*[-–—]\s*e[1-9]\d*)?(?:\s*[,;，；]\s*e[1-9]\d*(?:\s*[-–—]\s*e[1-9]\d*)?)*)\s*\]"#
    private static let groupRegex = try? NSRegularExpression(pattern: groupPattern)
    private static let replacementRegex = try? NSRegularExpression(pattern: "\\s?" + groupPattern)

    /// Evidence headers keyed by id. Only the first line of an output is a
    /// header (`with_header` in the Rust evidence module and the subagent
    /// report decorator); a body line that looks the same is data.
    static func evidenceRecords(outputs: [String]) -> [String: String] {
        var records: [String: String] = [:]
        for output in outputs where !output.isEmpty {
            let firstLine: String
            if let newline = output.firstIndex(of: "\n") {
                firstLine = String(output[..<newline])
            } else {
                firstLine = output
            }
            let line = trimEnd(firstLine)
            guard let regex = headerRegex else { continue }
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = regex.firstMatch(in: line, range: range),
                  match.numberOfRanges >= 3
            else { continue }
            let id = capture(match, 1, in: line)
            let descriptor = capture(match, 2, in: line)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty, !descriptor.isEmpty, records[id] == nil {
                records[id] = descriptor
            }
        }
        return records
    }

    /// The ids a text cites, each once, in first-appearance order.
    static func citedIds(text: String, exists: (String) -> Bool) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for match in matches(groupRegex, in: text) {
            let group = capture(match, 1, in: text)
            for id in idsOf(group: group, exists: exists) where seen.insert(id).inserted {
                result.append(id)
            }
        }
        return result
    }

    /// The records a text cites, numbered by first appearance; unknown ids are
    /// left out.
    static func citeSources(text: String, records: [String: String]) -> [CitationSource] {
        var sources: [CitationSource] = []
        for id in citedIds(text: text, exists: { records[$0] != nil }) {
            guard let descriptor = records[id] else { continue }
            sources.append(CitationSource(id: id, n: sources.count + 1, descriptor: descriptor))
        }
        return sources
    }

    /// The turn's sources that a piece of text cites, keeping their turn
    /// numbers.
    static func citedIn(text: String, sources: [CitationSource]) -> [CitationSource] {
        let known = Set(sources.map(\.id))
        let cited = Set(citedIds(text: text, exists: { known.contains($0) }))
        return sources.filter { cited.contains($0.id) }
    }

    /// The text with each cited id written as its source number (`[e7, e12]`
    /// as `[1, 2]`); ids with no source are dropped and an empty bracket goes
    /// with the whitespace before it.
    static func numberCitations(text: String, sources: [CitationSource]) -> String {
        var numbers: [String: Int] = [:]
        for source in sources { numbers[source.id] = source.n }
        guard let regex = replacementRegex else { return text }
        let found = matches(regex, in: text)
        guard !found.isEmpty else { return text }
        let output = NSMutableString(string: text)
        for match in found.reversed() {
            let whole = capture(match, 0, in: text)
            let group = capture(match, 1, in: text)
            let known = uniqueNumbers(
                idsOf(group: group, exists: { numbers[$0] != nil }).compactMap { numbers[$0] }
            )
            let replacement: String
            if known.isEmpty {
                replacement = ""
            } else {
                let space = whole.hasPrefix("[") ? "" : String(whole.prefix(1))
                replacement = space + "[" + known.map(String.init).joined(separator: ", ") + "]"
            }
            output.replaceCharacters(in: match.range, with: replacement)
        }
        return output as String
    }

    /// Rendered assistant text keyed by row id. Every assistant row of a turn
    /// shares the turn's source numbers; its source list only lists what that
    /// row cites. Empty when no evidence headers exist, so raw `[eN]` markers
    /// in a non-research session are left untouched.
    static func renderedRows(_ rows: [RemoteChatRow]) -> [String: RenderedCitationText] {
        let outputs = rows.filter { $0.kind == .tool }.map(\.text)
        let records = evidenceRecords(outputs: outputs)
        guard !records.isEmpty else { return [:] }
        var result: [String: RenderedCitationText] = [:]
        var turnIndices: [Int] = []
        func flushTurn() {
            guard !turnIndices.isEmpty else { return }
            let turnText = turnIndices.map { rows[$0].text }.joined(separator: "\n")
            let sources = citeSources(text: turnText, records: records)
            for index in turnIndices {
                let row = rows[index]
                result[row.id] = RenderedCitationText(
                    text: numberCitations(text: row.text, sources: sources),
                    sources: citedIn(text: row.text, sources: sources)
                )
            }
            turnIndices = []
        }
        for (index, row) in rows.enumerated() {
            if row.kind == .user || row.kind == .compact {
                flushTurn()
            } else if row.kind == .assistant {
                turnIndices.append(index)
            }
        }
        flushTurn()
        return result
    }

    // MARK: - Internals

    private static func idsOf(group: String, exists: (String) -> Bool) -> [String] {
        var ids: [String] = []
        let items = group.components(separatedBy: CharacterSet(charactersIn: ",;，；"))
        for item in items {
            let ends = item
                .components(separatedBy: CharacterSet(charactersIn: "-–—"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let from = ends.first, !from.isEmpty else { continue }
            guard ends.count >= 2, !ends[1].isEmpty else {
                ids.append(from)
                continue
            }
            let to = ends[1]
            guard from.hasPrefix("e"), to.hasPrefix("e"),
                  let a = Int(from.dropFirst()), let b = Int(to.dropFirst())
            else {
                ids.append(from)
                continue
            }
            ids.append(from)
            if a != b {
                // Bound range expansion on untrusted model text.
                if abs(b - a) <= 1000 {
                    let step = a <= b ? 1 : -1
                    var n = a + step
                    while n != b {
                        let id = "e\(n)"
                        if exists(id) { ids.append(id) }
                        n += step
                    }
                }
                ids.append(to)
            }
        }
        return ids
    }

    private static func matches(_ regex: NSRegularExpression?, in text: String) -> [NSTextCheckingResult] {
        guard let regex else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range)
    }

    private static func capture(_ result: NSTextCheckingResult, _ index: Int, in text: String) -> String {
        guard index < result.numberOfRanges,
              let range = Range(result.range(at: index), in: text)
        else { return "" }
        return String(text[range])
    }

    private static func uniqueNumbers(_ values: [Int]) -> [Int] {
        var seen = Set<Int>()
        var result: [Int] = []
        for value in values where seen.insert(value).inserted { result.append(value) }
        return result
    }

    private static func trimEnd(_ text: String) -> String {
        var end = text.endIndex
        while end > text.startIndex {
            let before = text.index(before: end)
            if text[before].isWhitespace { end = before } else { break }
        }
        return String(text[..<end])
    }
}
