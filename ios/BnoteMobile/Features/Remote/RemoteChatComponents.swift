import SwiftUI

/// Shared views for the Mac-backed chat screens (coding and invest): status
/// bar, transcript rows with tool summaries and citations, approval cards
/// (including Computer Use's persistent per-app grant), question card, and
/// composer.
enum RemoteStatusCopy {
    static func text(_ status: RemoteLink.Status) -> String {
        switch status {
        case .live: return "已连接 Mac"
        case .connecting: return "正在连接 Mac…"
        case .reconnecting(let reason): return "重新连接：\(reason)"
        case .macOffline: return "Mac 离线"
        case .authFailed: return "远程密钥不一致"
        case .failed(let reason): return reason
        case .unconfigured: return "未配置"
        }
    }
}

struct RemoteStatusBar: View {
    @ObservedObject var remote: RemoteLink
    let running: Bool
    let permissionMode: String
    var usage: RemoteUsage? = nil
    var contextWindow: Int = 0
    var compacting: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(remote.status.isLive ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(RemoteStatusCopy.text(remote.status))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if compacting {
                ProgressView().controlSize(.mini)
                Text("压缩中…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if running {
                ProgressView().controlSize(.mini)
                Text("运行中")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if contextWindow > 0 && !compacting {
                Text(RemoteUsageFormat.contextLabel(usage: usage, limit: contextWindow))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .accessibilityLabel("上下文占用")
            }
            Text(permissionMode)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

/// One lazily laid-out row of the transcript. Assistant messages are split
/// into one item per Markdown block so a long answer never becomes a single
/// giant view that SwiftUI has to measure and composite in full.
enum RemoteTranscriptItem: Identifiable {
    case row(id: String, revision: Int, row: RemoteChatRow, rendered: RenderedCitationText?)
    case assistantBlock(
        id: String,
        block: MarkdownBlock,
        isLast: Bool,
        sources: [CitationSource],
        isStreaming: Bool
    )

    var id: String {
        switch self {
        case .row(let id, _, _, _): return id
        case .assistantBlock(let id, _, _, _, _): return id
        }
    }
}

extension RemoteTranscriptItem: Equatable {
    /// Row items compare by id and revision: the renderer hands back the same
    /// revision for unchanged rows, so a tool call with a large JSON input is
    /// never deep-compared on every streamed frame. Assistant blocks compare
    /// by value; the incremental parser keeps the storage of settled blocks,
    /// so their string equality is a pointer check and only the streaming
    /// tail block differs.
    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.row(let lid, let lrev, _, _), .row(let rid, let rrev, _, _)):
            return lid == rid && lrev == rrev
        case (
            .assistantBlock(let lid, let lblock, let llast, let lsources, let lstreaming),
            .assistantBlock(let rid, let rblock, let rlast, let rsources, let rstreaming)
        ):
            return lid == rid
                && lblock == rblock
                && llast == rlast
                && lsources == rsources
                && lstreaming == rstreaming
        default:
            return false
        }
    }
}

/// Builds the flattened transcript items incrementally. Rows whose content
/// did not change keep their item values (and their parsed Markdown and
/// citation text), so a streamed token only rebuilds the one row whose text
/// grew, and within it only the last top-level Markdown block.
@MainActor
final class RemoteTranscriptRenderer {
    private struct RowEntry {
        let row: RemoteChatRow
        let rendered: RenderedCitationText?
        let streaming: Bool
        let revision: Int
        let items: [RemoteTranscriptItem]
    }

    private struct CitationEntry {
        let text: String
        let sources: [CitationSource]
        let rendered: RenderedCitationText
    }

    private var rowEntries: [RowEntry] = []
    private var toolOutputs: [String] = []
    private var evidence: [String: String] = [:]
    private var citations: [String: CitationEntry] = [:]
    private var nextRevision = 0

