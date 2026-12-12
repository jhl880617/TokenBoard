import SwiftUI

/// 智能体提问卡片：和工具审批分开，问题可能有多个、可多选、可自己写。
struct CodeQuestionCardView: View {
    let request: CodeApprovalRequest
    let isSubmitting: Bool
    let onSubmit: ([String: [String]]) -> Void
    let onDismiss: () -> Void

    @State private var selections: [String: Set<String>] = [:]
    @State private var customTexts: [String: String] = [:]

    private var questions: [CodeQuestion] { request.questions ?? [] }

    init(
        request: CodeApprovalRequest,
        isSubmitting: Bool,
        onSubmit: @escaping ([String: [String]]) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.request = request
        self.isSubmitting = isSubmitting
        self.onSubmit = onSubmit
        self.onDismiss = onDismiss
        var texts: [String: String] = [:]
        for question in request.questions ?? [] where !question.initialAnswer.isEmpty {
            texts[question.id] = question.initialAnswer
        }
        _customTexts = State(initialValue: texts)
    }

    private var answers: [String: [String]] {
        var result: [String: [String]] = [:]
        for question in questions {
            var values = question.options
                .filter { selections[question.id]?.contains($0.value) == true }
                .map(\.value)
            let custom = (customTexts[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty { values.append(custom) }
            if !values.isEmpty { result[question.id] = values }
        }
        return result
    }

    private var canSubmit: Bool {
        let current = answers
        guard !current.isEmpty else { return false }
        for question in questions {
            let count = current[question.id]?.count ?? 0
            if question.required && count == 0 { return false }
            if question.multiSelect, question.minSelections > 0, count > 0, count < question.minSelections {
                return false
            }
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "questionmark.bubble")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(BoardTheme.accent)
                Text(questions.count > 1 ? "智能体有 \(questions.count) 个问题" : "智能体在问你")
                    .font(BoardFont.sans(14.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer(minLength: 4)
                if isSubmitting { ProgressView().controlSize(.mini) }
            }

            ForEach(questions) { question in
                questionBlock(question)
            }

            HStack(spacing: 10) {
                Button {
                    ClaudeHaptics.impact()
                    onDismiss()
                } label: {
                    Text("先不回答")
                        .font(BoardFont.sans(14, weight: .medium))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(ClaudePalette.composerPlusFill, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    ClaudeHaptics.impact()
                    onSubmit(answers)
                } label: {
                    Text("提交")
                        .font(BoardFont.sans(14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(
                            canSubmit ? BoardTheme.accent : ClaudePalette.disabledSendFill,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
            }
        }
        .disabled(isSubmitting)
        .padding(14)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(BoardTheme.accent.opacity(0.42), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.08), radius: 10, y: 3)
    }

    private func questionBlock(_ question: CodeQuestion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !question.header.isEmpty {
                Text(question.header)
                    .font(BoardFont.sans(13.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
            }
            if !question.prompt.isEmpty {
                Text(question.prompt)
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.mutedInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            ForEach(question.options) { option in
                let selected = selections[question.id]?.contains(option.value) == true
                Button {
                    ClaudeHaptics.impact()
                    toggle(question, option)
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: selectionIcon(question: question, selected: selected))
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(selected ? BoardTheme.accent : ClaudePalette.secondaryInk)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.label)
                                .font(BoardFont.sans(14))
                                .foregroundStyle(ClaudePalette.ink)
                                .multilineTextAlignment(.leading)
                            if !option.detail.isEmpty {
                                Text(option.detail)
                                    .font(BoardFont.sans(12))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(
                        selected ? BoardTheme.accent.opacity(0.12) : ClaudePalette.composerPlusFill.opacity(0.75),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
            }

            if question.allowCustomAnswer {
                TextField("自己写一个", text: Binding(
                    get: { customTexts[question.id] ?? "" },
                    set: { customTexts[question.id] = $0 }
                ), axis: .vertical)
                .font(BoardFont.sans(14))
                .foregroundStyle(ClaudePalette.ink)
                .lineLimit(1...3)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(ClaudePalette.searchField, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(ClaudePalette.border, lineWidth: 0.5)
                }
            }
        }
    }

    private func selectionIcon(question: CodeQuestion, selected: Bool) -> String {
        if question.multiSelect { return selected ? "checkmark.square.fill" : "square" }
        return selected ? "largecircle.filled.circle" : "circle"
    }

    private func toggle(_ question: CodeQuestion, _ option: CodeQuestionOption) {
        var current = selections[question.id] ?? []
        if question.multiSelect {
            if current.contains(option.value) { current.remove(option.value) } else { current.insert(option.value) }
        } else {
            current = current.contains(option.value) ? [] : [option.value]
        }
        selections[question.id] = current
    }
}
