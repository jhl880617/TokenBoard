import SwiftUI
import UIKit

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
    var compact: Bool = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let baseColor = ClaudePalette.canvas
        Group {
            if reduceTransparency {
                baseColor
            } else if compact {
                // 无标题顶栏对齐 ChatGPT：仅状态栏至按钮上沿极薄渐隐，不糊白按钮下方正文。
                LinearGradient(
                    stops: [
                        .init(color: baseColor.opacity(0.92), location: 0.0),
                        .init(color: baseColor.opacity(0.76), location: 0.45),
                        .init(color: baseColor.opacity(0.28), location: 0.78),
                        .init(color: baseColor.opacity(0.0), location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                LinearGradient(
                    stops: [
                        .init(color: baseColor.opacity(1.0), location: 0.0),
                        .init(color: baseColor.opacity(1.0), location: 0.64),
                        .init(color: baseColor.opacity(0.95), location: 0.78),
                        .init(color: baseColor.opacity(0.62), location: 0.89),
                        .init(color: baseColor.opacity(0.20), location: 0.96),
                        .init(color: baseColor.opacity(0.0), location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
        .accessibilityHidden(true)
    }
}

/// 渐进式底栏渐变遮罩（配合 iOS 26 原生 `.safeAreaBar(edge: .bottom)` 与 `.scrollEdgeEffectStyle(.soft, for: .bottom)` 使用）。
/// 向上延展柔和渐隐过渡区，保证底部 Dock 图标清晰不与滚动内容打架，同时避免 Material 材质在深浅色模式产生灰雾横带。
struct ClaudeProgressiveDockBlur: View {
    var extendsUpward: Bool = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let baseColor = ClaudePalette.canvas
        Group {
            if reduceTransparency {
                baseColor
            } else if extendsUpward {
                LinearGradient(
                    stops: [
                        .init(color: baseColor.opacity(0.0), location: 0.0),
                        .init(color: baseColor.opacity(0.18), location: 0.22),
                        .init(color: baseColor.opacity(0.56), location: 0.45),
                        .init(color: baseColor.opacity(0.84), location: 0.68),
                        .init(color: baseColor.opacity(0.95), location: 0.86),
                        .init(color: baseColor.opacity(1.0), location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                LinearGradient(
                    stops: [
                        .init(color: baseColor.opacity(0.0), location: 0.0),
                        .init(color: baseColor.opacity(0.55), location: 0.28),
                        .init(color: baseColor.opacity(0.88), location: 0.65),
                        .init(color: baseColor.opacity(1.0), location: 1.0)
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
            .appSheetNavigationInset()
    }
}

enum AppSheetLayout {
    static let headerTopInset: CGFloat = 28
}

extension View {
    /// 仅用于系统导航栏。自定义顶栏直接使用 headerTopInset，二者不叠加。
    func appSheetNavigationInset() -> some View {
        background(SheetHeaderTopInsetConfigurator(topInset: AppSheetLayout.headerTopInset))
    }
}

/// 大圆角（56pt）Modal Sheet 内，系统默认导航栏顶边距按小圆角计算，会导致关闭/更多按钮紧贴圆弧。
/// 在 SwiftUI `.sheet { NavigationStack { ... } }` 中，`UINavigationBar` 依据 `navigationController.view.safeAreaInsets.top`
/// 定位，而该安全区由外层 Sheet 宿主控制器（`nav.parent` / 呈现根控制器）传入；设在 `nav.additionalSafeAreaInsets.top`
/// 只会下推子内容而不下移导航栏本身。此处向上定位到 Sheet 根控制器施加顶部安全区留白，不影响全屏 Push 页面。
private struct SheetHeaderTopInsetConfigurator: UIViewControllerRepresentable {
    let topInset: CGFloat

    func makeUIViewController(context: Context) -> Controller {
        Controller(topInset: topInset)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.topInset = topInset
        controller.applyIfSheet()
    }

    final class Controller: UIViewController {
        var topInset: CGFloat

        init(topInset: CGFloat) {
            self.topInset = topInset
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            applyIfSheet()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            applyIfSheet()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            applyIfSheet()
        }

        func applyIfSheet() {
            guard let nav = navigationController else { return }
            // 向上查找真正的 Sheet 呈现根控制器（SwiftUI Sheet 通常由 PresentationHostingController 包裹 NavigationStack）。
            var sheetRoot: UIViewController?
            var cursor: UIViewController? = nav
            while let current = cursor {
                let isModalSheet = current.sheetPresentationController != nil
                    || (current.presentingViewController != nil
                        && current.modalPresentationStyle != .fullScreen
                        && current.modalPresentationStyle != .overFullScreen)
                if isModalSheet {
                    sheetRoot = current
                }
                cursor = current.parent
            }
            guard let sheetRoot else { return }
            if sheetRoot !== nav {
                if abs(nav.additionalSafeAreaInsets.top) > 0.5 {
                    nav.additionalSafeAreaInsets.top = 0
                }
                if abs(sheetRoot.additionalSafeAreaInsets.top - topInset) > 0.5 {
                    sheetRoot.additionalSafeAreaInsets.top = topInset
                    sheetRoot.view.setNeedsLayout()
                }
            } else {
                if abs(nav.additionalSafeAreaInsets.top - topInset) > 0.5 {
                    nav.additionalSafeAreaInsets.top = topInset
                }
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
