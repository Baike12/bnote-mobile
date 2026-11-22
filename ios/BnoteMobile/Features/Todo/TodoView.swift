import SwiftUI

/// Today's todo document: the phone view of the same `.md` day file the web
/// page and the Mac app read. Every action is a `TodoDoc.Op` so a 409 can
/// replay it onto fresher content.
struct TodoView: View {
    @EnvironmentObject private var todo: TodoStore
    @State private var newText = ""
    @State private var editing: TodoDoc.Entry?
    @State private var editText = ""
    @State private var confirmForcePush = false
    @State private var showSyncMenu = false

    var body: some View {
        Group {
            if !todo.configured {
                ContentUnavailableView {
                    Label("还没有配置待办", systemImage: "checklist")
                } description: {
                    Text("在 Mac 上配对后会自动填入；也可以在设置里手动填写服务器地址和密钥。")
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
        .alert("编辑待办", isPresented: Binding(
            get: { editing != nil },
            set: { if !$0 { editing = nil } }
        )) {
            TextField("内容", text: $editText)
            Button("取消", role: .cancel) { editing = nil }
            Button("保存") {
                if let entry = editing {
                    Task { await todo.edit(entry, newText: editText) }
                }
                editing = nil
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
                if todo.entries.isEmpty {
                    Text("今天还没有待办。")
                        .foregroundStyle(.secondary)
                }
                ForEach(todo.entries) { entry in
                    row(entry)
                }
                .onMove { source, destination in
                    guard let from = source.first else { return }
                    var target = destination
                    if target > from { target -= 1 }
                    let entries = todo.entries
                    guard from < entries.count, target < entries.count else { return }
                    Task { await todo.move(entries[from], toIndex: target) }
                }
                .onDelete { offsets in
                    let entries = todo.entries
                    for index in offsets where index < entries.count {
                        Task { await todo.delete(entries[index]) }
                    }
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
        }
        .listStyle(.insetGrouped)
    }

    private func row(_ entry: TodoDoc.Entry) -> some View {
        Button {
            Task { await todo.toggle(entry) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: entry.done ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(entry.done ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.text)
                        .strikethrough(entry.done)
                        .foregroundStyle(entry.done ? .secondary : .primary)
                    if !entry.children.isEmpty {
                        Text(entry.children.joined(separator: "\n"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("编辑", systemImage: "pencil") {
                editText = entry.text
                editing = entry
            }
            Button("删除", systemImage: "trash", role: .destructive) {
                Task { await todo.delete(entry) }
            }
        }
    }

    private var addBar: some View {
        HStack(spacing: 8) {
            TextField("新增待办", text: $newText)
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
