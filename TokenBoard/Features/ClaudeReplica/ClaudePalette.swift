import SafariServices
import SwiftUI
import UIKit

/// Claude iOS 复刻界面实测配色与基础图形组件。
enum ClaudePalette {
    static let paneCornerRadius = ClaudeRadius.pane
    static let sidebarFadeDistance: CGFloat = 16
    static let canvas = adaptive(0xFFFFFF, 0x1C1C1B)
    static let groupedBackground = BoardTheme.background
    static let usageChartTrack = adaptive(0xE6E6E6, 0x353531)
    static let softCard = adaptive(0xF6F6F6, 0x262624)
    static let sidebar = adaptive(0xFFFFFF, 0x181817)
    static let searchBackground = adaptive(0xF6F6F6, 0x212120)
    static let searchField = adaptive(0xFAFAFA, 0x2D2D2B)
    static let searchFieldBorder = adaptive(0xE8E8E8, 0x41413D)
    static let surface = BoardTheme.card
    static let border = adaptive(0xECECEC, 0x45453F)
    static let ink = adaptive(0x181818, 0xF2F1ED)
    static let secondaryInk = adaptive(0x6B6B68, 0xA6A59E)
    static let tertiaryInk = adaptive(0x8E8E8A, 0x7E7C76)
    static let mutedInk = adaptive(0x5C5C5C, 0xC1BFB7)
    static let placeholderInk = adaptive(0xA3A39E, 0x66645F)
    static let linkInk = adaptive(0x1D68D8, 0x72AEFF)
    static let warmSand = adaptive(0xF3F3F3, 0x30302E)
    static let sidebarSelected = adaptive(0xF2F2F2, 0x333330)
    static let codeBackground = adaptive(0xF6F6F6, 0x1E1E1E)
    static let codeHeader = adaptive(0xEFEFEF, 0x2A2A28)
    static let destructive = Color(red: 0xC9 / 255.0, green: 0x4A / 255.0, blue: 0x38 / 255.0)
    static let statusGreen = Color(red: 0x2E / 255.0, green: 0x8B / 255.0, blue: 0x57 / 255.0)
    static let claudeCoral = Color(red: 0xD9 / 255.0, green: 0x77 / 255.0, blue: 0x57 / 255.0)

    // 1:1 像素校准色值（对齐新版 Claude 纯中性灰 + 纯白液态玻璃体系）
    static let iconInk = adaptive(0x1E1E1E, 0xF0EFEB)
    // 图标墨色只留一个：以前 composeInk/moreInk 各是一个近黑色，并排放着就看得出一深一浅。
    static let composeInk = iconInk
    static let moreInk = iconInk
    static let discDark = Color(red: 0x14 / 255.0, green: 0x14 / 255.0, blue: 0x13 / 255.0)         // #141413
    static let heroDark = adaptive(0x141413, 0xF2F1ED)
    static let composerBorder = adaptive(0xE6E6E6, 0x45433D)
    static let composerPlusFill = adaptive(0xF4F4F4, 0x353531)
    static let composerControlFill = adaptive(0xF2F2F0, 0x474742)
    static let composerControlBorder = adaptive(0xE4E4E0, 0x5C5C56)
    /// 进度条与数据轨未填充底轨色（在 surface #FFFFFF/#282826 与 softCard #F6F6F6/#262624 上均保持清晰对比度，严禁复用 composerPlusFill）。
    static let progressTrack = adaptive(0xE0E0DC, 0x3D3D39)
    static let progressTrackHighContrast = adaptive(0xCECECA, 0x4E4E49)
    static let segmentedSelection = adaptive(0xFFFFFF, 0x3C3C39)
    static let usagePeriodSelection = segmentedSelection
    static let disabledSendFill = adaptive(0xEBEBEB, 0x363633)
    static let disabledSendArrow = adaptive(0xA6A6A6, 0x787670)
    static let disabledSaveFill = adaptive(0x989896, 0x6E6E6C)
    static let disabledSaveCheck = adaptive(0x4B4B49, 0x262625)
    static let separator = BoardTheme.line

    static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255,
                alpha: 1
            )
        })
    }
}

/// 全 App 统一圆角阶梯（全部配合 `style: .continuous` 使用，消除零散圆角魔数）。
enum ClaudeRadius {
    /// 微型角标、行内缩略图
    static let xs: CGFloat = 8
    /// 代码块、行内提示卡、横幅、菜单项
    static let sm: CGFloat = 12
    /// 分组行、次级卡片、表单控件
    static let md: CGFloat = 16
    /// 重点卡片、项目卡、会话列表卡
    static let lg: CGFloat = 22
    /// 顶层 `boardCard` / `claudeCard` 容器
    static let card: CGFloat = 26
    /// 底部悬浮输入框玻璃胶囊
    static let composer: CGFloat = 27
    /// Sheet 弹窗统一顶部圆角
    static let sheet = pane
    /// 屏幕边缘推拉手势遮罩圆角（严格保持 56pt）
    static let pane: CGFloat = 56
}

/// 全 App 统一物理弹簧动效参数（消除零散定长 easeInOut 带来的网页感，支持可打断与速度继承）。
enum ClaudeMotion {
    /// 轻快微交互：按压反馈、复制成功、角标/图标切换
    static let quick = Animation.spring(response: 0.24, dampingFraction: 0.86)
    /// 干脆折叠/切换：工具卡展开、搜索条显隐、胶囊切换、错误条
    static let snappy = Animation.spring(response: 0.22, dampingFraction: 0.88)
    /// 标准布局过渡：输入框展开、页面/模式切换、内容重组
    static let standard = Animation.spring(response: 0.32, dampingFraction: 0.86)
    /// 柔和容器过渡：大面板、进度条、Sheet 内容、模态切换
    static let smooth = Animation.spring(response: 0.36, dampingFraction: 0.90)
    /// 手势跟随释放：侧栏抽屉、边缘返回、下拉关闭
    static let interactive = Animation.interactiveSpring(response: 0.30, dampingFraction: 0.84)
    /// 极轻内容浮现：流式正文完成操作栏、辅助提示淡入
    static let gentle = Animation.spring(response: 0.28, dampingFraction: 0.94)

    static func resolve(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }
}

