import Foundation

/// One option of an `ask_user_question` question.
struct RemoteQuestionOption: Equatable, Sendable {
    let label: String
    let description: String?
    let preview: String?
}

/// One structured `ask_user_question` item, mirroring the desktop's
/// `QuestionShape` (`src/components/agent/questionForm.ts`).
struct RemoteQuestion: Equatable, Sendable {
    let question: String
    let header: String?
    let multiSelect: Bool
    let options: [RemoteQuestionOption]
}

/// Local picks for one question: selected option labels plus optional
/// free-text answer.
struct RemoteQuestionDraft: Equatable, Sendable {
    var selected: [String] = []
    var custom: String = ""
}

/// The question card's pure form model. The backend sends `questions` as raw
/// JSON; parse it here, keep single-select and multi-select rules in one
/// place, and format the answer exactly like the desktop (`question → a, b`
/// blocks separated by blank lines, answered questions only).
enum RemoteQuestions {
    static func parse(_ raw: JSONValue?) -> [RemoteQuestion] {
        guard let items = raw?.arrayValue else { return [] }
        var out: [RemoteQuestion] = []
        for item in items {
            guard let question = item["question"]?.stringValue, !question.isEmpty else {
                continue
            }
            var options: [RemoteQuestionOption] = []
            for entry in item["options"]?.arrayValue ?? [] {
                guard let label = entry["label"]?.stringValue else { continue }
                options.append(RemoteQuestionOption(
                    label: label,
                    description: entry["description"]?.stringValue,
                    preview: entry["preview"]?.stringValue
                ))
            }
            out.append(RemoteQuestion(
                question: question,
                header: item["header"]?.stringValue,
                multiSelect: item["multiSelect"]?.boolValue == true,
                options: options
            ))
        }
        return out
    }

    static func draft(of drafts: [Int: RemoteQuestionDraft], index: Int) -> RemoteQuestionDraft {
        drafts[index] ?? RemoteQuestionDraft()
    }

    static func isAnswered(_ draft: RemoteQuestionDraft) -> Bool {
        !draft.selected.isEmpty
            || !draft.custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func allAnswered(
        _ questions: [RemoteQuestion],
        drafts: [Int: RemoteQuestionDraft]
    ) -> Bool {
        questions.indices.allSatisfy { isAnswered(draft(of: drafts, index: $0)) }
    }

    static func toggle(
        question: RemoteQuestion,
        draft: RemoteQuestionDraft,
        label: String
    ) -> RemoteQuestionDraft {
        if question.multiSelect {
            var selected = draft.selected
            if let index = selected.firstIndex(of: label) {
                selected.remove(at: index)
            } else {
                selected.append(label)
            }
            return RemoteQuestionDraft(selected: selected, custom: draft.custom)
        }
        // Single-select: one option owns the answer, so custom text is dropped.
        return RemoteQuestionDraft(selected: [label], custom: "")
    }

    static func setCustom(
        question: RemoteQuestion,
        draft: RemoteQuestionDraft,
        custom: String
    ) -> RemoteQuestionDraft {
        // Single-select: typing replaces a picked option; multi-select keeps
        // the checked options alongside the text.
        RemoteQuestionDraft(
            selected: question.multiSelect ? draft.selected : [],
            custom: custom
        )
    }

    static func answerValues(_ draft: RemoteQuestionDraft) -> [String] {
        var values = draft.selected
        let custom = draft.custom.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty, !values.contains(custom) {
            values.append(custom)
        }
        return values
    }

    static func formatAnswers(
        questions: [RemoteQuestion],
        drafts: [Int: RemoteQuestionDraft]
    ) -> String {
        questions.enumerated().compactMap { index, question -> String? in
            let values = answerValues(draft(of: drafts, index: index))
            guard !values.isEmpty else { return nil }
            return "\(question.question)\n→ \(values.joined(separator: ", "))"
        }.joined(separator: "\n\n")
    }
}
