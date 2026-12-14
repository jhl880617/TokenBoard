import SafariServices
import SwiftUI
import UIKit

/// Claude iOS 复刻界面实测配色与基础图形组件。
enum ClaudePalette {
    static let paneCornerRadius: CGFloat = 56
    static let sidebarFadeDistance: CGFloat = 16
    static let canvas = adaptive(0xF9F9F7, 0x1C1C1B)
    static let sidebar = adaptive(0xF3F3F0, 0x181817)
    static let searchBackground = adaptive(0xF6F6F4, 0x212120)
    static let searchField = adaptive(0xFAFAFA, 0x2D2D2B)
    static let searchFieldBorder = adaptive(0xE7E7E7, 0x41413D)
    static let surface = adaptive(0xFFFFFF, 0x282826)
    static let border = adaptive(0xE6E4DF, 0x45453F)
    static let ink = adaptive(0x191918, 0xF2F1ED)
    static let secondaryInk = adaptive(0x6E6D68, 0xA9A8A1)
    static let tertiaryInk = adaptive(0x8E8C86, 0x7A7872)
    static let mutedInk = adaptive(0x5C5A54, 0xC1BFB7)
    static let placeholderInk = adaptive(0x7B7974, 0xA6A49C)
    static let warmSand = adaptive(0xEFECE6, 0x34322D)
    static let sidebarSelected = adaptive(0xE7E6E2, 0x363633)
    static let codeBackground = adaptive(0xF4F3EF, 0x1E1E1E)
    static let codeHeader = adaptive(0xE9E7E1, 0x2A2A28)
    static let destructive = Color(red: 0xC9 / 255.0, green: 0x4A / 255.0, blue: 0x38 / 255.0)
    static let statusGreen = Color(red: 0x2E / 255.0, green: 0x8B / 255.0, blue: 0x57 / 255.0)
    static let claudeCoral = Color(red: 0xD9 / 255.0, green: 0x77 / 255.0, blue: 0x57 / 255.0)

    // 1:1 像素校准色值
    static let iconInk = adaptive(0x282725, 0xF0EFEB)
    // 图标墨色只留一个：以前 composeInk/moreInk 各是一个近黑色，并排放着就看得出一深一浅。
    static let composeInk = iconInk
    static let moreInk = iconInk
    static let discDark = Color(red: 0x24 / 255.0, green: 0x24 / 255.0, blue: 0x22 / 255.0)         // #242422
    static let heroDark = adaptive(0x1D1D1B, 0xF2F1ED)
    static let composerBorder = adaptive(0xE3E1DA, 0x45433D)
    static let composerPlusFill = adaptive(0xF0EFEC, 0x353531)
    static let disabledSendFill = adaptive(0xDFBEB0, 0x67493D)
    static let disabledSendArrow = Color(.sRGB, red: 236 / 255, green: 216 / 255, blue: 208 / 255)
    static let disabledSaveFill = adaptive(0x989896, 0x6E6E6C)
    static let disabledSaveCheck = adaptive(0x4B4B49, 0x262625)
    static let separator = adaptive(0xE7E6E2, 0x41413C)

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

    static func impact() {
        guard UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? true else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--claude-haptic-proof") {
            print("tokenboard.haptic.impact")
        }
        #endif
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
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
    func claudeJoinedCapsule() -> some View {
        glassEffect(.regular.interactive(), in: .capsule)
    }