    func items(
        rows input: [RemoteChatRow],
        streamingRowId: String?
    ) -> [RemoteTranscriptItem] {
        let rendered = renderedCitations(for: input)
        var result: [RemoteTranscriptItem] = []
        result.reserveCapacity(input.count + 8)
        var nextEntries: [RowEntry] = []
        nextEntries.reserveCapacity(input.count)
        for (index, row) in input.enumerated() {
            let value = rendered[row.id]
            let streaming = row.kind == .assistant && row.id == streamingRowId
            if index < rowEntries.count {
                let cached = rowEntries[index]
                if sameContent(cached.row, row),
                   cached.rendered == value,
                   cached.streaming == streaming
                {
                    nextEntries.append(cached)
                    result.append(contentsOf: cached.items)
                    continue
                }
            }
            nextRevision += 1
            let revision = nextRevision
            let built = makeItems(row: row, rendered: value, streaming: streaming, revision: revision)
            nextEntries.append(RowEntry(
                row: row,
                rendered: value,
                streaming: streaming,
                revision: revision,
                items: built
            ))
            result.append(contentsOf: built)
        }
        rowEntries = nextEntries
        return result
    }

    /// Tool inputs and names are fixed for a row id; comparing the mutable
    /// fields avoids deep-comparing a large JSON input on every frame.
    private func sameContent(_ cached: RemoteChatRow, _ row: RemoteChatRow) -> Bool {
        cached.id == row.id
            && cached.kind == row.kind
            && cached.text == row.text
            && cached.toolDone == row.toolDone
            && cached.toolFailed == row.toolFailed
            && cached.toolDiffStats == row.toolDiffStats
    }

    private func makeItems(
        row: RemoteChatRow,
        rendered: RenderedCitationText?,
        streaming: Bool,
        revision: Int
    ) -> [RemoteTranscriptItem] {
        guard row.kind == .assistant else {
            return [.row(id: row.id, revision: revision, row: row, rendered: rendered)]
        }
        let text = rendered?.text ?? row.text
        let blocks = MarkdownDocumentCache.shared.blocks(for: row.id, text: text)
        let sources = rendered?.sources ?? []
        var items: [RemoteTranscriptItem] = []
        items.reserveCapacity(blocks.count)
        for (index, block) in blocks.enumerated() {
            let isLast = index == blocks.count - 1
            items.append(.assistantBlock(
                id: "\(row.id)#\(index)",
                block: block,
                isLast: isLast,
                sources: isLast ? sources : [],
                isStreaming: streaming && isLast
            ))
        }
        return items
    }

    /// Mirrors `RemoteCitations.renderedRows`, but caches the evidence table
    /// per tool output and each row's numbered text per (row text, sources),
    /// so a streamed frame only renumbers the growing row.
    private func renderedCitations(for input: [RemoteChatRow]) -> [String: RenderedCitationText] {
        let outputs = input.filter { $0.kind == .tool }.map(\.text)
        if outputs != toolOutputs {
            toolOutputs = outputs
            evidence = RemoteCitations.evidenceRecords(outputs: outputs)
            citations.removeAll()
        }
        guard !evidence.isEmpty else { return [:] }
        var result: [String: RenderedCitationText] = [:]
        var liveIds = Set<String>()
        var turn: [Int] = []
        func flushTurn() {
            guard !turn.isEmpty else { return }
            let turnText = turn.map { input[$0].text }.joined(separator: "\n")
            let sources = RemoteCitations.citeSources(text: turnText, records: evidence)
            for index in turn {
                let row = input[index]
                liveIds.insert(row.id)
                if let cached = citations[row.id],
                   cached.text == row.text,
                   cached.sources == sources
                {
                    result[row.id] = cached.rendered
                    continue
                }
                let rendered = RenderedCitationText(
                    text: RemoteCitations.numberCitations(text: row.text, sources: sources),
                    sources: RemoteCitations.citedIn(text: row.text, sources: sources)
                )
                citations[row.id] = CitationEntry(text: row.text, sources: sources, rendered: rendered)
                result[row.id] = rendered
            }
            turn = []
        }
        for (index, row) in input.enumerated() {
            if row.kind == .user || row.kind == .compact {
                flushTurn()
            } else if row.kind == .assistant {
                turn.append(index)
            }
        }
        flushTurn()
        if citations.count > liveIds.count + 16 {
            citations = citations.filter { liveIds.contains($0.key) }
        }
        return result
    }
}

private struct RemoteTranscriptItemView: View, Equatable {
    let item: RemoteTranscriptItem

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item
    }