/// 轻量化物理按压反馈（替代无反馈的 `.plain`，保留液态玻璃原生手感）。
struct ClaudePressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var scale: CGFloat = 0.96

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1)
            .opacity(configuration.isPressed ? 0.84 : 1)
            .animation(ClaudeMotion.resolve(ClaudeMotion.quick, reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

/// 分组设置行 / 列表行原生按压高亮（对标 iOS 26 / Claude 列表行的即时触控高亮反馈，不缩放卡片）。
struct ClaudeSettingsRowButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var cornerRadius: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                let fill = configuration.isPressed ? ClaudePalette.ink.opacity(0.065) : Color.clear
                if cornerRadius > 0 {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(fill)
                } else {
                    fill
                }
            }
            .animation(
                reduceMotion ? nil : (configuration.isPressed ? .linear(duration: 0.04) : ClaudeMotion.quick),
                value: configuration.isPressed
            )
    }
}

extension ButtonStyle where Self == ClaudePressButtonStyle {
    static var claudePress: ClaudePressButtonStyle { ClaudePressButtonStyle(scale: 0.96) }
    static var claudePressSubtle: ClaudePressButtonStyle { ClaudePressButtonStyle(scale: 0.98) }
    static var claudePressIcon: ClaudePressButtonStyle { ClaudePressButtonStyle(scale: 0.92) }
}

extension ButtonStyle where Self == ClaudeSettingsRowButtonStyle {
    static var claudeRow: ClaudeSettingsRowButtonStyle { ClaudeSettingsRowButtonStyle() }
    static func claudeRow(cornerRadius: CGFloat) -> ClaudeSettingsRowButtonStyle {
        ClaudeSettingsRowButtonStyle(cornerRadius: cornerRadius)
    }
}

/// 项目精选主题色板（深浅色自适应，用于项目列表、Dock 快捷菜单、侧栏与新建/编辑颜色选择）。
enum ClaudeProjectColor: String, CaseIterable, Identifiable, Codable, Sendable {
    case terracotta
    case blue
    case purple
    case berry
    case emerald
    case amber
    case slate

    var id: String { rawValue }

    var label: String {
        switch self {
        case .terracotta: "陶土橙"
        case .blue: "钴蓝"
        case .purple: "紫罗兰"
        case .berry: "莓果红"
        case .emerald: "松石绿"
        case .amber: "琥珀金"
        case .slate: "石板灰"
        }
    }

    var color: Color {
        switch self {
        case .terracotta: BoardTheme.accent
        case .blue: ClaudePalette.adaptive(0x3B72C9, 0x6296E8)
        case .purple: ClaudePalette.adaptive(0x6E57C7, 0x947EE8)
        case .berry: ClaudePalette.adaptive(0xAD4585, 0xCF6AA8)
        case .emerald: ClaudePalette.adaptive(0x389470, 0x52B58E)
        case .amber: ClaudePalette.adaptive(0xC98B2E, 0xE2A94B)
        case .slate: ClaudePalette.adaptive(0x646A73, 0x9198A2)
        }
    }

    static func fallback(for projectID: String) -> ClaudeProjectColor {
        let all = allCases
        let hash = projectID.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return all[abs(hash) % all.count]
    }
}

@MainActor
enum ClaudeHaptics {
    static let preferenceKey = "chatHapticsEnabled"

    private static let softGenerator = UIImpactFeedbackGenerator(style: .soft)
    private static let lightGenerator = UIImpactFeedbackGenerator(style: .light)
    private static let mediumGenerator = UIImpactFeedbackGenerator(style: .medium)
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let notificationGenerator = UINotificationFeedbackGenerator()

    private static var enabled: Bool {
        UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? true
    }

    static func prepare() {
        guard enabled else { return }
        lightGenerator.prepare()
        softGenerator.prepare()
        selectionGenerator.prepare()
    }

    static func impact() {
        guard enabled else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--claude-haptic-proof") {
            print("tokenboard.haptic.impact")
        }
        #endif
        lightGenerator.impactOccurred()
        lightGenerator.prepare()
    }

    /// 极轻触感：展开折叠、复制、轻辅助操作。
    static func soft(intensity: CGFloat = 0.65) {
        guard enabled else { return }
        softGenerator.impactOccurred(intensity: intensity)
        softGenerator.prepare()
    }

    /// 中等确认触感：发送消息、主按钮确认、审批提交。
    static func medium(intensity: CGFloat = 0.85) {
        guard enabled else { return }
        mediumGenerator.impactOccurred(intensity: intensity)
        mediumGenerator.prepare()
    }

    /// 流式输出节拍触感：首 token 到达与回复完成时的微弱呼吸震动。
    static func streamTick() {
        guard enabled else { return }
        softGenerator.impactOccurred(intensity: 0.42)
        softGenerator.prepare()
    }

    static func selection() {
        guard enabled else { return }
        selectionGenerator.selectionChanged()
        selectionGenerator.prepare()
    }

    static func success() {
        guard enabled else { return }
        notificationGenerator.notificationOccurred(.success)
        notificationGenerator.prepare()
    }

    static func warning() {
        guard enabled else { return }
        notificationGenerator.notificationOccurred(.warning)
        notificationGenerator.prepare()
    }

    static func error() {
        guard enabled else { return }
        notificationGenerator.notificationOccurred(.error)
        notificationGenerator.prepare()
    }
}

enum ClaudeGlyph: String {
    case menu = "Menu"
    case incognito = "Incognito"
    case incognitoHero = "IncognitoHero"
    case plus = "Plus"
    case search = "Search"
    case projects = "Projects"
    case code = "Code"
    case artifacts = "Artifacts"
    case chat = "Chat"
    case close = "Close"
    case check = "Check"
    case info = "Info"
    case profile = "Profile"
    case bill = "Bill"
    case notifications = "Notifications"
    case privacy = "Privacy"
    case link = "Link"
    case sliders = "Sliders"
    case connectors = "Connectors"
    case voice = "Voice"
    case chevron = "Chevron"
    case copy = "Copy"
    case compose = "Compose"
    case more = "More"
    case regenerate = "Regenerate"
    case haptics = "Haptics"
    case filter = "Filter"