    func claudeCard(padded: Bool = false) -> some View {
        frame(maxWidth: .infinity)
            .modifier(CardSurface(padded: padded))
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
                .font(BoardFont.sans(style == .card ? 16.5 : 17.5, weight: .semibold))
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
struct ClaudeProgressBar: View {
    let fraction: Double
    var tint: Color = BoardTheme.accent
    var height: CGFloat = 5

    var body: some View {
        let clamped = min(1, max(0, fraction.isFinite ? fraction : 0))
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(ClaudePalette.composerPlusFill)
                if clamped > 0 {
                    Capsule()
                        .fill(tint)
                        .frame(width: max(4, proxy.size.width * clamped))
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// 统一的自绘暖调滑动分段胶囊选择器（替代系统冷灰 segmented picker）。
struct ClaudeSegmentedPicker<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    var compact: Bool = false
    var identifier: String? = nil
    let title: (Option) -> String

    @Namespace private var pillNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: compact ? 2 : 4) {
            ForEach(options) { option in
                let selected = selection == option
                Button {
                    guard selection != option else { return }
                    ClaudeHaptics.impact()
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                        selection = option
                    }
                } label: {
                    Text(title(option))
                        .font(BoardFont.sans(compact ? 12.5 : 14, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                        .transaction { $0.animation = nil }
                        .frame(maxWidth: compact ? nil : .infinity)
                        .padding(.horizontal, compact ? 10 : 12)
                        .frame(height: compact ? 28 : 34)
                        .background {
                            if selected {
                                Capsule(style: .continuous)
                                    .fill(ClaudePalette.surface)
                                    .shadow(color: .black.opacity(0.06), radius: 3, y: 1)
                                    .matchedGeometryEffect(id: "claude.segmented.pill", in: pillNamespace)
                            }
                        }
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .optionalAccessibilityIdentifier(identifier.map { "\($0).\(option.id)" })
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(
            Capsule(style: .continuous)
                .fill(ClaudePalette.composerPlusFill.opacity(0.85))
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
                    .font(BoardFont.sans(17))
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

private struct ClaudeNavigationSafeAreaCompensationKey: EnvironmentKey {
    static let defaultValue = EdgeInsets()
}

extension EnvironmentValues {
    var claudeDockVisibility: ClaudeDockVisibilityTracker? {
        get { self[ClaudeDockVisibilityKey.self] }
        set { self[ClaudeDockVisibilityKey.self] = newValue }
    }

    /// 供根容器向 `NavigationStack` 内部页面透传安全区补偿值，避免 `UINavigationController` 截断外层 `.safeAreaPadding`。
    var claudeNavigationSafeAreaCompensation: EdgeInsets {
        get { self[ClaudeNavigationSafeAreaCompensationKey.self] }
        set { self[ClaudeNavigationSafeAreaCompensationKey.self] = newValue }
    }
}

/// 统一机型预期安全区计算，避免 iPhone Air 等灵动岛机型在系统安全区塌缩时顶栏与底部控件越界。
enum ClaudeDeviceSafeArea {
    @MainActor
    static func expectedInsets(for window: UIWindow) -> EdgeInsets {
        let winInsets = window.safeAreaInsets
        let statusBarTop = window.windowScene?.statusBarManager?.statusBarFrame.height ?? 0
        let isPortrait = window.bounds.height > window.bounds.width
        let minPortraitTop: CGFloat = {
            guard isPortrait else { return 0 }
            let w = round(window.bounds.width)
            let h = round(window.bounds.height)
            // iPhone Air (420×912pt) 灵动岛位置更靠下，原生顶部安全区为 68pt，高于常规机型的 54/59/62pt。
            if w == 420 && h == 912 { return 68 }
            if (w == 402 && h == 874) || (w == 440 && h == 956) { return 62 }
            if (w == 393 && h == 852) || (w == 430 && h == 932) { return 59 }
            return 0
        }()
        let minPortraitBottom: CGFloat = (isPortrait && minPortraitTop > 0) ? 34 : 0
        return EdgeInsets(
            top: max(winInsets.top, statusBarTop, minPortraitTop),
            leading: winInsets.left,
            bottom: max(winInsets.bottom, minPortraitBottom),
            trailing: winInsets.right
        )
    }
}

/// 异步测量容器在 window 中的上下安全区缺口，供根容器、引导页与弹窗页面统一补偿。
struct ClaudeWindowSafeAreaReader: UIViewRepresentable {
    let onUpdate: (EdgeInsets, EdgeInsets) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onUpdate = onUpdate
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onUpdate = onUpdate
        view.scheduleReport()
    }

    final class ProbeView: UIView {
        var onUpdate: ((EdgeInsets, EdgeInsets) -> Void)?
        private var lastCompensation = EdgeInsets()
        private var lastWindowInsets = EdgeInsets()
        private var hasReported = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            scheduleReport()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            scheduleReport()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            scheduleReport()
        }

        func scheduleReport() {
            DispatchQueue.main.async { [weak self] in
                self?.reportIfNeeded()
            }
        }

        private func reportIfNeeded() {
            guard let window, bounds.height > 1 else { return }
            let expected = ClaudeDeviceSafeArea.expectedInsets(for: window)
            let frameInWindow = convert(bounds, to: window)
            let topDeficit = max(0, expected.top - frameInWindow.minY)
            let bottomClearance = max(0, window.bounds.height - frameInWindow.maxY)
            let bottomDeficit = max(0, expected.bottom - bottomClearance)
            let comp = EdgeInsets(top: topDeficit, leading: 0, bottom: bottomDeficit, trailing: 0)
            guard !hasReported
                || abs(lastCompensation.top - comp.top) > 0.5
                || abs(lastCompensation.bottom - comp.bottom) > 0.5
                || abs(lastWindowInsets.top - expected.top) > 0.5
                || abs(lastWindowInsets.bottom - expected.bottom) > 0.5 else { return }
            hasReported = true
            lastCompensation = comp
            lastWindowInsets = expected
            onUpdate?(comp, expected)
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
    }
}

/// 放在顶栏外层 ZStack(alignment: .top) 顶部的 1pt 探针，仅测顶部缺口，内层加 padding 不移动探针自身，杜绝震荡。
struct ClaudeTopClearanceProbe: UIViewRepresentable {
    let onDeficitChange: (CGFloat) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onDeficitChange = onDeficitChange
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onDeficitChange = onDeficitChange
        view.scheduleReport()
    }

    final class ProbeView: UIView {
        var onDeficitChange: ((CGFloat) -> Void)?
        private var lastDeficit: CGFloat = -1

        override func didMoveToWindow() {
            super.didMoveToWindow()
            scheduleReport()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            scheduleReport()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            scheduleReport()
        }

        func scheduleReport() {
            DispatchQueue.main.async { [weak self] in
                self?.reportIfNeeded()
            }
        }

        private func reportIfNeeded() {
            guard let window, bounds.width > 1 else { return }
            let expected = ClaudeDeviceSafeArea.expectedInsets(for: window)
            let frameInWindow = convert(bounds, to: window)
            let deficit = max(0, expected.top - frameInWindow.minY)
            guard lastDeficit < 0 || abs(lastDeficit - deficit) > 0.5 else { return }
            lastDeficit = deficit
            onDeficitChange?(deficit)
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
    }
}

private struct ClaudeSafeAreaGuardModifier: ViewModifier {
    let edges: Edge.Set
    @State private var compensation = EdgeInsets()

    func body(content: Content) -> some View {
        content
            .safeAreaPadding(.top, edges.contains(.top) ? compensation.top : 0)
            .safeAreaPadding(.bottom, edges.contains(.bottom) ? compensation.bottom : 0)
            .background {
                ClaudeWindowSafeAreaReader { comp, _ in
                    if abs(compensation.top - comp.top) > 0.5 ||
                       abs(compensation.bottom - comp.bottom) > 0.5 {
                        compensation = comp
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}

extension View {
    /// 自动检测当前视图在 window 中的安全区缺口并按需补齐，正常环境下补偿为 0。
    func claudeSafeAreaGuard(edges: Edge.Set = [.top, .bottom]) -> some View {
        modifier(ClaudeSafeAreaGuardModifier(edges: edges))
    }
}

struct ClaudeNewButton: View {
    let title: String
    var height: CGFloat = 44
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10.5) {
                ClaudePlusIcon(color: ClaudePalette.canvas, size: ClaudeGlyph.Size.text)
                Text(title).font(BoardFont.sans(15, weight: .medium))
            }
            .foregroundStyle(ClaudePalette.canvas)
            .padding(.horizontal, 14)
            .frame(height: height)
            .glassEffect(.regular.tint(ClaudePalette.ink).interactive(), in: .capsule)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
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

/// 统一的顶部防透底渐变遮罩（纯色画布覆盖状态栏 + 顶栏，下方 22pt 多段柔和羽化，无实时毛玻璃滚动掉帧）。
/// 需挂在 `.padding(.top, -topInset)` 之后的 `.overlay(alignment: .top)` 上。
struct ClaudeTopHeaderBackdrop: View {
    let topInset: CGFloat

    var body: some View {
        let totalHeight = max(1, topInset + 80)
        ClaudeProgressiveHeaderBlur()
            .frame(height: totalHeight)
            .offset(y: -topInset)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct ClaudeResponseActionIcon: View {
    enum Action {
        case copy
        case checked
        case regenerate
    }

    let action: Action
    var size: CGFloat = 15

    var body: some View {
        Group {
            switch action {
            case .copy:
                ClaudeGlyph.copy.image.resizable().scaledToFit()
            case .checked:
                Path { path in
                    path.move(to: CGPoint(x: size * 0.2, y: size * 0.51))
                    path.addLine(to: CGPoint(x: size * 0.42, y: size * 0.73))
                    path.addLine(to: CGPoint(x: size * 0.81, y: size * 0.29))
                }
                .stroke(style: line)
            case .regenerate:
                ClaudeGlyph.regenerate.image.resizable().scaledToFit()
            }
        }
        .frame(width: size, height: size)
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
    @ViewBuilder var center: () -> Center
    @ViewBuilder var trailing: () -> Trailing
    @Environment(\.claudeDockVisibility) private var dockVisibility
    @Environment(\.claudeNavigationSafeAreaCompensation) private var navigationSafeAreaCompensation
    @State private var backToken = UUID()
    @State private var measuredTopDeficit: CGFloat = 0

    private var isBackLeading: Bool {
        if case .back = leading { return true }
        return false
    }

    private var effectiveTopCompensation: CGFloat {
        max(navigationSafeAreaCompensation.top, measuredTopDeficit)
    }

    init(
        leading: LeadingAction,
        alignsTitleLeading: Bool = false,
        showsBlurBackdrop: Bool = false,
        @ViewBuilder center: @escaping () -> Center,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.leading = leading
        self.alignsTitleLeading = alignsTitleLeading
        self.showsBlurBackdrop = showsBlurBackdrop
        self.center = center
        self.trailing = trailing
    }

    var body: some View {
        ZStack(alignment: .top) {
            ClaudeTopClearanceProbe { deficit in
                if abs(measuredTopDeficit - deficit) > 0.5 {
                    measuredTopDeficit = deficit
                }
            }
            .frame(height: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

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
            .padding(.top, 2 + effectiveTopCompensation)
            .padding(.bottom, 8)
        }
        .background {
            if showsBlurBackdrop {
                ClaudeProgressiveHeaderBlur()
                    .ignoresSafeArea(edges: .top)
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
                ClaudeGlyph.menu.sized(17).foregroundStyle(ClaudePalette.iconInk)
            }
        case .back(let action):
            ClaudeCircleIconButton(accessibilityLabel: "返回", action: action) {
                ClaudeGlyph.back.sized(ClaudeGlyph.Size.control).foregroundStyle(ClaudePalette.iconInk)
            }
        }
    }
}

extension ClaudeFloatingHeaderBar where Center == EmptyView {
    init(leading: LeadingAction, showsBlurBackdrop: Bool = false, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.init(leading: leading, showsBlurBackdrop: showsBlurBackdrop, center: { EmptyView() }, trailing: trailing)
    }
}

extension ClaudeFloatingHeaderBar where Center == AnyView {
    init(
        title: String? = nil,
        leading: LeadingAction,
        showsBlurBackdrop: Bool? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.init(
            leading: leading,
            showsBlurBackdrop: showsBlurBackdrop ?? (title != nil),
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

enum ClaudeFeaturePreference {
    static let webSearchKey = "claudeFeatureWebSearch"
    static let autoScrollKey = "claudeFeatureAutoScroll"
    static let codeAutoHealthKey = "claudeFeatureCodeAutoHealth"
    static let toolAccessModeKey = "claudeFeatureToolAccessMode"
    static let codeDeviceNameKey = "claudeConnectorCodeDeviceName"
    static let codeEndpointKey = "claudeConnectorCodeEndpoint"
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
