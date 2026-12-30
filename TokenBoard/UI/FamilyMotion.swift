import SwiftUI

/// 全 App 统一的 Family 动效语言（参考 Open UI · Family 64 条交互体系）：
/// 核心原则：克制物理弹簧 + 原位形变（Morph）+ 连续上下文过渡（Contextual Continuity）。
/// 全链路尊重系统「减弱动态效果（Reduce Motion）」。
enum FamilySpring {
    /// 按钮文字/图标原位形变、状态胶囊收放（Family 1777756738 / 1038973268）
    static let morph = Animation.spring(response: 0.34, dampingFraction: 0.86)
    /// 数字翻牌滚动、进度条与图表柱体弹性补间（Family 1940261900 / 1098358670）
    static let number = Animation.spring(response: 0.32, dampingFraction: 0.88)
    /// 动态高度抽屉、弹层菜单与上下文状态容器伸缩（Family 1138593296 / 1205715542）
    static let tray = Animation.spring(response: 0.36, dampingFraction: 0.86)
    /// 卡片与主要按钮物理按压微缩阻尼（Family 1185122968）
    static let press = Animation.spring(response: 0.22, dampingFraction: 0.82)
    /// 列表筛选、排序、置顶/归档连续重排（Family 1336465393）
    static let list = Animation.spring(response: 0.35, dampingFraction: 0.86)

    static func resolve(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }
}

/// Family Stealth Mode Shimmer（参考 Open UI 1797695740）：
/// 切换隐私隐藏（hideAmounts）时，敏感数字做柔和交叉缩放/模糊过渡，并掠过一道轻克制流光。
struct FamilyStealthModifier: ViewModifier {
    let isHidden: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var shimmerPhase: CGFloat = -1.2
    @State private var blurPulse: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .contentTransition(.numericText())
            .blur(radius: reduceMotion ? 0 : blurPulse)
            .overlay {
                if !reduceMotion && shimmerPhase > -1.1 && shimmerPhase < 1.3 {
                    GeometryReader { proxy in
                        let width = max(proxy.size.width, 32)
                        LinearGradient(
                            colors: [
                                .clear,
                                (colorScheme == .dark ? Color.white : Color.white).opacity(colorScheme == .dark ? 0.55 : 0.78),
                                .clear,
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .frame(width: max(28, width * 0.45))
                        .offset(x: shimmerPhase * width)
                    }
                    .mask(content)
                    .allowsHitTesting(false)
                }
            }
            .animation(FamilySpring.resolve(FamilySpring.number, reduceMotion: reduceMotion), value: isHidden)
            .onChange(of: isHidden) { _, _ in
                guard !reduceMotion else { return }
                triggerStealthSweep()
            }
    }

    private func triggerStealthSweep() {
        blurPulse = 2.6
        shimmerPhase = -0.8
        withAnimation(.easeOut(duration: 0.24)) {
            blurPulse = 0
        }
        withAnimation(.easeInOut(duration: 0.48)) {
            shimmerPhase = 1.35
        }
    }
}

/// Family Card Press Style（参考 Open UI 1185122968）：
/// 统一全 App 卡片按压阻尼微缩反馈，不与 ScrollView 拖拽手势冲突。
struct FamilyCardPressStyle: ButtonStyle {
    var scale: CGFloat = 0.975
    var pressedOpacity: Double = 0.92

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1)
            .opacity(configuration.isPressed ? pressedOpacity : 1)
            .animation(FamilySpring.resolve(FamilySpring.press, reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

extension AnyTransition {
    /// Family 原位内容形变转场：用于状态文案、图标与动态抽屉内容无缝切换。
    static var familyMorph: AnyTransition {
        .asymmetric(
            insertion: .scale(scale: 0.88).combined(with: .opacity),
            removal: .scale(scale: 0.92).combined(with: .opacity)
        )
    }

    /// Family 动态弹层/抽屉锚点转场：从底部或触发点弹性展开收起。
    static func familyTray(anchor: UnitPoint = .bottom) -> AnyTransition {
        .asymmetric(
            insertion: .scale(scale: 0.92, anchor: anchor).combined(with: .opacity),
            removal: .scale(scale: 0.95, anchor: anchor).combined(with: .opacity)
        )
    }
}

extension View {
    /// 敏感数字/金额隐私隐身流光过渡（Family Stealth Mode Shimmer）。
    func familyStealth(hidden: Bool) -> some View {
        modifier(FamilyStealthModifier(isHidden: hidden))
    }

    /// 数值变化时启用 Family 滚动翻牌过渡（Fluid Number Transition）。
    func familyNumeric<V: Equatable>(value: V, reduceMotion: Bool = false) -> some View {
        self
            .monospacedDigit()
            .contentTransition(.numericText())
            .animation(FamilySpring.resolve(FamilySpring.number, reduceMotion: reduceMotion), value: value)
    }
}