    case down = "Down"
    case download = "Download"
    case send = "Send"
    case steer = "Steer"
    case queue = "Queue"
    case up = "Up"
    case back = "Back"
    case folder = "Folder"
    case pinFilled = "PinFilled"
    case pinOutline = "PinOutline"
    case sort = "Sort"
    case globe = "Globe"
    case forward = "Forward"
    case trash = "Trash"
    case file = "File"
    case terminal = "Terminal"
    case clipboard = "Clipboard"
    case history = "History"
    case warning = "Warning"
    case rename = "Rename"
    case shapes = "Shapes"
    case archive = "Archive"
    case user = "User"
    case users = "Users"
    case note = "Note"
    case share = "Share"
    case slides = "Slides"
    case palette = "Palette"

    case laptop = "Laptop"
    case creditCard = "CreditCard"
    case calendar = "Calendar"
    case grid = "Grid"
    case server = "Server"
    case help = "Help"
    case lockOpen = "LockOpen"
    case drive = "Drive"
    case hand = "Hand"
    case seal = "Seal"
    case chart = "Chart"
    case branch = "Branch"
    case sync = "Sync"
    case wifi = "Wifi"
    case paperclip = "Paperclip"
    case alertCircle = "AlertCircle"
    case cancelCircle = "CancelCircle"
    case upDown = "UpDown"
    case photo = "Photo"
    case squareDashed = "SquareDashed"
    case circle = "Circle"
    case selectedCircle = "SelectedCircle"
    case sparkles = "Sparkles"
    case fire = "Fire"
    case flame = "Flame"
    case flash = "Flash"
    case flashOff = "FlashOff"
    case keypad = "Keypad"
    case star = "Star"
    case starFilled = "StarFilled"

    /// 全 App 统一图标尺寸：一处定义，避免各页 11/12/13/15/16/16.5/17/18/19/20 乱飞。
    enum Size {
        /// 行内小图标（tool 卡片角标、胶囊里的小点）
        static let inline: CGFloat = 13
        /// 文本旁图标（按钮文字、菜单前缀）
        static let text: CGFloat = 15
        /// 控件图标（顶栏按钮、圆形按钮）
        static let control: CGFloat = 17
        /// 强调图标（空态卡、大按钮）
        static let emphasis: CGFloat = 20
        /// 大图标（空态、tab、悬浮按钮）
        static let hero: CGFloat = 25
    }

    func sized(_ size: CGFloat) -> some View {
        image.resizable().scaledToFit().frame(width: size, height: size)
    }

    static func menuImage(_ name: String) -> UIImage? {
        guard let source = UIImage(named: "ClaudeIcon\(name)"), source.size.width > 0, source.size.height > 0 else {
            return nil
        }
        let canvas = CGSize(width: 18, height: 18)
        let scale = 18 / max(source.size.width, source.size.height)
        let width = source.size.width * scale
        let height = source.size.height * scale
        let rect = CGRect(x: (canvas.width - width) / 2, y: (canvas.height - height) / 2, width: width, height: height)
        return UIGraphicsImageRenderer(size: canvas).image { _ in
            source.draw(in: rect)
        }.withRenderingMode(.alwaysTemplate)
    }

    var image: Image {
        Image("ClaudeIcon\(rawValue)").renderingMode(.template)
    }
}

extension View {
    // 用量页与其他主页共用画布，卡片配色仅在该页面内生效。
    func boardBackground() -> some View {
        background(ClaudePalette.canvas.ignoresSafeArea())
            .environment(\.boardCardBackground, ClaudePalette.softCard)
    }

    func claudeJoinedCapsule() -> some View {
        glassEffect(.regular.interactive(), in: .capsule)
    }

    func claudeCard(padded: Bool = false) -> some View {
        frame(maxWidth: .infinity)
            .modifier(CardSurface(padded: padded))
    }

    /// 全 App 统一的 Sheet 呈现规格：一致的连续圆角、背景色与拖拽指示条策略。
    func tokenBoardSheet(
        detents: Set<PresentationDetent> = [.medium, .large],
        dragIndicator: Visibility = .hidden,
        background: Color = ClaudePalette.canvas
    ) -> some View {
        self
            .presentationDetents(detents)
            .presentationDragIndicator(dragIndicator)
            .presentationCornerRadius(ClaudeRadius.sheet)
            .presentationBackground(background)
    }

    @ViewBuilder
    func optionalAccessibilityIdentifier(_ id: String?) -> some View {
        if let id, !id.isEmpty {
            accessibilityIdentifier(id)
        } else {
            self
        }
    }
}

/// 统一的右上角连体液态玻璃按钮胶囊（双按钮 100 × 44 pt，对齐对话页基准尺寸；三按钮时每格 44 pt）。
struct ClaudeJoinedCapsule<Leading: View, Middle: View, Trailing: View>: View {
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder fileprivate let middle: () -> Middle

    init(leading: @escaping () -> Leading, middle: @escaping () -> Middle, trailing: @escaping () -> Trailing) {
        self.leading = leading
        self.middle = middle
        self.trailing = trailing
    }
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 8) {
            leading()
                .frame(width: 46, height: 44)
                .contentShape(Rectangle())
            if Middle.self != EmptyView.self {
                middle()
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            trailing()
                .frame(width: 46, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .claudeJoinedCapsule()
    }
}

extension ClaudeJoinedCapsule where Middle == EmptyView {
    init(leading: @escaping () -> Leading, trailing: @escaping () -> Trailing) {
        self.leading = leading
        self.middle = { EmptyView() }
        self.trailing = trailing
    }
}

/// 统一的 44×44 圆形液态玻璃菜单按钮（供项目、用量筛选等页头操作共用）。
struct ClaudeCircleMenuButton<MenuContent: View, Label: View>: View {
    let accessibilityLabel: String
    var size: CGFloat = 44
    @ViewBuilder let menu: () -> MenuContent
    @ViewBuilder let label: () -> Label

    var body: some View {
        Menu(content: menu) {
            label()
                .frame(width: size, height: size)
                .glassEffect(.regular.interactive(), in: .circle)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .menuOrder(.fixed)
        .tint(ClaudePalette.ink)
        .accessibilityLabel(accessibilityLabel)
    }
}

/// 统一的导航栏返回按钮（供设置子页、个人资料、账单详情等原生 NavigationStack 子页共用）。
struct ClaudeToolbarBackButton: View {
    var accessibilityLabel: String = "返回"
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ClaudeGlyph.back.sized(ClaudeGlyph.Size.control)
                .foregroundStyle(ClaudePalette.iconInk)
        }
        .disabled(disabled)
        .accessibilityLabel(accessibilityLabel)
    }
}

