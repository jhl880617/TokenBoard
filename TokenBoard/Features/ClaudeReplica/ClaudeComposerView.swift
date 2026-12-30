import SwiftUI
import UIKit

enum ComposerAttachmentSource {
    case camera, photos, files
}

extension View {
    // 等待系统菜单和键盘退出。切换会话或离开输入框时取消尚未执行的请求。
    func attachmentPresentation(
        _ request: Binding<ComposerAttachmentSource?>,
        present: @escaping @MainActor (ComposerAttachmentSource) -> Void
    ) -> some View {
        task(id: request.wrappedValue) { @MainActor in
            guard let source = request.wrappedValue else { return }
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled, request.wrappedValue == source else { return }
            request.wrappedValue = nil
            present(source)
        }
        .onDisappear { request.wrappedValue = nil }
    }
}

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
    /// 发送按钮左侧的可选辅助按钮（如语音输入麦克风）。
    var voiceAccessory: AnyView? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let controlSize: CGFloat = 36
    private let hitTargetSize: CGFloat = 44
    private let controlInset: CGFloat = 4
    private let visualInset: CGFloat = 8
    private let composerCornerRadius: CGFloat = ClaudeRadius.composer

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
            .padding(.leading, isExpanded ? 16 : visualInset + controlSize + 10)
            .padding(.trailing, isExpanded ? 16 : visualInset + controlSize + 10)
            .padding(.top, isExpanded ? 14 : 0)
            .padding(.bottom, isExpanded ? hitTargetSize + controlInset + 10 : 0)
            .frame(minHeight: isExpanded ? 100 : hitTargetSize + 2 * controlInset)
            .background {
                Color.clear
                    .contentShape(RoundedRectangle(cornerRadius: composerCornerRadius, style: .continuous))
                    .onTapGesture { isFocused = true }
                    .accessibilityHidden(true)
            }
            .overlay(alignment: .bottom) {
                HStack(spacing: 4) {
                    plusButton
                    modelPill
                        .opacity(isExpanded ? 1 : 0)
                        .scaleEffect(isExpanded ? 1 : 0.92, anchor: .leading)
                        .allowsHitTesting(isExpanded)
                        .accessibilityHidden(!isExpanded)
                    Spacer(minLength: 0)
                    if isExpanded {
                        ClaudeContextUsageLabel(tokens: contextTokens, window: contextWindow)
                            .padding(.trailing, 4)
                            .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    }
                    if let voiceAccessory {
                        voiceAccessory
                    }
                    sendOrStopButton
                }
                .padding(controlInset)
            }
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: composerCornerRadius, style: .continuous))
            .padding(.horizontal, isExpanded ? 10 : 16)
            .padding(.top, 4)
            .padding(.bottom, isExpanded ? 8 : 6)
            .animation(reduceMotion ? nil : ClaudeMotion.standard, value: isExpanded)
    }

    // MARK: - Input

    private var inputField: some View {
        TextField(
            "",
            text: $draft,
            prompt: Text(isExpanded ? "与助手对话" : "发消息")
                .font(BoardFont.sans(ClaudeChatTypography.composerSize))
                .foregroundStyle(ClaudePalette.placeholderInk),
            axis: .vertical
        )
        .font(BoardFont.sans(ClaudeChatTypography.composerSize))
        .foregroundStyle(ClaudePalette.ink)
        .tint(ClaudePalette.iconInk)
        .lineLimit(1...6)
        .focused($isFocused)
        .disabled(inputDisabled)
        .accessibilityLabel(isExpanded ? "与助手对话" : "发消息")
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
            .background(Capsule(style: .continuous).fill(ClaudePalette.composerControlFill))
            .overlay(Capsule(style: .continuous).strokeBorder(ClaudePalette.composerControlBorder.opacity(0.65), lineWidth: 0.5))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(ClaudePressButtonStyle(scale: 0.96))
        .accessibilityLabel(thinkingLabel.isEmpty ? modelLabel : "\(modelLabel)，思考强度\(thinkingLabel)")
        .accessibilityHint(thinkingLabel.isEmpty ? "切换模型" : "切换模型与思考强度")
    }

    // MARK: - Buttons

    private var plusButton: some View {
        Menu {
            if let additionalInputActions {
                additionalInputActions
            }
        } label: {
            ZStack {
                Circle()
                    .fill(ClaudePalette.composerControlFill)
                    .overlay(Circle().strokeBorder(ClaudePalette.composerControlBorder.opacity(0.65), lineWidth: 0.5))
                ClaudePlusIcon(color: ClaudePalette.iconInk, size: ClaudeGlyph.Size.control)
            }
            .frame(width: controlSize, height: controlSize)
            .frame(width: hitTargetSize, height: hitTargetSize)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .tint(ClaudePalette.iconInk)
        .accessibilityLabel("更多输入操作")
        .disabled(inputDisabled || additionalInputActions == nil)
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
            .frame(width: hitTargetSize, height: hitTargetSize)
            .contentShape(Circle())
        }
        .buttonStyle(ClaudePressButtonStyle(scale: 0.92))
        .disabled(!canSendOrStop)
        .accessibilityLabel(showsStop ? "停止生成" : (prefersPendingQueueIcon ? "加入等待发送" : (steering ? "引导当前生成" : "发送消息")))
        .overlay {
            if !canSendOrStop {
                // 禁用样式由共用徽章绘制，避免系统再次降低箭头对比度。
                sendBadge(stopping: false)
                    .frame(width: controlSize, height: controlSize)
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
        let isActive = stopping || canSend
        let iconColor = isActive ? ClaudePalette.canvas : ClaudePalette.disabledSendArrow
        let iconState = stopping ? 3 : (prefersPendingQueueIcon && canSend ? 2 : (steering ? 1 : 0))
        return ZStack {
            // 对齐新版 Claude 单色克制体系：激活态使用深墨黑圆盘，禁用态使用干净中性浅灰。
            Circle().fill(isActive ? ClaudePalette.heroDark : ClaudePalette.disabledSendFill)
            Group {
                if stopping {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(iconColor)
                        .frame(width: 11, height: 11)
                } else if prefersPendingQueueIcon && canSend {
                    ClaudeGlyph.queue.sized(20)
                        .foregroundStyle(iconColor)
                } else if steering {
                    ClaudeGlyph.steer.sized(20)
                        .foregroundStyle(iconColor)
                } else {
                    ClaudeGlyph.send.sized(20)
                        .foregroundStyle(iconColor)
                }
            }
            .id(iconState)
            .transition(.familyMorph)
        }
        .compositingGroup()
        .animation(FamilySpring.resolve(FamilySpring.morph, reduceMotion: reduceMotion), value: isActive)
        .animation(FamilySpring.resolve(FamilySpring.morph, reduceMotion: reduceMotion), value: iconState)
    }
}
