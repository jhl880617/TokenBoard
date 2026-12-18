import SwiftUI
import UIKit

// MARK: - 敏感凭据请求卡（secret_request，P0-6）

struct CodeSecretRequestCard: View {
    let itemId: String
    let info: CodeSecretRequestInfo
    let onSubmit: (_ secret: String?, _ values: [String: String]?, _ decline: Bool) async -> Bool

    @State private var singleValue = ""
    @State private var multiValues: [String: String] = [:]
    @State private var revealedFields: Set<String> = []
    @State private var isSubmitting = false

    private var isPending: Bool { info.status == "pending" }

    private var canSubmit: Bool {
        if let fields = info.fields, !fields.isEmpty {
            return fields.allSatisfy { field in
                field.isOptional || !(multiValues[field.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
        return !singleValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        if !isPending {
            statusPill
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(BoardTheme.accent)
                    Text(info.label)
                        .font(BoardFont.sans(14.5, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink)
                    Spacer(minLength: 4)
                    if isSubmitting { ProgressView().controlSize(.mini) }
                }

                if !info.reason.isEmpty {
                    Text(info.reason)
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let urlStr = info.url, let url = URL(string: urlStr) {
                    Link(destination: url) {
                        Label("打开凭据来源页面", systemImage: "safari")
                            .font(BoardFont.sans(12.5, weight: .medium))
                            .foregroundStyle(BoardTheme.accent)
                    }
                }

                if let fields = info.fields, !fields.isEmpty {
                    ForEach(fields) { field in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(field.label + (field.isOptional ? "（可选）" : ""))
                                .font(BoardFont.sans(12, weight: .medium))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                            secretInputRow(
                                key: field.name,
                                placeholder: field.placeholder ?? "输入 \(field.label)",
                                isSecret: field.isSecret,
                                text: Binding(
                                    get: { multiValues[field.name] ?? "" },
                                    set: { multiValues[field.name] = $0 }
                                )
                            )
                        }
                    }
                } else {
                    secretInputRow(
                        key: "__single__",
                        placeholder: info.placeholder ?? "输入凭据内容",
                        isSecret: true,
                        text: $singleValue
                    )
                }

                HStack(spacing: 10) {
                    Button {
                        ClaudeHaptics.impact()
                        Task {
                            isSubmitting = true
                            _ = await onSubmit(nil, nil, true)
                            isSubmitting = false
                        }
                    } label: {
                        Text("拒绝")
                            .font(BoardFont.sans(13.5, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(ClaudePalette.composerPlusFill, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        ClaudeHaptics.impact()
                        Task {
                            isSubmitting = true
                            let ok: Bool
                            if let fields = info.fields, !fields.isEmpty {
                                let filtered = multiValues.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                                ok = await onSubmit(nil, filtered, false)
                            } else {
                                ok = await onSubmit(singleValue, nil, false)
                            }
                            if ok {
                                singleValue = ""
                                multiValues = [:]
                            }
                            isSubmitting = false
                        }
                    } label: {
                        Text("安全保存")
                            .font(BoardFont.sans(13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(canSubmit ? BoardTheme.accent : ClaudePalette.disabledSendFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSubmit)
                }
            }
            .disabled(isSubmitting)
            .padding(14)
            .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(BoardTheme.accent.opacity(0.4), lineWidth: 1)
            )
        }
    }

    private func secretInputRow(key: String, placeholder: String, isSecret: Bool, text: Binding<String>) -> some View {
        let revealed = !isSecret || revealedFields.contains(key)
        return HStack(spacing: 8) {
            Group {
                if revealed {
                    TextField(placeholder, text: text)
                } else {
                    SecureField(placeholder, text: text)
                }
            }
            .font(BoardFont.mono(13.5))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .foregroundStyle(ClaudePalette.ink)

            if isSecret {
                Button {
                    if revealedFields.contains(key) {
                        revealedFields.remove(key)
                    } else {
                        revealedFields.insert(key)
                    }
                } label: {
                    Image(systemName: revealed ? "eye.slash" : "eye")
                        .font(.system(size: 13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(ClaudePalette.searchField, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(ClaudePalette.border, lineWidth: 0.5)
        )
    }

    private var statusPill: some View {
        let (icon, text, tint): (String, String, Color) = switch info.status {
        case "saved": ("checkmark.shield.fill", "已保存凭据：\(info.label)", ClaudePalette.statusGreen)
        case "declined": ("xmark.shield", "已拒绝提供凭据：\(info.label)", ClaudePalette.secondaryInk)
        default: ("minus.circle", "凭据请求已取消：\(info.label)", ClaudePalette.secondaryInk)
        }
        return HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 12.5))
                .foregroundStyle(tint)
            Text(text)
                .font(BoardFont.sans(12.5, weight: .medium))
                .foregroundStyle(ClaudePalette.secondaryInk)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.6), lineWidth: 0.7)
        )
    }
}

// MARK: - 代理反馈上报卡（feedback_request，P0-7）

struct CodeFeedbackRequestCard: View {
    let info: CodeFeedbackRequestInfo
    let onAnswer: (_ send: Bool, _ includeConversation: Bool) async -> Bool

    @State private var includeConversation = false
    @State private var isSubmitting = false

    var body: some View {
        if info.status != "pending" {
            HStack(spacing: 7) {
                Image(systemName: info.status == "sent" ? "paperplane.fill" : "xmark.circle")
                    .font(.system(size: 12.5))
                    .foregroundStyle(info.status == "sent" ? ClaudePalette.statusGreen : ClaudePalette.secondaryInk)
                Text(info.status == "sent" ? "已发送反馈：\(info.subject)" : "已跳过反馈：\(info.subject)")
                    .font(BoardFont.sans(12.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "bubble.left.and.exclamationmark.bubble.right")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(BoardTheme.accent)
                    Text(info.subject.isEmpty ? "代理反馈报告" : info.subject)
                        .font(BoardFont.sans(14, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink)
                    Spacer(minLength: 4)
                    if isSubmitting { ProgressView().controlSize(.mini) }
                }

                if !info.expected.isEmpty {
                    feedbackDetailRow("预期", info.expected)
                }
                if !info.actual.isEmpty {
                    feedbackDetailRow("实际", info.actual)
                }
                if !info.workaround.isEmpty {
                    feedbackDetailRow("临时方案", info.workaround)
                }

                if info.hasConversationTrace {
                    Toggle("附带完整对话追踪", isOn: $includeConversation)
                        .font(BoardFont.sans(13))
                        .tint(BoardTheme.accent)
                }

                HStack(spacing: 10) {
                    Button {
                        ClaudeHaptics.impact()
                        Task {
                            isSubmitting = true
                            _ = await onAnswer(false, false)
                            isSubmitting = false
                        }
                    } label: {
                        Text("不发送")
                            .font(BoardFont.sans(13.5, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(ClaudePalette.composerPlusFill, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        ClaudeHaptics.impact()
                        Task {
                            isSubmitting = true
                            _ = await onAnswer(true, includeConversation)
                            isSubmitting = false
                        }
                    } label: {
                        Text("发送反馈")
                            .font(BoardFont.sans(13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(BoardTheme.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .disabled(isSubmitting)
            .padding(14)
            .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(BoardTheme.accent.opacity(0.35), lineWidth: 1)
            )
        }
    }

    private func feedbackDetailRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(BoardFont.sans(11.5, weight: .semibold))
                .foregroundStyle(ClaudePalette.secondaryInk)
            Text(value)
                .font(BoardFont.sans(13))
                .foregroundStyle(ClaudePalette.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - 跨机关联（link_request）与跨机移交（handoff_request）请求卡（P0-7）

struct CodeLinkRequestCard: View {
    let info: CodeLinkRequestInfo
    let onDecline: () async -> Bool

    @State private var isSubmitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "link.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(info.status == "linked" ? ClaudePalette.statusGreen : BoardTheme.accent)
                Text(info.label ?? info.linkedLabel ?? info.hint ?? "关联远程环境")
                    .font(BoardFont.sans(14, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer(minLength: 4)
                Text(statusText(info.status))
                    .font(BoardFont.sans(11.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(ClaudePalette.composerPlusFill, in: Capsule())
            }
            if !info.reason.isEmpty {
                Text(info.reason)
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.mutedInk)
            }
            if let url = info.url, !url.isEmpty {
                Text(url)
                    .font(BoardFont.mono(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            if let failure = info.failure, !failure.isEmpty {
                Text(failure)
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.destructive)
            }
            if info.status == "pending" {
                HStack(spacing: 10) {
                    Text("请在 Mac 端 T3 完成设备配对，或在此拒绝。")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                    Button {
                        ClaudeHaptics.impact()
                        Task {
                            isSubmitting = true
                            _ = await onDecline()
                            isSubmitting = false
                        }
                    } label: {
                        Text("拒绝")
                            .font(BoardFont.sans(13, weight: .medium))
                            .foregroundStyle(ClaudePalette.ink)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(ClaudePalette.composerPlusFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isSubmitting)
                }
            }
        }
        .padding(14)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(ClaudePalette.border.opacity(0.75), lineWidth: 0.8)
        )
    }

    private func statusText(_ status: String) -> String {
        switch status {
        case "pending": return "待确认"
        case "linked": return "已关联"
        case "declined": return "已拒绝"
        case "cancelled": return "已取消"
        case "failed": return "失败"
        default: return status
        }
    }
}

struct CodeHandoffRequestCard: View {
    let info: CodeHandoffRequestInfo
    let onDecline: () async -> Bool

    @State private var isSubmitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.right.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(BoardTheme.accent)
                Text("移交会话至 \(info.acceptedLabel ?? info.label ?? "远程环境")")
                    .font(BoardFont.sans(14, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer(minLength: 4)
                Text(statusText(info.status))
                    .font(BoardFont.sans(11.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(ClaudePalette.composerPlusFill, in: Capsule())
            }
            if let prompt = info.continuationPrompt, !prompt.isEmpty {
                Text(prompt)
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.mutedInk)
                    .lineLimit(4)
            }
            if info.status == "pending" {
                HStack(spacing: 10) {
                    Text("请在 Mac 端 T3 确认移交，或在此拒绝。")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                    Button {
                        ClaudeHaptics.impact()
                        Task {
                            isSubmitting = true
                            _ = await onDecline()
                            isSubmitting = false
                        }
                    } label: {
                        Text("拒绝")
                            .font(BoardFont.sans(13, weight: .medium))
                            .foregroundStyle(ClaudePalette.ink)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(ClaudePalette.composerPlusFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isSubmitting)
                }
            }
        }
        .padding(14)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(ClaudePalette.border.opacity(0.75), lineWidth: 0.8)
        )
    }

    private func statusText(_ status: String) -> String {
        switch status {
        case "pending": return "待移交"
        case "accepted", "completed": return "已移交"
        case "declined": return "已拒绝"
        case "cancelled": return "已取消"
        case "failed": return "失败"
        default: return status
        }
    }
}
