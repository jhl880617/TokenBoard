import SwiftUI

struct CodeApprovalCardView: View {
    let request: CodeApprovalRequest
    let isSubmitting: Bool
    let onConfirm: (Bool) -> Void
    let onRejectWithReason: ((String) -> Void)?
    let allowsSelectionNote: Bool
    let onSelect: (String?, String) -> Void
    let onInput: (String) -> Void
    let onCancel: () -> Void

    @State private var inputText: String
    @State private var showsRejectReason = false
    @State private var rejectReason = ""
    @State private var selectionNote = ""

    init(
        request: CodeApprovalRequest,
        isSubmitting: Bool,
        onConfirm: @escaping (Bool) -> Void,
        onRejectWithReason: ((String) -> Void)?,
        allowsSelectionNote: Bool,
        onSelect: @escaping (String?, String) -> Void,
        onInput: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.request = request
        self.isSubmitting = isSubmitting
        self.onConfirm = onConfirm
        self.onRejectWithReason = onRejectWithReason
        self.allowsSelectionNote = allowsSelectionNote
        self.onSelect = onSelect
        self.onInput = onInput
        self.onCancel = onCancel
        _inputText = State(initialValue: request.prefill)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(BoardTheme.accent)
                Text(request.title.isEmpty ? "需要确认操作" : request.title)
                    .font(BoardFont.sans(14.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if isSubmitting {
                    ProgressView().controlSize(.mini)
                }
            }

            if !request.message.isEmpty {
                Text(request.message)
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.mutedInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if request.method == "confirm" {
                if showsRejectReason, let onRejectWithReason {
                    let reason = rejectReason.trimmingCharacters(in: .whitespacesAndNewlines)
                    approvalField("输入拒绝原因", text: $rejectReason, axis: .vertical, lines: 1...3)
                    HStack(spacing: 10) {
                        actionButton("取消") { showsRejectReason = false }
                        actionButton("确认拒绝", tint: ClaudePalette.destructive) { onRejectWithReason(reason) }
                            .disabled(reason.isEmpty)
                    }
                } else {
                    HStack(spacing: 10) {
                        actionButton("拒绝") { onConfirm(false) }
                        actionButton("允许执行", tint: BoardTheme.accent) { onConfirm(true) }
                    }
                    if onRejectWithReason != nil {
                        textButton("拒绝并说明原因") { showsRejectReason = true }
                    }
                }
            } else if request.method == "select" {
                VStack(spacing: 8) {
                    ForEach(request.options, id: \.self) { option in
                        Button {
                            ClaudeHaptics.impact()
                            onSelect(option, selectionNote.trimmingCharacters(in: .whitespacesAndNewlines))
                        } label: {
                            HStack {
                                Text(option)
                                    .font(BoardFont.sans(14.5))
                                    .foregroundStyle(ClaudePalette.ink)
                                    .multilineTextAlignment(.leading)
                                Spacer()
                                ClaudeGlyph.forward.sized(13)
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 40)
                            .background(ClaudePalette.composerPlusFill.opacity(0.75), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    if allowsSelectionNote {
                        let note = selectionNote.trimmingCharacters(in: .whitespacesAndNewlines)
                        approvalField("补充说明（可选）", text: $selectionNote, axis: .vertical, lines: 1...3)
                        if !note.isEmpty {
                            textButton("仅发送说明") { onSelect(nil, note) }
                        }
                    }
                    textButton("取消", action: onCancel)
                }
            } else {
                VStack(spacing: 8) {
                    approvalField(
                        request.placeholder.isEmpty ? "输入回复内容" : request.placeholder,
                        text: $inputText,
                        axis: request.method == "editor" ? .vertical : .horizontal,
                        lines: request.method == "editor" ? 2...5 : 1...1
                    )
                    HStack(spacing: 10) {
                        actionButton("取消", height: 38, ink: ClaudePalette.secondaryInk, action: onCancel)
                        actionButton("提交", tint: BoardTheme.accent, height: 38) { onInput(inputText) }
                    }
                }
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

    private func approvalField(_ placeholder: String, text: Binding<String>, axis: Axis, lines: ClosedRange<Int>) -> some View {
        TextField(placeholder, text: text, axis: axis)
            .font(BoardFont.sans(14.5))
            .foregroundStyle(ClaudePalette.ink)
            .lineLimit(lines)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(ClaudePalette.searchField, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(ClaudePalette.border, lineWidth: 0.5)
            }
    }

    private func actionButton(
        _ title: String,
        tint: Color? = nil,
        height: CGFloat = 40,
        ink: Color = ClaudePalette.ink,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            ClaudeHaptics.impact()
            action()
        } label: {
            Text(title)
                .font(BoardFont.sans(14, weight: tint == nil ? .medium : .semibold))
                .foregroundStyle(tint == nil ? ink : Color.white)
                .frame(maxWidth: .infinity, minHeight: height)
                .background(tint ?? ClaudePalette.composerPlusFill, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func textButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button {
            ClaudeHaptics.impact()
            action()
        } label: {
            Text(title)
                .font(BoardFont.sans(13.5))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .frame(maxWidth: .infinity, minHeight: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
