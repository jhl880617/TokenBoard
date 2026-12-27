import SwiftUI

/// ChatGPT 式顶栏：左圆形液态玻璃按钮 + 居中标题 + 右圆形液态玻璃按钮。
/// 用于所有「顶部有标题文字」的页面；对话页这类无居中标题的保持原样。
struct AppTitledHeaderBar<Leading: View, Trailing: View>: View {
    let title: String
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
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
        .padding(.top, 16)
        .padding(.bottom, 10)
        .background {
            ClaudeProgressiveHeaderBlur()
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
        }
    }
}

/// 渐进式顶栏渐变遮罩（配合 iOS 26 原生 `.scrollEdgeEffectStyle(.soft, for: .top)` 使用）。
/// 不叠加 `.ultraThinMaterial`，避免深色/浅色模式、降低透明度、降低白点值或增强对比度下 Material 材质自带的亮度/色偏在画布顶部产生灰雾横带。
struct ClaudeProgressiveHeaderBlur: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Group {
            if reduceTransparency {
                ClaudePalette.canvas
            } else {
                LinearGradient(
                    stops: [
                        .init(color: ClaudePalette.canvas.opacity(1.0), location: 0.0),
                        .init(color: ClaudePalette.canvas.opacity(0.98), location: 0.56),
                        .init(color: ClaudePalette.canvas.opacity(0.90), location: 0.72),
                        .init(color: ClaudePalette.canvas.opacity(0.56), location: 0.84),
                        .init(color: ClaudePalette.canvas.opacity(0.20), location: 0.93),
                        .init(color: ClaudePalette.canvas.opacity(0.0), location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
        .accessibilityHidden(true)
    }
}

/// 顶栏圆形图标按钮：置于原生 iOS 26 `ToolbarItem` 内，由系统自动提供单层液态玻璃与跨页 morphing 动效。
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
        }
        .accessibilityLabel(label)
    }
}

/// 顶栏右侧的确认按钮（✓ / 载入中），置于原生 iOS 26 `ToolbarItem` 内。
struct AppHeaderSaveButton: View {
    let label: String
    let canSave: Bool
    var saving: Bool = false
    let action: () -> Void

    var body: some View {
        let active = canSave || saving
        let button = Button {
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
        }
        .disabled(!canSave || saving)
        .accessibilityLabel(label)

        if active {
            button
                .buttonStyle(.borderedProminent)
                .tint(ClaudePalette.ink)
        } else {
            button
        }
    }
}

private struct AppTitledHeaderModifier<Trailing: View>: ViewModifier {
    let title: String
    let onLeading: (() -> Void)?
    let leadingLabel: String
    let leadingGlyph: ClaudeGlyph
    let showsTrailing: Bool
    @ViewBuilder let trailing: () -> Trailing
    @Environment(\.dismiss) private var dismiss
    @Environment(\.claudeDockVisibility) private var dockVisibility
    @State private var backToken = UUID()

    func body(content: Content) -> some View {
        content
            .scrollEdgeEffectStyle(.soft, for: .top)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(true)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        ClaudeHaptics.impact()
                        if let onLeading { onLeading() } else { dismiss() }
                    } label: {
                        leadingGlyph.sized(ClaudeGlyph.Size.control)
                            .foregroundStyle(ClaudePalette.iconInk)
                    }
                    .accessibilityLabel(leadingLabel)
                }
                if Trailing.self != EmptyView.self && showsTrailing {
                    ToolbarItem(placement: .topBarTrailing) {
                        trailing()
                    }
                }
            }
            .onAppear {
                if leadingGlyph == .back {
                    dockVisibility?.registerBackButton(backToken)
                }
            }
            .onDisappear {
                dockVisibility?.unregisterBackButton(backToken)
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
        showsTrailing: Bool = true,
        @ViewBuilder trailing: @escaping () -> some View
    ) -> some View {
        modifier(AppTitledHeaderModifier(
            title: title,
            onLeading: onLeading,
            leadingLabel: leadingLabel,
            leadingGlyph: leadingGlyph,
            showsTrailing: showsTrailing,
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
