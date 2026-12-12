import SwiftUI

/// ChatGPT 式顶栏：左圆形按钮 + 居中标题 + 右圆形按钮，背景是柔和的毛玻璃。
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
                .padding(.horizontal, 60)
            HStack(spacing: 12) {
                leading()
                Spacer(minLength: 0)
                trailing()
            }
        }
        .frame(height: 52)
        .padding(.horizontal, 16)
        .background {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                ClaudePalette.canvas.opacity(0.86)
            }
            .ignoresSafeArea(edges: .top)
        }
    }
}

/// 44pt 圆形图标按钮，ChatGPT 顶栏的统一控件尺寸。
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
                .background(Circle().fill(ClaudePalette.canvas))
                .overlay(Circle().strokeBorder(ClaudePalette.separator.opacity(0.9), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.06), radius: 5, y: 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// 顶栏右侧的圆形确认按钮（✓ / 载入中），与左侧圆形按钮同尺寸。
struct AppHeaderSaveButton: View {
    let label: String
    let canSave: Bool
    var saving: Bool = false
    let action: () -> Void

    var body: some View {
        Button {
            ClaudeHaptics.impact()
            action()
        } label: {
            Group {
                if saving {
                    ProgressView().controlSize(.small)
                } else {
                    ClaudeGlyph.check.sized(ClaudeGlyph.Size.control)
                }
            }
            .foregroundStyle(canSave ? ClaudePalette.iconInk : ClaudePalette.mutedInk)
            .frame(width: 44, height: 44)
            .background(Circle().fill(ClaudePalette.canvas))
            .overlay(Circle().strokeBorder(ClaudePalette.separator.opacity(0.9), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.06), radius: 5, y: 1)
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

    /// 无右侧按钮的版本。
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
