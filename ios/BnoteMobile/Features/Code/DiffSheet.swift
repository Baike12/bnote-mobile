import SwiftUI

/// Read-only diff of the current turn, relative to the checkpoint taken when
/// the turn started. The phone never edits the repository here.
struct DiffSheet: View {
    @EnvironmentObject private var code: CodeStore
    @Environment(\.dismiss) private var dismiss
    @State private var selected: CodeStore.DiffFile?
    @State private var patch: String?
    @State private var loadingPatch = false
    @State private var confirmRollback = false

    var body: some View {
        NavigationStack {
            Group {
                if code.diffFiles.isEmpty {
                    ContentUnavailableView(
                        "本轮没有改动",
                        systemImage: "doc.text",
                        description: Text("agent 还没有修改文件，或者这一轮还没有开始。")
                    )
                } else {
                    List(code.diffFiles) { file in
                        Button {
                            Task { await open(file) }
                        } label: {
                            HStack {
                                statusBadge(file.status)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(file.path)
                                        .font(.callout.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text("+\(file.additions) −\(file.deletions)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("本轮改动")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("回滚本轮", systemImage: "arrow.uturn.backward", role: .destructive) {
                        confirmRollback = true
                    }
                    .disabled(!code.canRollback || code.running)
                }
            }
            .task {
                await code.refreshDiff()
            }
            .confirmationDialog(
                "回滚本轮的全部改动？",
                isPresented: $confirmRollback,
                titleVisibility: .visible
            ) {
                Button("回滚", role: .destructive) {
                    Task {
                        await code.rollback()
                        dismiss()
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("工作区会回到本轮开始前：未提交改动、暂存区与未跟踪文件都会恢复。")
            }
            .sheet(item: $selected) { file in
                patchView(file)
            }
        }
    }

    private func open(_ file: CodeStore.DiffFile) async {
        selected = file
        patch = nil
        loadingPatch = true
        patch = await code.diffPatch(path: file.path)
        loadingPatch = false
    }

    private func patchView(_ file: CodeStore.DiffFile) -> some View {
        NavigationStack {
            ScrollView([.vertical, .horizontal]) {
                if loadingPatch {
                    ProgressView()
                        .padding()
                } else if let patch, !patch.isEmpty {
                    Text(patch)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .padding()
                } else {
                    Text("无法读取这个文件的 diff")
                        .foregroundStyle(.secondary)
                        .padding()
                }
            }
            .navigationTitle(file.path)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { selected = nil }
                }
            }
        }
    }

    private func statusBadge(_ status: String) -> some View {
        Text(label(status))
            .font(.caption2.monospaced())
            .foregroundStyle(color(status))
            .frame(width: 18)
    }

    private func label(_ status: String) -> String {
        switch status {
        case "added": return "A"
        case "deleted": return "D"
        case "renamed": return "R"
        default: return "M"
        }
    }

    private func color(_ status: String) -> Color {
        switch status {
        case "added": return .green
        case "deleted": return .red
        case "renamed": return .orange
        default: return .blue
        }
    }
}