/// 全 App 统一的 0.5pt 暖灰分割线。
struct ClaudeDivider: View {
    var leading: CGFloat = 0
    var trailing: CGFloat = 0

    var body: some View {
        Rectangle()
            .fill(ClaudePalette.separator)
            .frame(height: 0.5)
            .padding(.leading, leading)
            .padding(.trailing, trailing)
    }
}

/// 统一的分区标题（13.5pt Sans + 次级暖墨色）。
struct ClaudeSectionHeader: View {
    let title: String
    var leading: CGFloat = 4
    var top: CGFloat = 22
    var bottom: CGFloat = 8

    var body: some View {
        Text(title)
            .font(BoardFont.sans(13.5))
            .foregroundStyle(ClaudePalette.secondaryInk)
            .padding(.leading, leading)
            .padding(.top, top)
            .padding(.bottom, bottom)
    }
}

/// 统一的 Claude 风格空状态 / 离线状态视图（替代系统默认的 ContentUnavailableView 与纯文本占位）。
struct ClaudeEmptyStateView: View {
    enum SurfaceStyle {
        case card
        case plain
    }

    let icon: ClaudeGlyph
    var iconTint: Color = ClaudePalette.secondaryInk
    let title: String
    var message: String? = nil
    var style: SurfaceStyle = .card
    var primaryTitle: String? = nil
    var primaryAction: (() -> Void)? = nil
    var secondaryTitle: String? = nil
    var secondaryAction: (() -> Void)? = nil

    var body: some View {
        let content = VStack(spacing: 0) {
            ZStack {
                Circle()
                    .fill(ClaudePalette.warmSand)
                    .frame(width: style == .card ? 48 : 54, height: style == .card ? 48 : 54)
                    .overlay {
                        Circle()
                            .strokeBorder(ClaudePalette.border.opacity(0.75), lineWidth: 0.6)
                    }
                icon.sized(style == .card ? 20 : 22)
                    .foregroundStyle(iconTint)
            }
            .accessibilityHidden(true)

            Text(title)
                .font(BoardFont.sans(17, weight: .semibold))
                .foregroundStyle(ClaudePalette.ink)
                .multilineTextAlignment(.center)
                .padding(.top, 16)

            if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(message)
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3.5)
                    .frame(maxWidth: 268)
                    .padding(.top, 7)
            }

            if let primaryTitle, let primaryAction {
                Button {
                    ClaudeHaptics.impact()
                    primaryAction()
                } label: {
                    Text(primaryTitle)
                        .font(BoardFont.sans(14, weight: .medium))
                        .foregroundStyle(ClaudePalette.canvas)
                        .padding(.horizontal, 22)
                        .frame(minWidth: 112, minHeight: 38)
                        .background(ClaudePalette.ink, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 20)
            }

            if let secondaryTitle, let secondaryAction {
                Button {
                    ClaudeHaptics.impact()
                    secondaryAction()
                } label: {
                    Text(secondaryTitle)
                        .font(BoardFont.sans(13, weight: .medium))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, style == .card ? 30 : 40)

        if style == .card {
            content.claudeCard()
        } else {
            content
        }
    }
}

/// 统一的胶囊进度条（供用量概览、订阅额度、积分余额与模型明细共用）。
/// 未填充轨道统一使用 `ClaudePalette.progressTrack`（高对比度模式自动升档至 `progressTrackHighContrast`），
/// 确保在 `surface` 与 `softCard` 两种卡片底色上均清晰可见。
struct ClaudeProgressBar: View {
    let fraction: Double
    var tint: Color = BoardTheme.accent
    var height: CGFloat = 5

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let clamped = min(1, max(0, fraction.isFinite ? fraction : 0))
        let trackColor = contrast == .increased ? ClaudePalette.progressTrackHighContrast : ClaudePalette.progressTrack
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(trackColor)
                Capsule()
                    .fill(tint)
                    .frame(width: clamped > 0 ? max(4, proxy.size.width * clamped) : 0)
                    .opacity(clamped > 0 ? 1 : 0)
            }
        }
        .frame(height: height)
        .animation(FamilySpring.resolve(FamilySpring.number, reduceMotion: reduceMotion), value: clamped)
        .animation(FamilySpring.resolve(FamilySpring.number, reduceMotion: reduceMotion), value: tint)
        .accessibilityHidden(true)
    }
}