    var body: some View {
        switch item {
        case .row(_, _, let row, let rendered):
            RemoteRowView(row: row, rendered: rendered)
                .padding(.bottom, 10)
        case .assistantBlock(_, let block, let isLast, let sources, let isStreaming):
            VStack(alignment: .leading, spacing: 6) {
                MarkdownBlockView(block: block, compact: false, selectable: !isStreaming)
                if !sources.isEmpty {
                    CitationSourcesView(sources: sources)
                }
            }
            .padding(.bottom, isLast ? 10 : 8)
        }
    }
}

/// Scroll position bookkeeping that must not invalidate the view on every
/// geometry change (content growth fires it on every streamed frame).
@MainActor
private final class RemoteTranscriptScrollState {
    var distanceFromBottom: CGFloat = 0
}

struct RemoteTranscriptView: View {
    /// The store is observed here, not in the screen around the transcript:
    /// streamed `rows` invalidate only this view on each display frame.
    let store: RemoteSessionStore
    let emptyText: String
    @State private var renderer = RemoteTranscriptRenderer()
    @State private var scrollState = RemoteTranscriptScrollState()
    @State private var pinnedToBottom = true
    @State private var userScrolling = false

    var body: some View {
        let rows = store.rows
        let running = store.running
        let streamingRowId = running && rows.last?.kind == .assistant ? rows.last?.id : nil
        let items = renderer.items(rows: rows, streamingRowId: streamingRowId)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { item in
                        RemoteTranscriptItemView(item: item)
                            .equatable()
                            .id(item.id)
                    }
                    if rows.isEmpty {
                        Text(emptyText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.top, 24)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 10)
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                let visibleBottom = geometry.contentOffset.y
                    + geometry.containerSize.height
                    - geometry.contentInsets.bottom
                return geometry.contentSize.height - visibleBottom
            } action: { _, distance in
                scrollState.distanceFromBottom = distance
                // Content growth also changes the geometry; only user
                // scrolling may unpin the transcript.
                if userScrolling {
                    pinnedToBottom = distance < 80
                }
            }
            .onScrollPhaseChange { _, phase in
                switch phase {
                case .tracking, .interacting, .decelerating:
                    userScrolling = true
                case .idle:
                    userScrolling = false
                    pinnedToBottom = scrollState.distanceFromBottom < 80
                case .animating:
                    break
                @unknown default:
                    userScrolling = false
                }
            }
            .onChange(of: items.count) { _, _ in
                scrollToBottom(proxy, items: items)
            }
            .onChange(of: rows.last?.text) { _, _ in
                scrollToBottom(proxy, items: items)
            }
            .onTapGesture {
                UIApplication.shared.sendAction(
                    #selector(UIResponder.resignFirstResponder),
                    to: nil, from: nil, for: nil
                )
            }
        }
    }

    /// Auto-follow only while the reader is already at the bottom; scrolling
    /// up during a running answer no longer fights the reader.
    private func scrollToBottom(_ proxy: ScrollViewProxy, items: [RemoteTranscriptItem]) {
        guard pinnedToBottom, !userScrolling, let last = items.last else { return }
        proxy.scrollTo(last.id, anchor: .bottom)
    }
}

/// Follow-up sources attached to the final block of an assistant message.
private struct CitationSourcesView: View {
    let sources: [CitationSource]

