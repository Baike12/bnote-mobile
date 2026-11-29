import SwiftUI

/// Today's todo document: the phone view of the same `.md` day file the web
/// page and the Mac app read. Every action is a `TodoDoc.Op` so a 409 can
/// replay it onto fresher content.
struct TodoView: View {
    @EnvironmentObject private var todo: TodoStore
    @State private var newText = ""
    @State private var editor: Editor?
    @State private var editorText = ""
    @State private var collapsed: Set<String> = []
    @State private var confirmForcePush = false
    @State private var showSyncMenu = false

    /// The three lists of the fixed daily template, in document order.
    private let sections: [TodoDoc.Section] = [.today, .temp, .history]

    /// The one text prompt the screen uses, for both editing an item and adding
    /// a child to it.
    private enum Editor: Equatable {
        case edit(TodoDoc.Entry)
        case addChild(TodoDoc.Entry)

        var title: String {
            switch self {
            case .edit: return "编辑待办"
            case .addChild: return "添加子待办"
            }
        }
    }

    var body: some View {
        Group {
            if !todo.configured {
                ContentUnavailableView {
                    Label("还没有配置待办", systemImage: "checklist")
                } description: {
                    Text("在设置里填写服务基址与待办密钥；Mac 离线时仍可阅读与编辑。")
                }
            } else {
                list
            }
        }
        .navigationTitle("待办")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .task { await todo.start() }
        .refreshable { await todo.refresh() }
        .safeAreaInset(edge: .bottom) {
            if todo.configured { addBar }
        }
        .alert(editor?.title ?? "", isPresented: Binding(
            get: { editor != nil },
            set: { if !$0 { editor = nil } }
        )) {
            TextField("内容", text: $editorText)
            Button("取消", role: .cancel) { editor = nil }
            Button("保存") {
                guard let target = editor else { return }
                let text = editorText
                editor = nil
                switch target {
                case .edit(let entry):
                    Task { await todo.edit(entry, newText: text) }
                case .addChild(let parent):
                    Task { await todo.addChild(to: parent, text: text) }
                }
            }
        }
        .confirmationDialog(
            "用这台手机的内容覆盖服务器上这一天？",
            isPresented: $confirmForcePush,
            titleVisibility: .visible
        ) {
            Button("覆盖", role: .destructive) {
                Task { await todo.forcePush() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("其他设备在这一天的改动会被覆盖。")
        }
    }

    // MARK: - Pieces

    private var list: some View {
        List {
            Section {
                if todo.isEmpty {
                    Text("这一天还没有待办。")
                        .foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text(dayTitle)
                    Spacer()
                    statusChip
                }
            } footer: {
                if let error = todo.lastError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(sections, id: \.self) { section in
                Section {
                    let entries = todo.entries(in: section)
                    ForEach(entries) { entry in
                        entryBlock(entry)
                    }
                    .onMove { source, destination in
                        guard let from = source.first else { return }
                        var target = destination
                        if target > from { target -= 1 }
                        let entries = todo.entries(in: section)
                        guard from < entries.count, target < entries.count else { return }
                        Task { await todo.move(entries[from], toIndex: target) }
                    }
                    .onDelete { offsets in
                        let entries = todo.entries(in: section)
                        for index in offsets where index < entries.count {
                            Task { await todo.delete(entries[index]) }
                        }
                    }
                } header: {
                    Text(section.heading)
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    /// A top-level entry and every nested line below it. The nested rows share
    /// one `List` row so drag-reorder and swipe-delete keep acting on the whole
    /// block, exactly as `TodoDoc.moveEntry`/`deleteEntry` do.
    private func entryBlock(_ entry: TodoDoc.Entry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(flattened(entry, level: 0)) { item in
                itemRow(item)
            }
        }
        .padding(.vertical, 2)
    }

    private struct ItemRow: Identifiable {
        let entry: TodoDoc.Entry
        let level: Int
        var id: String { entry.id }
    }

    private func flattened(_ entry: TodoDoc.Entry, level: Int) -> [ItemRow] {
        var rows = [ItemRow(entry: entry, level: level)]
        guard !collapsed.contains(entry.id) else { return rows }
        for child in entry.children {
            rows.append(contentsOf: flattened(child, level: level + 1))
        }
        return rows
    }

    private func itemRow(_ item: ItemRow) -> some View {
        let entry = item.entry
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button {
                Task { await todo.toggle(entry) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: entry.done ? "checkmark.circle.fill" : "circle")
                        .font(item.level == 0 ? .body : .subheadline)
                        .foregroundStyle(entry.done ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                    Text(entry.text)
                        .font(item.level == 0 ? .body : .subheadline)
                        .strikethrough(entry.done)
                        .foregroundStyle(entry.done ? .secondary : .primary)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(entry.done ? "已完成" : "未完成")

            if !entry.children.isEmpty {
                Button {
                    toggleCollapsed(entry)
                } label: {
                    Image(systemName: collapsed.contains(entry.id) ? "chevron.right" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(collapsed.contains(entry.id) ? "展开子待办" : "收起子待办")
            }
        }
        .padding(.leading, CGFloat(item.level) * 18)
        .contextMenu {
            Button("编辑", systemImage: "pencil") { beginEdit(entry) }
            Button("添加子待办", systemImage: "plus") { beginAddChild(entry) }
            Button("删除", systemImage: "trash", role: .destructive) {
                Task { await todo.delete(entry) }
            }
        }
    }

    private func toggleCollapsed(_ entry: TodoDoc.Entry) {
        if collapsed.contains(entry.id) {
            collapsed.remove(entry.id)
        } else {
            collapsed.insert(entry.id)
        }
    }

    private func beginEdit(_ entry: TodoDoc.Entry) {
        editorText = entry.text
        editor = .edit(entry)
    }

    private func beginAddChild(_ entry: TodoDoc.Entry) {
        editorText = ""
        editor = .addChild(entry)
    }

    private var addBar: some View {
        HStack(spacing: 8) {
            TextField("新增到临时待办", text: $newText)
                .textFieldStyle(.roundedBorder)
                .submitLabel(.done)
                .onSubmit(add)
            Button(action: add) {
                Image(systemName: "plus.circle.fill")
                    .font(.title2)
            }
            .disabled(newText.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func add() {
        let text = newText
        newText = ""
        Task { await todo.add(text) }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            HStack(spacing: 4) {
                Button {
                    Task { await todo.select(day: shift(todo.day, by: -1)) }
                } label: {
                    Image(systemName: "chevron.left")
                }
                Button("今天") {
                    Task { await todo.select(day: TodoDoc.dayKey()) }
                }
                .font(.footnote)
                .disabled(todo.day == TodoDoc.dayKey())
                Button {
                    Task { await todo.select(day: shift(todo.day, by: 1)) }
                } label: {
                    Image(systemName: "chevron.right")
                }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            HStack(spacing: 8) {
                EditButton()
                Menu {
                Button("刷新", systemImage: "arrow.clockwise") {
                    Task { await todo.refresh() }
                }
                Button("从服务器拉取全部", systemImage: "icloud.and.arrow.down") {
                    Task { await todo.forcePull() }
                }
                Button("用本机覆盖这一天", systemImage: "icloud.and.arrow.up", role: .destructive) {
                    confirmForcePush = true
                }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
    }

    private var dayTitle: String {
        todo.day == TodoDoc.dayKey() ? "今天 · \(todo.day)" : todo.day
    }

    @ViewBuilder
    private var statusChip: some View {
        switch todo.connection {
        case .live:
            if todo.pendingCount > 0 {
                Text("同步中 \(todo.pendingCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("已同步")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        case .offline:
            Text("离线")
                .font(.caption)
                .foregroundStyle(.orange)
        case .connecting:
            ProgressView().controlSize(.small)
        case .idle:
            EmptyView()
        }
    }

    private func shift(_ day: String, by delta: Int) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: day) else { return day }
        let shifted = Calendar.current.date(byAdding: .day, value: delta, to: date) ?? date
        return formatter.string(from: shifted)
    }
}
