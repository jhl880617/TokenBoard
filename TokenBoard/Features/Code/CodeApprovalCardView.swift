import SwiftUI

struct CodeApprovalCardView: View {
    let request: CodeApprovalRequest
    let isSubmitting: Bool
    let onConfirm: (Bool) -> Void
    let onRejectWithReason: ((String) -> Void)?
    let allowsSelectionNote: Bool
    let onSelect: (String?, String) -> Void
    let onInput: (String) -> Void
    let onSubmitForm: (([String: CodeJSONValue]) -> Void)?
    let onCancel: () -> Void

    @State private var inputText: String
    @State private var showsRejectReason = false
    @State private var rejectReason = ""
    @State private var selectionNote = ""
    @State private var formStrings: [String: String] = [:]
    @State private var formBools: [String: Bool] = [:]

    init(
        request: CodeApprovalRequest,
        isSubmitting: Bool,
        onConfirm: @escaping (Bool) -> Void,
        onRejectWithReason: ((String) -> Void)?,
        allowsSelectionNote: Bool,
        onSelect: @escaping (String?, String) -> Void,
        onInput: @escaping (String) -> Void,
        onSubmitForm: (([String: CodeJSONValue]) -> Void)? = nil,
        onCancel: @escaping () -> Void
    ) {
        self.request = request
        self.isSubmitting = isSubmitting
        self.onConfirm = onConfirm
        self.onRejectWithReason = onRejectWithReason
        self.allowsSelectionNote = allowsSelectionNote
        self.onSelect = onSelect
        self.onInput = onInput
        self.onSubmitForm = onSubmitForm
        self.onCancel = onCancel
        _inputText = State(initialValue: request.prefill)
        var initialStrings: [String: String] = [:]
        var initialBools: [String: Bool] = [:]
        for field in request.mcpFormFields ?? [] {
            if field.fieldType == "boolean" {
                initialBools[field.name] = field.defaultValue == "true"
            } else if let def = field.defaultValue {
                initialStrings[field.name] = def
            } else if let firstEnum = field.enumValues?.first {
                initialStrings[field.name] = firstEnum
            }
        }
        _formStrings = State(initialValue: initialStrings)
        _formBools = State(initialValue: initialBools)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ClaudeGlyph.hand.sized(14)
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

            if let urlStr = request.elicitationUrl, let url = URL(string: urlStr) {
                Link(destination: url) {
                    Label("打开外部授权页面", systemImage: "arrow.up.right.square")
                        .font(BoardFont.sans(13, weight: .semibold))
                        .foregroundStyle(BoardTheme.accent)
                }
            }

            if request.method == "mcp_form", let fields = request.mcpFormFields, !fields.isEmpty {
                mcpFormSection(fields)
            } else if request.method == "confirm" {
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
                        if let warning = request.optionWarnings?[option] {
                            Text(warning).font(.footnote).foregroundStyle(ClaudePalette.destructive)
                        }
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
                                ClaudeGlyph.chevron.sized(13)
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 40)
                            .background(ClaudePalette.composerPlusFill.opacity(0.75), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.claudePress)
                    }
                    if request.options.isEmpty {
                        Text("审批选项不可用，请在 T3 中处理。")
                    } else if allowsSelectionNote {
                        approvalField("审批反馈（可选）", text: $selectionNote, axis: .vertical, lines: 1...3)
                    }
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

    private func mcpFormSection(_ fields: [CodeMcpFormField]) -> some View {
        let canSubmitForm = fields.allSatisfy { field in
            if !field.required || field.fieldType == "boolean" { return true }
            return !(formStrings[field.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(fields) { field in
                VStack(alignment: .leading, spacing: 4) {
                    if field.fieldType == "boolean" {
                        Toggle(field.title, isOn: Binding(
                            get: { formBools[field.name] ?? false },
                            set: { formBools[field.name] = $0 }
                        ))
                        .font(BoardFont.sans(13.5, weight: .medium))
                        .tint(BoardTheme.accent)
                    } else {
                        Text(field.title + (field.required ? " *" : ""))
                            .font(BoardFont.sans(12.5, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)
                        if let detail = field.detail, !detail.isEmpty {
                            Text(detail)
                                .font(BoardFont.sans(11.5))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                        if field.fieldType == "enum", let values = field.enumValues, !values.isEmpty {
                            Picker(field.title, selection: Binding(
                                get: { formStrings[field.name] ?? values[0] },
                                set: { formStrings[field.name] = $0 }
                            )) {
                                ForEach(Array(values.enumerated()), id: \.offset) { idx, val in
                                    let display = (field.enumNames?.indices.contains(idx) == true) ? field.enumNames![idx] : val
                                    Text(display).tag(val)
                                }
                            }
                            .pickerStyle(.menu)
                            .tint(BoardTheme.accent)
                        } else {
                            approvalField(
                                field.detail ?? "输入 \(field.title)",
                                text: Binding(
                                    get: { formStrings[field.name] ?? "" },
                                    set: { formStrings[field.name] = $0 }
                                ),
                                axis: .horizontal,
                                lines: 1...2
                            )
                            .keyboardType((field.fieldType == "number" || field.fieldType == "integer") ? .decimalPad : .default)
                        }
                    }
                }
            }
            HStack(spacing: 10) {
                actionButton("拒绝", height: 38, ink: ClaudePalette.secondaryInk) {
                    onConfirm(false)
                }
                actionButton("提交表单", tint: canSubmitForm ? BoardTheme.accent : ClaudePalette.disabledSendFill, height: 38) {
                    var content: [String: CodeJSONValue] = [:]
                    for field in fields {
                        if field.fieldType == "boolean" {
                            content[field.name] = .bool(formBools[field.name] ?? false)
                        } else {
                            let raw = (formStrings[field.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                            if raw.isEmpty && !field.required { continue }
                            if field.fieldType == "integer", let i = Int(raw) {
                                content[field.name] = .int(i)
                            } else if field.fieldType == "number", let d = Double(raw) {
                                content[field.name] = .double(d)
                            } else {
                                content[field.name] = .string(raw)
                            }
                        }
                    }
                    onSubmitForm?(content)
                }
                .disabled(!canSubmitForm)
            }
        }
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
        .buttonStyle(.claudePress)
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
        .buttonStyle(.claudePress)
    }
}
