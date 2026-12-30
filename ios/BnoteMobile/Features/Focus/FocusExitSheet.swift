import SwiftUI
import UIKit

/// Leaving early costs a written reason: at least 20 non-whitespace
/// characters, no run of the same character, and paste is disabled at the
/// `UITextView` level. The rules are the desktop app's `focus/exit.ts`.
struct FocusExitSheet: View {
    @EnvironmentObject private var focus: FocusStore
    @Environment(\.dismiss) private var dismiss

    @State private var text = ""
    @State private var error: String?

    private var problem: String? {
        FocusExitReason.validate(text)
    }

    private var characterCount: Int {
        text.filter { !$0.isWhitespace }.count
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("离开这次专注，要留下理由。")
                        .font(.headline)
                    Text("不少于 \(FocusExitReason.minChars) 个字，不能连续重复同一个字，不支持粘贴。理由只保存在这台手机上。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    FocusReasonEditor(text: $text)
                        .frame(minHeight: 150)
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color(.tertiarySystemFill))
                        )

                    HStack(alignment: .top) {
                        Text("\(characterCount) / \(FocusExitReason.minChars) 字")
                        Spacer()
                        if let problem {
                            Text(problem)
                                .foregroundStyle(.orange)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    .font(.caption)

                    if let error {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }

                    Button("写下理由并退出") {
                        submit()
                    }
                    .buttonStyle(FocusPrimaryButtonStyle())
                    .disabled(problem != nil)
                    .opacity(problem == nil ? 1 : 0.45)
                }
                .padding(16)
            }
            .navigationTitle("退出当前专注")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("继续专注") { dismiss() }
                }
            }
        }
    }

    private func submit() {
        if let problem = focus.exit(reason: text) {
            error = problem
            return
        }
        dismiss()
    }
}

/// `UITextView` instead of `TextEditor` because the paste actions have to be
/// refused by the responder, not merely discouraged by the UI.
private struct FocusReasonEditor: UIViewRepresentable {
    @Binding var text: String

    func makeUIView(context: Context) -> UITextView {
        let view = NoPasteTextView()
        view.delegate = context.coordinator
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.textColor = .label
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.textDragInteraction?.isEnabled = false
        view.accessibilityLabel = "退出理由"
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        private let parent: FocusReasonEditor

        init(parent: FocusReasonEditor) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
        }
    }

    final class NoPasteTextView: UITextView {
        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            let blocked = [
                #selector(paste(_:)),
                NSSelectorFromString("pasteAndMatchStyle:"),
                NSSelectorFromString("pasteAndGo:")
            ]
            if blocked.contains(action) { return false }
            return super.canPerformAction(action, withSender: sender)
        }
    }
}