/// 用实际按钮边界定位同一个玻璃胶囊，紧凑模式也能逐项命中。
struct ClaudeSegmentedPicker<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    var compact: Bool = false
    var identifier: String? = nil
    let title: (Option) -> String

    @Namespace private var track
    @State private var frames: [Option: CGRect] = [:]
    @GestureState private var dragX: CGFloat?
    @State private var lens = LiquidGlassDockController()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private func nearest(to x: CGFloat) -> Option? {
        options.filter { frames[$0] != nil }.min {
            abs((frames[$0]?.midX ?? 0) - x) < abs((frames[$1]?.midX ?? 0) - x)
        }
    }

    private func select(_ option: Option) {
        guard selection != option else { return }
        ClaudeHaptics.selection()
        selection = option
    }

    private struct Target: Equatable {
        let rect: CGRect
        let dragging: Bool
        let reduced: Bool
    }

    @ViewBuilder private var indicator: some View {
        let selected = dragX.flatMap { nearest(to: $0) } ?? selection
        if let rect = frames[selected], rect.width > 0 {
            let centers = options.compactMap { frames[$0]?.midX }
            let x = min(centers.max() ?? rect.midX, max(centers.min() ?? rect.midX, dragX ?? rect.midX))
            let target = Target(rect: rect.offsetBy(dx: x - rect.midX, dy: 0),
                                dragging: dragX != nil, reduced: reduceMotion)
            TimelineView(.animation(paused: !lens.isAnimating)) { context in
                let frame = lens.frame
                let height = (rect.height + frame.lensGrow) * frame.lensScaleY
                Capsule()
                    .fill(ClaudePalette.segmentedSelection.opacity(1 - 0.7 * frame.up))
                    .frame(width: frame.lensWidth, height: height)
                    .glassEffect(.clear, in: .capsule)
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.22 : 0.09),
                            radius: 2 + 3 * frame.up, y: 1 + frame.up)
                    .position(x: frame.lensCenterX, y: rect.midY)
                    .onChange(of: context.date) { _, now in lens.step(at: now) }
            }
            .onChange(of: target, initial: true) { old, new in
                lens.moveSegment(to: new.rect, dragging: new.dragging,
                                 animated: !new.reduced && old != new)
            }
            .allowsHitTesting(false)
        }
    }

    var body: some View {
        let preview = dragX.flatMap { nearest(to: $0) } ?? selection
        HStack(spacing: compact ? 2 : 4) {
            ForEach(options) { option in
                let selected = preview == option
                Button {
                    select(option)
                } label: {
                    Text(title(option))
                        .font(BoardFont.sans(compact ? 12.5 : 14, weight: .semibold))
                        .hidden()
                        .overlay {
                            Text(title(option))
                                .font(BoardFont.sans(compact ? 12.5 : 14, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                        }
                        .frame(maxWidth: compact ? nil : .infinity)
                        .padding(.horizontal, compact ? 10 : 12)
                        .frame(height: compact ? 28 : 34)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title(option))
                .optionalAccessibilityIdentifier(identifier.map { "\($0).\(option.id)" })
                .accessibilityAddTraits(selection == option ? .isSelected : [])
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(track)) } action: {
                    frames[option] = $0
                }
            }
        }
        .padding(3)
        .coordinateSpace(name: track)
        .background { indicator }
        .background(ClaudePalette.softCard, in: Capsule())
        .simultaneousGesture(
            DragGesture(minimumDistance: 6)
                .updating($dragX) { value, x, _ in
                    if abs(value.translation.width) > abs(value.translation.height) {
                        x = value.location.x
                    }
                }
                .onEnded { value in
                    guard abs(value.translation.width) > abs(value.translation.height),
                          let option = nearest(to: value.location.x) else { return }
                    select(option)
                }
        )
        .accessibilityElement(children: .contain)
        .optionalAccessibilityIdentifier(identifier)
    }
}

/// 统一的 UIKit 自动聚焦单行搜索输入框（供侧栏搜索与项目内联搜索共用）。
struct ClaudeAutofocusTextField: UIViewRepresentable {
    @Binding var query: String
    var placeholder: String
    var returnKeyType: UIReturnKeyType = .search
    var autofocus: Bool = true
    var onSubmit: () -> Void = {}

    func makeUIView(context: Context) -> UITextField {
        let field = AutofocusTextField()
        field.autofocus = autofocus
        field.font = BoardFont.uiFont(16, family: .sans)
        field.textColor = UIColor(ClaudePalette.ink)
        field.tintColor = UIColor(BoardTheme.accent)
        field.attributedPlaceholder = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: UIColor(ClaudePalette.placeholderInk)]
        )
        field.accessibilityLabel = placeholder
        field.returnKeyType = returnKeyType
        field.enablesReturnKeyAutomatically = (returnKeyType == .go)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.textChanged(_:)), for: .editingChanged)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.query = $query
        context.coordinator.onSubmit = onSubmit
        if field.text != query {
            field.text = query
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(query: $query, onSubmit: onSubmit)
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var query: Binding<String>
        var onSubmit: () -> Void

        init(query: Binding<String>, onSubmit: @escaping () -> Void) {
            self.query = query
            self.onSubmit = onSubmit
        }

        @objc func textChanged(_ field: UITextField) {
            query.wrappedValue = field.text ?? ""
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            textField.resignFirstResponder()
            onSubmit()
            return true
        }
    }

    private final class AutofocusTextField: UITextField {
        var autofocus = true
        private var requestedFocus = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard autofocus, window != nil, !requestedFocus else { return }
            Task { @MainActor [weak self] in
                guard let self, self.window != nil, !self.requestedFocus else { return }
                var responder: UIResponder? = self
                while let current = responder {
                    if let controller = current as? UIViewController,
                       let transition = controller.transitionCoordinator,
                       transition.animate(alongsideTransition: nil, completion: { [weak self] context in
                           guard !context.isCancelled, let self, self.window != nil else { return }
                           self.requestedFocus = self.becomeFirstResponder()
                       }) {
                        return
                    }
                    responder = current.next
                }
                self.requestedFocus = self.becomeFirstResponder()
            }
        }
    }
}

/// 统一的胶囊搜索栏（含放大镜、自动聚焦输入、清空按钮与可选关闭按钮）。
struct ClaudeSearchBar: View {
    @Binding var query: String
    var placeholder: String = "搜索"
    var returnKeyType: UIReturnKeyType = .search
    var autofocus: Bool = true
    var closeAccessibilityLabel: String = "关闭搜索"
    var onSubmit: () -> Void = {}
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                ClaudeGlyph.search.image.resizable().scaledToFit()
                    .frame(width: 13, height: 13)
                    .foregroundStyle(ClaudePalette.placeholderInk)
                    .accessibilityHidden(true)
                ClaudeAutofocusTextField(
                    query: $query,
                    placeholder: placeholder,
                    returnKeyType: returnKeyType,
                    autofocus: autofocus,
                    onSubmit: onSubmit
                )
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        ClaudeGlyph.close.image.resizable().scaledToFit()
                            .frame(width: 12, height: 12)
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空搜索")
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .glassEffect(.regular.interactive(), in: .capsule)

            if let onDismiss {
                ClaudeCircleIconButton(accessibilityLabel: closeAccessibilityLabel) {
                    onDismiss()
                } label: {
                    ClaudeGlyph.close.sized(ClaudeGlyph.Size.control).foregroundStyle(ClaudePalette.iconInk)
                }
            }
        }
    }
}

struct ClaudeCircleIconButton<Label: View>: View {
    let accessibilityLabel: String
    var size: CGFloat = 44
    var hitSize: CGFloat = 44
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button(action: action) {
            label()
                .frame(width: size, height: size)
                .glassEffect(.regular.interactive(), in: .circle)
                .frame(minWidth: hitSize, minHeight: hitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }
}

struct ClaudeToolbarCloseButton: View {
    let accessibilityLabel: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ClaudeGlyph.close.sized(ClaudeGlyph.Size.control)
                .foregroundStyle(ClaudePalette.iconInk)
        }
        .accessibilityLabel(accessibilityLabel)
    }
}