    var body: some View {
        DisclosureGroup("来源（\(sources.count)）") {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(sources) { source in
                    HStack(alignment: .top, spacing: 6) {
                        Text("[\(source.n)]")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        Text(source.descriptor)
                            .font(.caption)
                            .textSelection(.enabled)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
        }
        .font(.caption)
    }
}

struct RemoteRowView: View {
    let row: RemoteChatRow
    let rendered: RenderedCitationText?

    private var toolSummary: ToolSummary {
        RemoteToolLabel.summary(
            name: row.toolName ?? "tool",
            input: row.toolInput,
            running: !row.toolDone
        )
    }

    private var prettyInput: String {
        guard let input = row.toolInput else { return "" }
        return RemoteSessionStore.pretty(input)
    }

    private var toolOutput: String {
        RemoteToolLabel.outputText(name: row.toolName ?? "tool", output: row.text)
    }

    var body: some View {
        switch row.kind {
        case .user:
            HStack {
                Spacer(minLength: 40)
                Text(row.text)
                    .padding(10)
                    .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 14))
                    .textSelection(.enabled)
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 6) {
                MarkdownView(text: rendered?.text ?? row.text)
                if let sources = rendered?.sources, !sources.isEmpty {
                    DisclosureGroup("来源（\(sources.count)）") {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(sources) { source in
                                HStack(alignment: .top, spacing: 6) {
                                    Text("[\(source.n)]")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    Text(source.descriptor)
                                        .font(.caption)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                    }
                    .font(.caption)
                }
            }
        case .thinking:
            DisclosureGroup("思考") {
                Text(row.text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .font(.footnote)
        case .tool:
            toolCard
        case .error:
            Text(row.text)
                .font(.callout)
                .foregroundStyle(.red)
        case .notice:
            Text(row.text)
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .compact:
            if row.text.isEmpty {
                Label("上下文已压缩", systemImage: "arrow.down.right.and.arrow.up.left")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                DisclosureGroup {
                    MarkdownView(text: row.text, style: .footnote, cacheKey: row.id)
                } label: {
                    Label("上下文已压缩", systemImage: "arrow.down.right.and.arrow.up.left")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var toolCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: row.toolFailed ? "xmark.circle" : (row.toolDone ? "checkmark.circle" : "circle.dotted"))
                    .foregroundStyle(row.toolFailed ? Color.red : Color.secondary)
                Text(toolSummary.kind)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !toolSummary.primary.isEmpty {
                    Text(toolSummary.primary)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if let stats = row.toolDiffStats, !stats.isEmpty {
                    HStack(spacing: 3) {
                        Text("+\(stats.added)")
                            .foregroundStyle(.green)
                        Text("−\(stats.removed)")
                            .foregroundStyle(.red)
                    }
                    .font(.caption.monospaced())
                }
                if !row.toolDone {
                    ProgressView().controlSize(.mini)
                }
            }
            if !toolOutput.isEmpty {
                Text(toolOutput)
                    .font(.caption.monospaced())
                    .lineLimit(row.toolDone ? 6 : 3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            DisclosureGroup("详情") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(row.toolName ?? "tool")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    if !prettyInput.isEmpty {
                        Text(prettyInput)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    if !toolOutput.isEmpty, row.toolDone {
                        Text(toolOutput)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            }
            .font(.caption)
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct RemotePermissionCard: View {
    let permission: RemotePendingPermission
    let onReply: (_ allow: Bool, _ feedback: String?, _ remember: Bool) -> Void

    @State private var feedback = ""

    private var isComputer: Bool { permission.tool == "Computer" }

    private var summary: ToolSummary {
        RemoteToolLabel.summary(name: permission.tool, input: permission.inputValue, running: false)
    }

    private var cleanedFeedback: String? {
        let text = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(
                    isComputer ? "需要授权：操作应用" : "需要审批：\(permission.tool)",
                    systemImage: isComputer ? "cursorarrow.rays" : "hand.raised"
                )
                .font(.headline)
                Spacer()
            }
            if !summary.primary.isEmpty {
                Text(summary.title)
                    .font(.callout)
            }
            Text(permission.input)
                .font(.caption.monospaced())
                .lineLimit(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            if isComputer {
                Text("「始终允许此应用」会把该应用的允许决定写入这台 Mac 的 Computer Use 设置；系统级输入仍需逐次确认。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            TextField("拒绝原因（可选，会告诉模型）", text: $feedback)
                .textFieldStyle(.roundedBorder)
                .font(.footnote)
            HStack(spacing: 8) {
                Button("拒绝", role: .destructive) {
                    onReply(false, cleanedFeedback, false)
                }
                .buttonStyle(.bordered)
                if isComputer {
                    Button("始终允许此应用") {
                        onReply(true, cleanedFeedback, true)
                    }
                    .buttonStyle(.bordered)
                }
                Button("允许") {
                    onReply(true, cleanedFeedback, false)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .background(.thinMaterial)
        .overlay(Rectangle().frame(height: 0.5).foregroundStyle(Color(.separator)), alignment: .top)
    }
}

struct RemoteQuestionCard: View {
    let question: RemotePendingQuestion
    let onReply: (String) -> Void

    @State private var drafts: [Int: RemoteQuestionDraft] = [:]
    @State private var questionIndex = 0
    @State private var fallbackAnswer = ""

    private var questions: [RemoteQuestion] { question.questions }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("需要回答", systemImage: "questionmark.bubble")
                    .font(.headline)
                Spacer()
                if !questions.isEmpty, questions.count > 1 {
                    Text("\(questionIndex + 1)/\(questions.count)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            if questions.isEmpty {
                fallbackCard
            } else if let current = questions.indices.contains(questionIndex) ? questions[questionIndex] : nil {
                structuredCard(current)
            }
        }
        .padding()
        .background(.thinMaterial)
        .overlay(Rectangle().frame(height: 0.5).foregroundStyle(Color(.separator)), alignment: .top)
    }

    private var fallbackCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question.raw)
                .font(.callout)
                .textSelection(.enabled)
            HStack {
                TextField("回答", text: $fallbackAnswer)
                    .textFieldStyle(.roundedBorder)
                Button("发送") {
                    let value = fallbackAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !value.isEmpty else { return }
                    onReply(value)
                }
                .buttonStyle(.borderedProminent)
                .disabled(fallbackAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    @ViewBuilder
    private func structuredCard(_ current: RemoteQuestion) -> some View {
        if questions.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(questions.indices, id: \.self) { index in
                        let answered = RemoteQuestions.isAnswered(
                            RemoteQuestions.draft(of: drafts, index: index)
                        )
                        Button {
                            questionIndex = index
                        } label: {
                            HStack(spacing: 4) {
                                Text("\(index + 1)")
                                    .font(.caption.monospaced())
                                if answered {
                                    Image(systemName: "checkmark")
                                        .font(.caption2)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                index == questionIndex
                                    ? Color.accentColor.opacity(0.2)
                                    : Color.secondary.opacity(0.12),
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        if let header = current.header, !header.isEmpty {
            Text(header)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Text(current.question)
            .font(.callout)
        let draft = RemoteQuestions.draft(of: drafts, index: questionIndex)
        ForEach(current.options, id: \.label) { option in
            optionRow(option, question: current, draft: draft)
        }
        if !current.multiSelect,
           let selected = draft.selected.first,
           let preview = current.options.first(where: { $0.label == selected })?.preview,
           !preview.isEmpty
        {
            DisclosureGroup("预览") {
                Text(preview)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption)
        }
        TextField("其他答案（可选）", text: customBinding(for: current))
            .textFieldStyle(.roundedBorder)
            .font(.footnote)
        HStack {
            if questionIndex > 0 {
                Button("上一题") { questionIndex -= 1 }
                    .buttonStyle(.bordered)
            }
            Spacer()
            let isLast = questionIndex >= questions.count - 1
            let ready = !isLast || RemoteQuestions.allAnswered(questions, drafts: drafts)
            Button(isLast ? "提交" : "下一题") {
                if isLast {
                    let answer = RemoteQuestions.formatAnswers(questions: questions, drafts: drafts)
                    guard !answer.isEmpty else { return }
                    onReply(answer)
                } else {
                    questionIndex += 1
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!ready)
        }
    }

    private func optionRow(
        _ option: RemoteQuestionOption,
        question: RemoteQuestion,
        draft: RemoteQuestionDraft
    ) -> some View {
        let selected = draft.selected.contains(option.label)
        let icon: String
        if question.multiSelect {
            icon = selected ? "checkmark.square.fill" : "square"
        } else {
            icon = selected ? "checkmark.circle.fill" : "circle"
        }
        return Button {
            drafts[questionIndex] = RemoteQuestions.toggle(
                question: question,
                draft: draft,
                label: option.label
            )
            if !question.multiSelect, questionIndex < questions.count - 1 {
                questionIndex += 1
            }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label)
                        .foregroundStyle(.primary)
                    if let description = option.description, !description.isEmpty {
                        Text(description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .contentShape(Rectangle())
            .background(
                selected ? Color.accentColor.opacity(0.12) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8)
            )
        }
        .buttonStyle(.plain)
    }

    private func customBinding(for current: RemoteQuestion) -> Binding<String> {
        Binding(
            get: { RemoteQuestions.draft(of: drafts, index: questionIndex).custom },
            set: { newValue in
                let draft = RemoteQuestions.draft(of: drafts, index: questionIndex)
                drafts[questionIndex] = RemoteQuestions.setCustom(
                    question: current,
                    draft: draft,
                    custom: newValue
                )
            }
        )
    }
}

struct RemoteQueueStrip: View {
    let inputs: [RemoteQueuedInput]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(inputs) { input in
                HStack(spacing: 6) {
                    Image(systemName: "clock")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(input.text)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if input.imageCount > 0 {
                        Text("+\(input.imageCount) 图")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Text("排队中")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(Rectangle().frame(height: 0.5).foregroundStyle(Color(.separator)), alignment: .top)
    }
}

struct RemoteComposer: View {
    @Binding var draft: String
    let placeholder: String
    let live: Bool
    let onSend: () -> Void

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField(placeholder, text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .textFieldStyle(.roundedBorder)
                .disabled(!live)
            Button(action: onSend) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title2)
            }
            .disabled(
                !live
                    || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

struct RemoteModelModeMenu: View {
    let store: RemoteSessionStore

    private func isCurrent(_ entry: RemoteModelEntry) -> Bool {
        if let selection = store.modelSelection {
            return selection.providerId == entry.providerId && selection.modelId == entry.modelId
        }
        return store.modelLabel == entry.modelName
    }

    private func isCurrentLevel(_ entry: RemoteModelEntry, level: String) -> Bool {
        isCurrent(entry) && store.modelSelection?.thinking == level
    }

    private func displayName(_ entry: RemoteModelEntry) -> String {
        entry.providerName.isEmpty ? entry.modelName : "\(entry.providerName) · \(entry.modelName)"
    }

    private static func levelLabel(_ id: String) -> String {
        switch id {
        case "off": return "关闭"
        case "low": return "低"
        case "medium": return "中"
        case "high": return "高"
        case "max": return "最高"
        default: return id
        }
    }

    var body: some View {
        if !store.models.isEmpty {
            Section("模型") {
                ForEach(store.models) { entry in
                    if entry.thinkingLevels.count > 1 {
                        Menu {
                            ForEach(entry.thinkingLevels, id: \.self) { level in
                                Button {
                                    Task { await store.setModel(entry, thinking: level) }
                                } label: {
                                    if isCurrentLevel(entry, level: level) {
                                        Label(Self.levelLabel(level), systemImage: "checkmark")
                                    } else {
                                        Text(Self.levelLabel(level))
                                    }
                                }
                            }
                        } label: {
                            if isCurrent(entry) {
                                Label(displayName(entry), systemImage: "checkmark")
                            } else {
                                Text(displayName(entry))
                            }
                        }
                    } else {
                        Button {
                            Task { await store.setModel(entry) }
                        } label: {
                            if isCurrent(entry) {
                                Label(displayName(entry), systemImage: "checkmark")
                            } else {
                                Text(displayName(entry))
                            }
                        }
                    }
                }
            }
        }
        Section("权限") {
            ForEach(["confirm", "auto", "full", "plan"], id: \.self) { mode in
                Button {
                    Task { await store.setPermissionMode(mode) }
                } label: {
                    if store.permissionMode == mode {
                        Label(mode, systemImage: "checkmark")
                    } else {
                        Text(mode)
                    }
                }
            }
        }
    }
}
