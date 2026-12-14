import SwiftUI

/// ChatGPT 式顶栏：左圆形液态玻璃按钮 + 居中标题 + 右圆形液态玻璃按钮。
/// 用于所有「顶部有标题文字」的页面；对话页这类无居中标题的保持原样。
struct AppTitledHeaderBar<Leading: View, Trailing: View>: View {
    let title: String
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing
    @State private var topDeficit: CGFloat = 0

    private var resolvedTopPadding: CGFloat {
        topDeficit > 0.5 ? max(16, topDeficit + 4) : 16
    }

    var body: some View {
        ZStack(alignment: .top) {
            ClaudeTopClearanceProbe { deficit in
                if abs(topDeficit - deficit) > 0.5 {
                    topDeficit = deficit
                }
            }
            .frame(height: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            ZStack {
                Text(title)
                    .font(BoardFont.sans(17, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(1)
                    .padding(.horizontal, 68)
                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        leading()
                        Spacer(minLength: 0)
                        trailing()
                    }
                }
            }
            .frame(height: 44)
            .padding(.horizontal, 16)
            .padding(.top, resolvedTopPadding)
            .padding(.bottom, 10)
        }
        .background {
            ClaudeProgressiveHeaderBlur()
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
        }
    }
}

/// 渐进式顶栏模糊背景（对齐 iOS 26 ChatGPT / Gemini：顶部柔和模糊 + 轻微画布渐变过渡，避免硬切实色遮挡）。
struct ClaudeProgressiveHeaderBlur: View {
    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .white, location: 0),
                            .init(color: .white, location: 0.58),
                            .init(color: .white.opacity(0.65), location: 0.78),
                            .init(color: .clear, location: 1)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            LinearGradient(
                stops: [
                    .init(color: ClaudePalette.canvas.opacity(0.88), location: 0),
                    .init(color: ClaudePalette.canvas.opacity(0.55), location: 0.58),
                    .init(color: ClaudePalette.canvas.opacity(0.18), location: 0.82),
                    .init(color: ClaudePalette.canvas.opacity(0), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .accessibilityHidden(true)
    }
}

/// 44pt 圆形液态玻璃图标按钮，与系统原生顶栏控件尺寸与材质统一。
struct AppHeaderCircleButton: View {
    let glyph: ClaudeGlyph
    let label: String
    var tint: Color = ClaudePalette.iconInk
    let action: () -> Void

    var body: some View {
        Button {
            ClaudeHaptics.impact()
            action()
        } label: {
            glyph.sized(ClaudeGlyph.Size.control)
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .glassEffect(.regular.interactive(), in: .circle)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// 顶栏右侧的圆形液态玻璃确认按钮（✓ / 载入中），与左侧圆形按钮同尺寸。
struct AppHeaderSaveButton: View {
    let label: String
    let canSave: Bool
    var saving: Bool = false
    let action: () -> Void

    var body: some View {
        let active = canSave || saving
        Button {
            ClaudeHaptics.impact()
            action()
        } label: {
            Group {
                if saving {
                    ProgressView()
                        .controlSize(.small)
                        .tint(ClaudePalette.canvas)
                } else {
                    ClaudeGlyph.check.sized(ClaudeGlyph.Size.control)
                        .foregroundStyle(active ? ClaudePalette.canvas : ClaudePalette.placeholderInk.opacity(0.65))
                }
            }
            .frame(width: 44, height: 44)
            .glassEffect(
                active ? .regular.tint(ClaudePalette.ink).interactive() : .regular,
                in: .circle
            )
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canSave || saving)
        .accessibilityLabel(label)
    }
}

private struct AppTitledHeaderModifier<Trailing: View>: ViewModifier {
    let title: String
    let onLeading: (() -> Void)?
    let leadingLabel: String
    let leadingGlyph: ClaudeGlyph
    @ViewBuilder let trailing: () -> Trailing
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .claudeSafeAreaGuard(edges: .bottom)
            .scrollEdgeEffectStyle(.soft, for: .top)
            .background(ClaudeInteractivePopEnabler(enabled: true))
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) {
                AppTitledHeaderBar(title: title) {
                    AppHeaderCircleButton(glyph: leadingGlyph, label: leadingLabel) {
                        if let onLeading { onLeading() } else { dismiss() }
                    }
                } trailing: {
                    trailing()
                }
            }
    }
}

extension View {
    /// 把系统导航栏换成 ChatGPT 式标题栏；`trailing` 放右侧圆形按钮。
    func appTitledHeader(
        _ title: String,
        onLeading: (() -> Void)? = nil,
        leadingLabel: String = "关闭",
        leadingGlyph: ClaudeGlyph = .close,
        @ViewBuilder trailing: @escaping () -> some View
    ) -> some View {
        modifier(AppTitledHeaderModifier(
            title: title,
            onLeading: onLeading,
            leadingLabel: leadingLabel,
            leadingGlyph: leadingGlyph,
            trailing: trailing
        ))
    }

    /// 无右侧按钮的版本；`leadingGlyph` 传 `.back` 时即「返回」样式。
    func appTitledHeader(
        _ title: String,
        onLeading: (() -> Void)? = nil,
        leadingLabel: String = "关闭",
        leadingGlyph: ClaudeGlyph = .close
    ) -> some View {
        appTitledHeader(title, onLeading: onLeading, leadingLabel: leadingLabel, leadingGlyph: leadingGlyph) {
            EmptyView()
        }
    }
}