struct ClaudeSelectionRow<Accessory: View>: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let accessory: () -> Accessory

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                    .font(BoardFont.sans(16))
                    .foregroundStyle(ClaudePalette.ink)
                accessory()
                Spacer(minLength: 8)
                if selected {
                    ClaudeGlyph.check.sized(13)
                        .foregroundStyle(Color(red: 0.20, green: 0.43, blue: 0.78))
                }
            }
            .padding(.horizontal, 20)
            .frame(height: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct ClaudeToolbarSaveButton: View {
    let accessibilityLabel: String
    let canSave: Bool
    var saving: Bool = false
    let action: () -> Void

    var body: some View {
        let active = canSave || saving
        Button(action: action) {
            Group {
                if saving {
                    ProgressView()
                        .controlSize(.small)
                        .tint(ClaudePalette.canvas)
                } else {
                    ClaudeGlyph.check.sized(ClaudeGlyph.Size.control)
                        .foregroundStyle(active ? ClaudePalette.canvas : ClaudePalette.mutedInk)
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
        .disabled(!canSave)
        .accessibilityLabel(accessibilityLabel)
    }
}

struct ClaudeInteractivePopEnabler: UIViewControllerRepresentable {
    let enabled: Bool

    func makeUIViewController(context: Context) -> Controller {
        Controller(enabled: enabled)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.enabled = enabled
        controller.apply()
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var enabled: Bool

        init(enabled: Bool) {
            self.enabled = enabled
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            apply()
        }

        func apply() {
            guard let nav = navigationController else { return }
            nav.interactivePopGestureRecognizer?.delegate = self
            nav.interactivePopGestureRecognizer?.isEnabled = enabled
            if let contentPop = nav.interactiveContentPopGestureRecognizer {
                contentPop.delegate = self
                contentPop.isEnabled = enabled
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            enabled && (navigationController?.viewControllers.count ?? 0) > 1
        }
    }
}

/// 跟踪当前是否有带左上角返回按钮的二级页面处于活跃状态，供根容器自动隐藏底部 Dock。
@Observable
@MainActor
final class ClaudeDockVisibilityTracker {
    private(set) var activeBackTokens: Set<UUID> = []

    var hasActiveSubpage: Bool { !activeBackTokens.isEmpty }

    func registerBackButton(_ token: UUID) {
        activeBackTokens.insert(token)
    }

    func unregisterBackButton(_ token: UUID) {
        activeBackTokens.remove(token)
    }

    func reset() {
        activeBackTokens.removeAll()
    }
}

private struct ClaudeDockVisibilityKey: EnvironmentKey {
    static let defaultValue: ClaudeDockVisibilityTracker? = nil
}

extension EnvironmentValues {
    var claudeDockVisibility: ClaudeDockVisibilityTracker? {
        get { self[ClaudeDockVisibilityKey.self] }
        set { self[ClaudeDockVisibilityKey.self] = newValue }
    }
}

struct ClaudeNewButton: View {
    let title: String
    var height: CGFloat = 44
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10.5) {
                ClaudePlusIcon(color: ClaudePalette.canvas, size: ClaudeGlyph.Size.text)
                Text(title).font(BoardFont.sans(15, weight: .medium))
            }
            .foregroundStyle(ClaudePalette.canvas)
            .padding(.horizontal, 16)
            .frame(height: height)
            .background(ClaudePalette.heroDark, in: Capsule(style: .continuous))
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(
                        Color.white.opacity(colorScheme == .dark ? 0.16 : 0.08),
                        lineWidth: 0.6
                    )
            }
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.14), radius: 10, y: 4)
            .contentShape(Capsule())
        }
        .buttonStyle(.claudePress)
    }
}

private enum ClaudeAvatarImageCache {
    static let cache = NSCache<NSString, UIImage>()

    static func image(for data: Data) -> UIImage? {
        let key = "\(data.count)_\(data.hashValue)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let decoded = UIImage(data: data) else { return nil }
        cache.setObject(decoded, forKey: key)
        return decoded
    }
}

struct ClaudeProfileAvatar: View {
    var size: CGFloat
    var profile: ClaudePersonalProfile

