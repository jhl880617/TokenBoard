import SwiftUI
import UIKit

struct ClaudeComposerView: View {
    @Binding var draft: String
    var isStreaming: Bool
    var allowsSending = true
    var hasAttachments = false
    var allowsSteering = false
    var inputDisabled = false
    var additionalInputActions: AnyView?
    var forceExpanded: Bool = false
    var modelLabel: String = "默认模型"
    var thinkingLabel: String = ClaudeThinkingEffort.low.title
    var contextTokens: Int? = nil
    var contextWindow: Int? = nil
    @FocusState.Binding var isFocused: Bool
    var onCancelEdit: (() -> Void)?
    var onInputFrameChange: (CGRect) -> Void = { _ in }
    var onSelectThinking: () -> Void = {}
    var onSend: () -> Void
    var onStop: () -> Void
    /// 运行时长按发送键的备用动作：排队等这一轮结束再发。
    var onQueueSend: (() -> Void)? = nil
    /// 未连接、断网或附件尚未上传完成时，把发送按钮图标切换为等待发送（archive-arrow-up）。
    var prefersPendingQueueIcon = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let controlSize: CGFloat = 36
    private let controlInset: CGFloat = 8

    private var hasText: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isExpanded: Bool {
        isFocused || !draft.isEmpty || forceExpanded || onCancelEdit != nil
    }

    private var canSend: Bool { allowsSending && (hasText || hasAttachments) }
    private var showsStop: Bool { isStreaming && (!allowsSteering || !canSend) }
    private var canSendOrStop: Bool { canSend || showsStop }
    /// 运行中还能发送时是「插话」，图标换成折返箭头，和 T3 一样。
    private var steering: Bool { isStreaming && !showsStop && canSend }

    var body: some View {
        // 焦点切换时保留输入框和按钮实例，让它们随同一个玻璃表面移动。
        VStack(alignment: .leading, spacing: 8) {
            if let onCancelEdit {
                HStack {
                    Label("正在编辑消息", image: "ClaudeIconRename")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .padding(.leading, 10)
                    Spacer()
                    Button(action: onCancelEdit) {
                        ClaudeGlyph.close.sized(13)
                            .foregroundStyle(ClaudePalette.iconInk)
                            .frame(width: 44, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消编辑")
                }
                .background(ClaudePalette.composerPlusFill, in: .rect(cornerRadius: 12))
            }
            inputField
        }
            .padding(.leading, isExpanded ? 12 : controlInset + controlSize + 12)
            .padding(.trailing, isExpanded ? 12 : controlInset + controlSize + 8)
            .padding(.top, isExpanded ? 13 : 0)
            .padding(.bottom, isExpanded ? controlSize + controlInset + 15 : 0)
            .frame(minHeight: isExpanded ? 96 : controlSize + 2 * controlInset)
            .background {
                Color.clear
                    .contentShape(.rect(cornerRadius: 26))
                    .onTapGesture { isFocused = true }
                    .accessibilityHidden(true)
            }
            .overlay(alignment: .bottom) {
                HStack(spacing: 8) {
                    plusButton
                    modelPill
                        .opacity(isExpanded ? 1 : 0)
                        .allowsHitTesting(isExpanded)
                        .accessibilityHidden(!isExpanded)
                    Spacer(minLength: 0)
                    ClaudeContextUsageLabel(tokens: contextTokens, window: contextWindow)
                    sendOrStopButton
                }
                .padding(controlInset)
            }
            .glassEffect(.regular, in: .rect(cornerRadius: 26))
            .padding(.horizontal, isExpanded ? 8 : 16)
            .padding(.top, 4)
            .padding(.bottom, isExpanded ? 8 : 6)
            .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: isExpanded)
    }

    // MARK: - Input

    private var inputField: some View {
        TextField(
            "",
            text: $draft,
            prompt: Text(isExpanded ? "与助手对话" : "发消息")
                .font(BoardFont.sans(ClaudeChatTypography.bodySize))
                .foregroundStyle(ClaudePalette.placeholderInk),
            axis: .vertical
        )
        .font(BoardFont.sans(ClaudeChatTypography.bodySize))
        .foregroundStyle(ClaudePalette.ink)
        .tint(ClaudePalette.iconInk)
        .lineLimit(1...6)
        .focused($isFocused)
        .disabled(inputDisabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("claude-chat"))
        } action: { frame in
            onInputFrameChange(frame)
        }
    }

    // MARK: - Model Pill

    private var modelPill: some View {
        Button {
            onSelectThinking()
        } label: {
            HStack(spacing: 6) {
                Text(modelLabel)
                    .foregroundStyle(ClaudePalette.ink)
                if !thinkingLabel.isEmpty {
                    Text(thinkingLabel)
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
            }
            .font(BoardFont.sans(14))
            .lineLimit(1)
            .padding(.horizontal, 14)
            .frame(height: controlSize)
            .background(Capsule(style: .continuous).fill(ClaudePalette.composerPlusFill))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(thinkingLabel.isEmpty ? modelLabel : "\(modelLabel)，思考强度\(thinkingLabel)")
        .accessibilityHint(thinkingLabel.isEmpty ? "切换模型" : "切换模型与思考强度")
    }

    // MARK: - Buttons

    private var plusButton: some View {
        Menu {
            if let additionalInputActions {
                additionalInputActions
                Divider()
            }
            Button {
                if let text = UIPasteboard.general.string, !text.isEmpty {
                    if draft.isEmpty {
                        draft = text
                    } else {
                        draft += "\n" + text
                    }
                    isFocused = true
                }
            } label: {
                Label("粘贴剪贴板文本", image: "ClaudeIconClipboard")
            }

            Button {
                let snippet = "\n```\n\n```"
                draft = draft.isEmpty ? "```\n\n```" : draft + snippet
                isFocused = true
            } label: {
                Label("插入代码块片段", image: "ClaudeIconCodeBlock")
            }
        } label: {
            ZStack {
                Circle().fill(ClaudePalette.composerPlusFill)
                ClaudePlusIcon(color: ClaudePalette.iconInk, size: ClaudeGlyph.Size.control)
            }
            .frame(width: controlSize, height: controlSize)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .tint(ClaudePalette.iconInk)
        .accessibilityLabel("更多输入操作")
        .disabled(inputDisabled)
    }

    private var sendOrStopButton: some View {
        Button {
            if showsStop {
                onStop()
            } else if canSend {
                onSend()
            }
        } label: {
            Group {
                if canSendOrStop {
                    sendBadge(stopping: showsStop)
                } else {
                    Color.clear
                }
            }
            .frame(width: controlSize, height: controlSize)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canSendOrStop)
        .accessibilityLabel(showsStop ? "停止生成" : (prefersPendingQueueIcon ? "加入等待发送" : (steering ? "引导当前生成" : "发送消息")))
        .overlay {
            if !canSendOrStop {
                // 禁用样式由共用徽章绘制，避免系统再次降低箭头对比度。
                sendBadge(stopping: false)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .contextMenu {
            if isStreaming, !showsStop, canSend, let onQueueSend {
                Button {
                    onQueueSend()
                } label: {
                    Label("排队发送", image: "CodeMenuQueue")
                }
            }
        }
    }

    private func sendBadge(stopping: Bool) -> some View {
        ZStack {
            // 发送、引导、等待发送与停止统一主色，细线矢量图标风格一致。
            Circle().fill((stopping || canSend) ? BoardTheme.accent : ClaudePalette.disabledSendFill)
            if stopping {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(Color.white)
                    .frame(width: 11, height: 11)
            } else if prefersPendingQueueIcon && canSend {
                ClaudeGlyph.queue.sized(20)
                    .foregroundStyle(Color.white)
            } else if steering {
                ClaudeGlyph.steer.sized(20)
                    .foregroundStyle(Color.white)
            } else {
                ClaudeGlyph.send.sized(20)
                    .foregroundStyle(Color.white)
            }
        }
        .compositingGroup()
    }
}