    var body: some View {
        Group {
            if let data = profile.avatar, let image = ClaudeAvatarImageCache.image(for: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    Circle().fill(ClaudePalette.border)
                    if profile.initials.isEmpty {
                        ClaudeGlyph.profile.sized(size * 0.62)
                    } else {
                        Text(profile.initials).font(BoardFont.sans(size * 0.36, weight: .semibold))
                    }
                }
                .foregroundStyle(ClaudePalette.ink)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

struct ClaudePlusIcon: View {
    var color: Color = ClaudePalette.iconInk
    var size: CGFloat = ClaudeGlyph.Size.control

    var body: some View {
        ClaudeGlyph.plus.image
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .foregroundStyle(color)
            .accessibilityHidden(true)
    }
}

struct ClaudeGhostIcon: View {
    enum Style {
        case outline
        case activeDisc
        case solidHero
    }

    let style: Style

    var body: some View {
        switch style {
        case .outline:
            ClaudeGlyph.incognito.sized(ClaudeGlyph.Size.control)
                .foregroundStyle(ClaudePalette.iconInk)
        case .activeDisc:
            ClaudeGlyph.incognito.sized(18)
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(ClaudePalette.discDark, in: Circle())
        case .solidHero:
            ClaudeGlyph.incognitoHero.sized(28)
                .foregroundStyle(ClaudePalette.heroDark)
                .frame(width: 34, height: 34)
        }
    }
}

/// 顶栏叠在安全区内，对话滚动区则从屏幕顶端开始。安全区高度只在滚动区和遮罩中计入一次。
enum ClaudeTranscriptLayout {
    static let toolbarHeight: CGFloat = 54
    static let fadeEnd: CGFloat = 68
    static let searchButtonSize: CGFloat = 44

    static func contentTop(topInset: CGFloat, showsSearchBar: Bool = false) -> CGFloat {
        let searchEnd = showsSearchBar ? toolbarHeight + searchButtonSize + 12 : 0
        return topInset + max(fadeEnd, searchEnd)
    }
}

/// 顶部渐隐与对话首项共用同一条边界，滚动时正文仍能滑入顶栏下方。
/// 无标题页传 `compact: true`，对齐 ChatGPT 只保留状态栏至按钮上沿的极薄渐隐。
struct ClaudeTopHeaderBackdrop: View {
    let topInset: CGFloat
    var compact: Bool = false

    var body: some View {
        ClaudeProgressiveHeaderBlur(compact: compact)
            .frame(height: topInset + (compact ? 18 : ClaudeTranscriptLayout.fadeEnd))
            .offset(y: -topInset)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct ClaudeResponseActionIcon: View {
    enum Action: Hashable {
        case copy
        case checked
        case regenerate
    }

    let action: Action
    var size: CGFloat = 15
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            switch action {
            case .copy:
                ClaudeGlyph.copy.image.resizable().scaledToFit()
                    .transition(.scale(scale: 0.72).combined(with: .opacity))
            case .checked:
                Path { path in
                    path.move(to: CGPoint(x: size * 0.2, y: size * 0.51))
                    path.addLine(to: CGPoint(x: size * 0.42, y: size * 0.73))
                    path.addLine(to: CGPoint(x: size * 0.81, y: size * 0.29))
                }
                .stroke(style: line)
                .transition(.scale(scale: 0.72).combined(with: .opacity))
            case .regenerate:
                ClaudeGlyph.regenerate.image.resizable().scaledToFit()
                    .transition(.scale(scale: 0.72).combined(with: .opacity))
            }
        }
        .frame(width: size, height: size)
        .animation(ClaudeMotion.resolve(ClaudeMotion.quick, reduceMotion: reduceMotion), value: action)
        .accessibilityHidden(true)
    }

    private var line: StrokeStyle {
        StrokeStyle(lineWidth: size * 0.09, lineCap: .round, lineJoin: .round)
    }
}

/// 统一的透明液态玻璃悬浮顶栏（供一级根页与二级详情页共用，确保标题与按钮零位移）。
struct ClaudeFloatingHeaderBar<Center: View, Trailing: View>: View {
    enum LeadingAction {
        case menu(() -> Void)
        case back(() -> Void)
    }

    let leading: LeadingAction
    let alignsTitleLeading: Bool
    let showsBlurBackdrop: Bool
    let compactBlurBackdrop: Bool
    @ViewBuilder var center: () -> Center
    @ViewBuilder var trailing: () -> Trailing
    @Environment(\.claudeDockVisibility) private var dockVisibility
    @State private var backToken = UUID()

    private var isBackLeading: Bool {
        if case .back = leading { return true }
        return false
    }

    init(
        leading: LeadingAction,
        alignsTitleLeading: Bool = false,
        showsBlurBackdrop: Bool = false,
        compactBlurBackdrop: Bool = false,
        @ViewBuilder center: @escaping () -> Center,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.leading = leading
        self.alignsTitleLeading = alignsTitleLeading
        self.showsBlurBackdrop = showsBlurBackdrop
        self.compactBlurBackdrop = compactBlurBackdrop
        self.center = center
        self.trailing = trailing
    }

    var body: some View {
        Group {
            if alignsTitleLeading {
                HStack(spacing: 10) {
                    leadingButton
                    center().frame(maxWidth: .infinity, alignment: .leading)
                    trailing().fixedSize(horizontal: true, vertical: false)
                }
            } else {
                ZStack {
                    center().padding(.horizontal, 108)
                    HStack {
                        leadingButton
                        Spacer()
                        trailing()
                    }
                }
            }
        }
        .frame(height: 48)
        .padding(.horizontal, 20)
        .padding(.top, -2)
        .padding(.bottom, 8)
        .background {
            if showsBlurBackdrop {
                GeometryReader { geo in
                    ClaudeProgressiveHeaderBlur(compact: compactBlurBackdrop)
                        .frame(height: compactBlurBackdrop ? geo.safeAreaInsets.top + 18 : geo.size.height + geo.safeAreaInsets.top)
                        .frame(maxWidth: .infinity, alignment: .top)
                        .offset(y: -geo.safeAreaInsets.top)
                }
                .allowsHitTesting(false)
            }
        }
        .onAppear {
            if isBackLeading {
                dockVisibility?.registerBackButton(backToken)
            }
        }
        .onChange(of: isBackLeading) { _, isBack in
            if isBack {
                dockVisibility?.registerBackButton(backToken)
            } else {
                dockVisibility?.unregisterBackButton(backToken)
            }
        }
        .onDisappear {
            dockVisibility?.unregisterBackButton(backToken)
        }
    }

    @ViewBuilder
    private var leadingButton: some View {
        switch leading {
        case .menu(let action):
            ClaudeCircleIconButton(accessibilityLabel: "打开侧栏", action: action) {
                ClaudeGlyph.menu.sized(ClaudeGlyph.Size.control)
                    .foregroundStyle(ClaudePalette.iconInk)
            }
        case .back(let action):
            ClaudeCircleIconButton(accessibilityLabel: "返回", action: action) {
                ClaudeGlyph.back.sized(ClaudeGlyph.Size.control).foregroundStyle(ClaudePalette.iconInk)
            }
        }
    }
}

extension ClaudeFloatingHeaderBar where Center == EmptyView {
    init(leading: LeadingAction, showsBlurBackdrop: Bool = false, compactBlurBackdrop: Bool = false,
         @ViewBuilder trailing: @escaping () -> Trailing) {
        self.init(leading: leading, showsBlurBackdrop: showsBlurBackdrop,
                  compactBlurBackdrop: compactBlurBackdrop, center: { EmptyView() }, trailing: trailing)
    }
}

extension ClaudeFloatingHeaderBar where Center == AnyView {
    init(
        title: String? = nil,
        leading: LeadingAction,
        showsBlurBackdrop: Bool? = nil,
        compactBlurBackdrop: Bool = false,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.init(
            leading: leading,
            showsBlurBackdrop: showsBlurBackdrop ?? (title != nil),
            compactBlurBackdrop: compactBlurBackdrop,
            center: {
                AnyView(Group {
                    if let title {
                        Text(title)
                            .font(BoardFont.sans(17, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)
                            .lineLimit(1)
                            .accessibilityAddTraits(.isHeader)
                    }
                })
            },
            trailing: trailing
        )
    }
}

extension ClaudeFloatingHeaderBar where Center == AnyView, Trailing == EmptyView {
    init(title: String? = nil, leading: LeadingAction) {
        self.init(title: title, leading: leading) { EmptyView() }
    }
}

enum ClaudeLinkOpenMode: String, CaseIterable, Identifiable {
    case defaultBrowser = "默认浏览器"
    case inAppBrowser = "应用内浏览器"
    static let preferenceKey = "claudeLinkOpenMode"
    var id: String { rawValue }
}

/// 全局字号预设（仅提供「默认」「小」两档：默认主字号 16pt，小号主字号 15pt，标题与辅助文字同步按比例缩放）。
enum ClaudeConversationFontSize: String, CaseIterable, Identifiable, Sendable {
    case standard = "default"
    case small = "small"

    nonisolated static let preferenceKey = "claudeConversationFontSize"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: "默认"
        case .small: "小"
        }
    }

    nonisolated var bodySize: CGFloat {
        switch self {
        case .standard: 16
        case .small: 15
        }
    }

    nonisolated var sizeDelta: CGFloat {
        switch self {
        case .standard: 0
        case .small: -1
        }
    }

    nonisolated static func resolved(from raw: String) -> Self {
        Self(rawValue: raw) ?? .standard
    }

    nonisolated static var current: Self {
        resolved(from: UserDefaults.standard.string(forKey: preferenceKey) ?? "")
    }
}

private struct AppFontSizeEnvironmentKey: EnvironmentKey {
    static let defaultValue: ClaudeConversationFontSize = .standard
}

extension EnvironmentValues {
    var appFontSize: ClaudeConversationFontSize {
        get { self[AppFontSizeEnvironmentKey.self] }
        set { self[AppFontSizeEnvironmentKey.self] = newValue }
    }
}

enum ClaudeFeaturePreference {
    static let startPageKey = "claudeFeatureStartPage"
    static let lastUsedTabKey = "claudeLastUsedDockTab"
    static let webSearchKey = "claudeFeatureWebSearch"
    static let autoScrollKey = "claudeFeatureAutoScroll"
    static let codeAutoHealthKey = "claudeFeatureCodeAutoHealth"
    static let codeVoiceDictationKey = "claudeFeatureCodeVoiceDictation"
    static let toolAccessModeKey = "claudeFeatureToolAccessMode"
    static let codeDeviceNameKey = "claudeConnectorCodeDeviceName"
    static let codeEndpointKey = "claudeConnectorCodeEndpoint"
}

enum ClaudeStartPage: String, CaseIterable, Identifiable {
    case lastUsed
    case chat
    case code
    case usage
    case projects

    var id: String { rawValue }

    var title: String {
        switch self {
        case .lastUsed: "上次使用的页面"
        case .chat: "对话"
        case .code: "Code"
        case .usage: "用量"
        case .projects: "项目"
        }
    }

    var dockTab: ClaudeDockTab? {
        switch self {
        case .lastUsed: nil
        case .chat: .chat
        case .code: .code
        case .usage: .usage
        case .projects: .projects
        }
    }

    static func resolve(
        raw: String,
        lastUsedRaw: String,
        visibleTabs: [ClaudeDockTab]
    ) -> ClaudeReplicaMode {
        let choice = ClaudeStartPage(rawValue: raw) ?? .chat
        let targetTab: ClaudeDockTab? = switch choice {
        case .lastUsed: ClaudeDockTab(rawValue: lastUsedRaw)
        default: choice.dockTab
        }
        if let targetTab, visibleTabs.contains(targetTab) {
            return targetTab.rootMode
        }
        return visibleTabs.first?.rootMode ?? .chat
    }
}

enum ClaudeToolAccessMode: String, CaseIterable, Identifiable {
    case auto = "自动"
    case onDemand = "按需加载"
    case alwaysAvailable = "始终可用"
    var id: String { rawValue }
    var apiValue: String {
        switch self {
        case .auto: "auto"
        case .onDemand: "on_demand"
        case .alwaysAvailable: "always"
        }
    }
    var subtitle: String {
        switch self {
        case .auto: "由模型按需判断是否调用联网搜索"
        case .onDemand: "仅在需要实时信息时按需加载工具"
        case .alwaysAvailable: "始终启用联网检索工具以获取最新信息"
        }
    }
}

struct ClaudeSafariView: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        if #unavailable(iOS 26.0) {
            controller.preferredControlTintColor = UIColor(BoardTheme.accent)
        }
        return controller
    }
    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

/// 发送按钮左侧上下文占用指示器（根据可用宽度在完整、中简与百分比间自适应）。
struct ClaudeContextUsageLabel: View {
    let tokens: Int?
    let window: Int?

    private var validTokens: Int? {
        guard let tokens, tokens > 0 else { return nil }
        return tokens
    }

    private var validWindow: Int? {
        guard let window, window > 0 else { return nil }
        return window
    }

    private var ratio: Double? {
        guard let tokens = validTokens, let window = validWindow, window > 0 else { return nil }
        return min(1, max(0, Double(tokens) / Double(window)))
    }

    private var tint: Color {
        guard let ratio else { return ClaudePalette.tertiaryInk }
        if ratio >= 0.90 { return ClaudePalette.destructive }
        if ratio >= 0.70 { return Color.orange }
        return ClaudePalette.tertiaryInk
    }

    private var percentText: String? {
        guard let ratio else { return nil }
        return "\(Int((ratio * 100).rounded()))%"
    }

    var body: some View {
        if let tokens = validTokens {
            let tokenText = UsageFormat.tokens(tokens)
            Group {
                if let window = validWindow, let percentText {
                    let windowText = UsageFormat.tokens(window)
                    ViewThatFits(in: .horizontal) {
                        Text("\(tokenText)/\(windowText) (\(percentText))")
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Text("\(tokenText) · \(percentText)")
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Text(percentText)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                } else {
                    Text(tokenText)
                        .lineLimit(1)
                }
            }
            .font(BoardFont.mono(11.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(tint)
            .padding(.vertical, 6)
            .accessibilityLabel(accessibilityText(tokens: tokens))
        }
    }

    private func accessibilityText(tokens: Int) -> String {
        if let window = validWindow, let percentText {
            return "上下文已用 \(UsageFormat.tokens(tokens))，上限 \(UsageFormat.tokens(window))，占比 \(percentText)"
        }
        return "上下文已用 \(UsageFormat.tokens(tokens))"
    }
}
