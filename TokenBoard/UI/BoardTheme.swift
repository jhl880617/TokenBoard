import SwiftUI
import CoreText
import UIKit

enum BoardFont {
    enum Family { case serif, sans }

    private static let serifFamily = "Newsreader"
    private static let sansFamily = "Figtree"
    private static let wghtAxis = NSNumber(value: 0x77676874)
    private static let opszAxis = NSNumber(value: 0x6F70737A)
    private static let baseFontCache = NSCache<NSString, UIFont>()
    private static let scaledFontCache = NSCache<NSString, UIFont>()
    private static let monoFontCache = NSCache<NSString, UIFont>()
    private static let mixedSansCache: NSCache<NSString, MixedSansBox> = {
        let cache = NSCache<NSString, MixedSansBox>()
        cache.countLimit = 400
        return cache
    }()
    private final class MixedSansBox: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    static func register() {
        for name in ["Newsreader", "Figtree"] {
            let url = Bundle.main.url(forResource: name, withExtension: "ttf")
                ?? Bundle.main.url(forResource: name, withExtension: "ttf", subdirectory: "Fonts")
            if let url {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
        #if DEBUG
        assert(!UIFont.fontNames(forFamilyName: serifFamily).isEmpty, "字体未加载：\(serifFamily)")
        assert(!UIFont.fontNames(forFamilyName: sansFamily).isEmpty, "字体未加载：\(sansFamily)")
        #endif
        UINavigationBar.appearance().titleTextAttributes = [.font: uiFont(17, weight: .semibold, family: .sans)]
        UINavigationBar.appearance().largeTitleTextAttributes = [.font: BoardType.chinesePageTitleUIFont]
        UITabBarItem.appearance().setTitleTextAttributes([.font: uiFont(10, weight: .medium, family: .sans)], for: .normal)
        UITabBarItem.appearance().setTitleTextAttributes([.font: uiFont(10, weight: .semibold, family: .sans)], for: .selected)
    }

    static func makeBaseFont(_ size: CGFloat, weight: UIFont.Weight = .regular, family: Family = .serif) -> UIFont {
        let axes: (serif: Double, figtree: Double)
        if weight.rawValue >= UIFont.Weight.bold.rawValue { axes = (620, 700) }
        else if weight.rawValue >= UIFont.Weight.semibold.rawValue { axes = (560, 605) }
        else if weight.rawValue >= UIFont.Weight.medium.rawValue { axes = (500, 495) }
        else { axes = (420, 425) }
        // Newsreader 的 x-height 比 Lora 小，放大约 4.4% 后标题观感与替换前一致。
        let latinSize = family == .serif ? size * 1.044 : size

        let chinese = chineseFontName(weight)
        let familyName = family == .sans ? sansFamily : serifFamily
        let wght = family == .sans ? axes.figtree : axes.serif
        let key = "\(familyName):\(wght):\(chinese):\(latinSize)" as NSString
        if let cached = baseFontCache.object(forKey: key) {
            return cached
        }
        var variations: [NSNumber: NSNumber] = [wghtAxis: NSNumber(value: wght)]
        // 标题只在 17pt/32pt 出现，固定用最大 opsz 的展示字形才对得上 Anthropic 的比例。
        if family == .serif { variations[opszAxis] = 72 }
        let fallback = UIFontDescriptor(name: chinese, size: size)
        let descriptor = UIFontDescriptor(fontAttributes: [
            UIFontDescriptor.AttributeName(rawValue: kCTFontFamilyNameAttribute as String): familyName,
            UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String): variations,
            UIFontDescriptor.AttributeName.cascadeList: [fallback]
        ])
        let base = UIFont(descriptor: descriptor, size: latinSize)
        baseFontCache.setObject(base, forKey: key)
        return base
    }

    /// 全局应用字号缩放（默认主字号 16pt，小号 15pt；>= 13pt 缩 1pt，11..<13pt 缩 0.5pt，< 11pt 保持不动）。
    /// 直接读 UserDefaults，不依赖 App 专属类型，确保小组件 target 也能安全编译。
    nonisolated static func adjustedSize(_ size: CGFloat) -> CGFloat {
        let isSmall = UserDefaults.standard.string(forKey: "claudeConversationFontSize") == "small"
        guard isSmall else { return size }
        if size >= 13 { return size - 1 }
        if size >= 11 { return size - 0.5 }
        return size
    }

    static func uiFont(_ size: CGFloat, weight: UIFont.Weight = .regular, family: Family = .serif) -> UIFont {
        let adjusted = adjustedSize(size)
        let category = UITraitCollection.current.preferredContentSizeCategory.rawValue
        let key = "\(family == .sans ? "sans" : "serif"):\(weight.rawValue):\(adjusted):\(category)" as NSString
        if let cachedScaled = scaledFontCache.object(forKey: key) {
            return cachedScaled
        }
        // 先按 Dynamic Type 缩放字号再构造变体描述符，避免 scaledFont(for:) 抹掉 kCTFontVariationAttribute。
        let scaledSize = UIFontMetrics.default.scaledValue(for: adjusted)
        let font = makeBaseFont(scaledSize, weight: weight, family: family)
        scaledFontCache.setObject(font, forKey: key)
        return font
    }

    static func font(_ size: CGFloat, weight: UIFont.Weight = .regular) -> Font {
        Font(uiFont(size, weight: weight))
    }

    static func sans(_ size: CGFloat, weight: UIFont.Weight = .regular) -> Font {
        Font(uiFont(size, weight: weight, family: .sans))
    }

    /// 小组件专用固定字号字体：不随系统 Dynamic Type 放大，衬线体也不乘 1.044，避免在 2×2 固定方格内引发时间与数字截断。
    static func widgetUIFont(_ size: CGFloat, weight: UIFont.Weight = .regular, family: Family = .sans) -> UIFont {
        let axes: (serif: Double, figtree: Double)
        if weight.rawValue >= UIFont.Weight.bold.rawValue { axes = (620, 700) }
        else if weight.rawValue >= UIFont.Weight.semibold.rawValue { axes = (560, 605) }
        else if weight.rawValue >= UIFont.Weight.medium.rawValue { axes = (500, 495) }
        else { axes = (420, 425) }

        let chinese = chineseFontName(weight)
        let familyName = family == .sans ? sansFamily : serifFamily
        let wght = family == .sans ? axes.figtree : axes.serif
        let key = "widget:\(familyName):\(wght):\(chinese):\(size)" as NSString
        if let cached = baseFontCache.object(forKey: key) {
            return cached
        }
        var variations: [NSNumber: NSNumber] = [wghtAxis: NSNumber(value: wght)]
        if family == .serif { variations[opszAxis] = 72 }
        let fallback = UIFontDescriptor(name: chinese, size: size)
        let descriptor = UIFontDescriptor(fontAttributes: [
            UIFontDescriptor.AttributeName(rawValue: kCTFontFamilyNameAttribute as String): familyName,
            UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String): variations,
            UIFontDescriptor.AttributeName.cascadeList: [fallback]
        ])
        let font = UIFont(descriptor: descriptor, size: size)
        baseFontCache.setObject(font, forKey: key)
        return font
    }

    static func widgetSerif(_ size: CGFloat, weight: UIFont.Weight = .regular) -> Font {
        Font(widgetUIFont(size, weight: weight, family: .serif))
    }

    static func widgetSans(_ size: CGFloat, weight: UIFont.Weight = .regular) -> Font {
        Font(widgetUIFont(size, weight: weight, family: .sans))
    }

    static func mono(_ size: CGFloat, weight: UIFont.Weight = .regular) -> Font {
        let adjusted = adjustedSize(size)
        let category = UITraitCollection.current.preferredContentSizeCategory.rawValue
        let key = "\(weight.rawValue):\(adjusted):\(category)" as NSString
        if let cached = monoFontCache.object(forKey: key) {
            return Font(cached)
        }
        let base = UIFont.monospacedSystemFont(ofSize: adjusted, weight: weight)
        let scaled = UIFontMetrics.default.scaledFont(for: base)
        monoFontCache.setObject(scaled, forKey: key)
        return Font(scaled)
    }

    private static func chineseFontName(_ weight: UIFont.Weight) -> String {
        if weight.rawValue >= UIFont.Weight.semibold.rawValue { return "PingFangSC-Semibold" }
        if weight.rawValue >= UIFont.Weight.medium.rawValue { return "PingFangSC-Medium" }
        return "PingFangSC-Regular"
    }

    static func mixedSans(_ text: String, size: CGFloat, weight: UIFont.Weight = .regular) -> AttributedString {
        let adjusted = adjustedSize(size)
        let category = UITraitCollection.current.preferredContentSizeCategory.rawValue
        let cacheKey: NSString? = text.count <= 160 ? "\(adjusted):\(weight.rawValue):\(category):\(text)" as NSString : nil
        if let cacheKey, let cached = mixedSansCache.object(forKey: cacheKey) {
            return cached.value
        }
        var result = isolatingFallbacks(text)
        let scaled = UIFontMetrics.default.scaledValue(for: adjusted)
        guard let chinese = UIFont(name: chineseFontName(weight), size: scaled) else { return result }
        let chineseFont = Font(chinese)
        var index = result.startIndex
        var start: AttributedString.Index?
        for character in text {
            let isChinese = character.unicodeScalars.contains { scalar in
                switch scalar.value {
                case 0x3000...0x303F, 0x3400...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x323AF: true
                default: false
                }
            }
            if isChinese {
                if start == nil { start = index }
            } else if let run = start {
                result[run..<index].font = chineseFont
                start = nil
            }
            index = result.index(afterCharacter: index)
        }
        if let start { result[start..<index].font = chineseFont }
        if let cacheKey { mixedSansCache.setObject(MixedSansBox(result), forKey: cacheKey) }
        return result
    }

    // 将罕见字符各自断成一段，避免系统给同一行相邻的汉字也换字族。
    static func isolatingFallbacks(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        var index = result.startIndex
        for character in text {
            let next = result.index(afterCharacter: index)
            if !covered(character) { result[index..<next].kern = 0.0001 }
            index = next
        }
        return result
    }

    private static let coverageFonts: [CTFont] = [
        CTFontCreateWithName("Figtree-Regular" as CFString, 15, nil),
        CTFontCreateWithName("PingFangSC-Regular" as CFString, 15, nil)
    ]

    private static func covered(_ character: Character) -> Bool {
        if character.isASCII { return true }
        if character.unicodeScalars.count == 1, let v = character.unicodeScalars.first?.value {
            // PingFangSC-Regular covers standard CJK & fullwidth punctuation without CoreText lookup.
            if (0x3000...0x303F).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xFF00...0xFFEF).contains(v) {
                return true
            }
        }
        var units = Array(String(character).utf16)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        return coverageFonts.contains { CTFontGetGlyphsForCharacters($0, &units, &glyphs, units.count) }
    }
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case system = "跟随系统", light = "浅色", dark = "深色"
    var id: String { rawValue }
    var colorScheme: ColorScheme? {
        switch self { case .system: nil; case .light: .light; case .dark: .dark }
    }
}

enum BoardPreference {
    static let appearance = "appearance"
    static let hideAmounts = "hideAmounts"
    static let showUsedQuota = "showUsedQuota"
    static let currency = "displayCurrency"
    static let usdToCNY = "usdToCNY"
    static let exchangeRateFetchedAt = "exchangeRateFetchedAt"
    static let exchangeRateUpdatedAt = "exchangeRateUpdatedAt"
    static let dismissedStaleSources = "dismissedStaleSources"
    static let useLocalCodexGateway = "useLocalCodexGateway"
}

enum BoardTheme {
    static let accent = Color(.displayP3, red: 185 / 255.0, green: 103 / 255.0, blue: 71 / 255.0)
    static let green = Color(red: 0.39, green: 0.51, blue: 0.43)
    // 全 App 共享的分组页底色、卡片底色与分隔线（小组件 target 也引用此文件，因此色值定义在此处）
    static let background = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0x14 / 255.0, green: 0x14 / 255.0, blue: 0x13 / 255.0, alpha: 1) : UIColor(red: 0xF6 / 255.0, green: 0xF6 / 255.0, blue: 0xF6 / 255.0, alpha: 1) })
    static let card = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0x28 / 255.0, green: 0x28 / 255.0, blue: 0x26 / 255.0, alpha: 1) : .white })
    static let line = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0x41 / 255.0, green: 0x41 / 255.0, blue: 0x3C / 255.0, alpha: 1) : UIColor(red: 0xEF / 255.0, green: 0xEF / 255.0, blue: 0xEF / 255.0, alpha: 1) })
    static func number(_ size: CGFloat) -> Font { BoardFont.font(size) }
    static func quotaColor(remaining: Double) -> Color {
        switch QuotaLevel.forRemaining(remaining) {
        case .normal:
            return accent
        case .caution:
            return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
                ? UIColor(red: 0.84, green: 0.68, blue: 0.44, alpha: 1)
                : UIColor(red: 0.71, green: 0.57, blue: 0.38, alpha: 1) })
        case .warning:
            return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
                ? UIColor(red: 0.89, green: 0.47, blue: 0.36, alpha: 1)
                : UIColor(red: 0.76, green: 0.38, blue: 0.34, alpha: 1) })
        case .exhausted:
            return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
                ? UIColor(red: 0.96, green: 0.41, blue: 0.38, alpha: 1)
                : UIColor(red: 0.74, green: 0.25, blue: 0.24, alpha: 1) })
        case nil:
            return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark
                ? UIColor(red: 0.56, green: 0.55, blue: 0.52, alpha: 1)
                : UIColor(red: 0.56, green: 0.56, blue: 0.56, alpha: 1) })
        }
    }
}

enum BoardType {
    static var pageTitle: Font { BoardFont.font(32, weight: .semibold) }
    static let chinesePageTitle = Font(chinesePageTitleUIFont)
    static let chinesePageTitleUIFont = UIFont(name: "PingFangSC-Semibold", size: 34) ?? BoardFont.uiFont(34, weight: .semibold, family: .sans)
    static var cardTitle: Font { BoardFont.font(17, weight: .semibold) }
    static var section: Font { BoardFont.sans(14) }
    static var body: Font { BoardFont.sans(16) }
    static var caption: Font { BoardFont.sans(13) }
    static var small: Font { BoardFont.sans(12) }
}

/// 英文页面大标题（如「TokenBoard」），和「用量」「设置」这类中文大标题占同样的高度，标题下方的第一张卡片才会在同一位置。
/// 中文标题字体不随系统字号缩放，这里也用固定字号；字形使用 Newsreader，与概览页风格一致。
struct LatinPageTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    private static let font: Font = Font(BoardFont.makeBaseFont(32, weight: .semibold, family: .serif))
    var body: some View {
        Text(text).font(Self.font).lineLimit(1)
            .frame(height: BoardType.chinesePageTitleUIFont.lineHeight, alignment: .leading)
    }
}

struct BoardGlassGroup<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        GlassEffectContainer(spacing: 8) { content }
    }
}

struct CardSurface: ViewModifier {
    @Environment(\.boardCardBackground) private var cardBackground
    var padded: Bool = true
    func body(content: Content) -> some View {
        content
            .padding(padded ? 20 : 0)
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }
}

extension EnvironmentValues {
    @Entry var boardCardBackground: Color = BoardTheme.card
}

extension View {
    func boardCard(padded: Bool = true) -> some View { modifier(CardSurface(padded: padded)) }

    func boardGlassCapsule() -> some View {
        glassEffect(.clear.interactive(), in: .capsule)
    }
}

private struct BoardBottomBarHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    /// 底部悬浮 dock 的实际遮挡高度。被 dock 覆盖的滚动容器要在末尾预留这段空间，否则末尾内容会被盖住。
    var boardBottomBarHeight: CGFloat {
        get { self[BoardBottomBarHeightKey.self] }
        set { self[BoardBottomBarHeightKey.self] = newValue }
    }
}

struct PeriodPicker: View {
    @Binding var selection: UsagePeriod
    let identifier: String
    var body: some View {
        Picker("统计周期", selection: $selection) {
            ForEach(UsagePeriod.allCases) { period in
                Text(period.rawValue).tag(period).accessibilityIdentifier("\(identifier).\(period.id)")
            }
        }.pickerStyle(.segmented).accessibilityIdentifier(identifier)
    }
}

/// 首次载入时的占位卡片：形状接近真实卡片，带一道缓慢扫过的微光，代替居中的转圈。
struct SkeletonCard: View {
    var lines: [CGFloat] = [0.42, 0.9, 0.7]
    var height: CGFloat = 120

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, width in
                GeometryReader { proxy in
                    Capsule().fill(Color.primary.opacity(0.07))
                        .frame(width: proxy.size.width * width, height: index == 0 ? 16 : 11)
                }.frame(height: index == 0 ? 16 : 11)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .topLeading)
        .boardCard()
        .modifier(SkeletonShimmer())
        .accessibilityHidden(true)
    }
}

struct SkeletonShimmer: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = -0.5

    func body(content: Content) -> some View {
        content
            .overlay {
                if !reduceMotion {
                    GeometryReader { proxy in
                        LinearGradient(colors: [.clear, Color.primary.opacity(0.08), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: proxy.size.width * 0.5)
                            .offset(x: proxy.size.width * phase)
                    }
                    .mask { content }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: false)) { phase = 1 }
            }
    }
}

/// 概览页首次载入的占位：用量卡 + 两张额度卡 + 余额区。
struct OverviewSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SkeletonCard(lines: [0.35, 0.6, 0.9], height: 196)
            SkeletonCard(lines: [0.3, 0.85, 0.85]).padding(.top, 34)
            SkeletonCard(lines: [0.3, 0.85, 0.85])
        }
        .accessibilityElement()
        .accessibilityLabel("正在载入概览")
    }
}

struct PressFeedback: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.975 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.82), value: configuration.isPressed)
    }
}

struct PlanBadge: View {
    let title: String
    var body: some View {
        Text(title).font(BoardFont.sans(12, weight: .medium))
            .padding(.horizontal, 9).padding(.vertical, 5)
            .overlay(Capsule().strokeBorder(BoardTheme.line, lineWidth: 1))
    }
}

struct ProviderIcon: View {
    let id: String
    let symbol: String
    var color: Color = .primary
    var size: CGFloat = 42
    private var baseID: String {
        id.split(separator: "@", maxSplits: 1).first.map(String.init) ?? id
    }
    private var imageName: String {
        switch baseID {
        case "codex": "BrandCodex"
        case "claude": "BrandClaude"
        case "antigravity": "BrandAntigravity"
        case "workbuddy": "BrandWorkBuddy"
        case "grok": "BrandGrok"
        case "museai": "BrandMuse"
        case "liangxin": "BrandLiangxin"
        case "deepseek": "BrandDeepSeek"
        case "kiro": "BrandKiro"
        case "devin": "BrandDevin"
        case "cursor": "CodeHarnessCursor"
        case "windsurf": "BrandWindsurf"
        default: baseID.hasPrefix("vpn") ? "BrandVpn" : "BrandRelay"
        }
    }
    var body: some View {
        Image(imageName).renderingMode(baseID == "claude" ? .original : .template)
            .resizable().scaledToFit().foregroundStyle(color)
            .frame(width: size * 0.57, height: size * 0.57)
        .frame(width: size, height: size)
        .background(color.opacity(0.065), in: RoundedRectangle(cornerRadius: size * 0.3))
        .accessibilityHidden(true)
    }
}

struct ModelIcon: View {
    let name: String
    let providerID: String
    var size: CGFloat = 30

    private var imageName: String {
        let model = name.lowercased()
        let baseProvider = providerID.split(separator: "@", maxSplits: 1).first.map(String.init) ?? providerID
        if baseProvider == "antigravity" || model.contains("gemini") { return "BrandAntigravity" }
        if model.contains("deepseek") { return "BrandDeepSeek" }
        if model.contains("kimi") { return "BrandKimi" }
        if model.contains("claude") { return "BrandClaude" }
        if model.hasPrefix("gpt-") || model.hasPrefix("o1") || model.hasPrefix("o3") { return "BrandCodex" }
        if model.contains("grok") { return "BrandGrok" }
        if baseProvider == "museai" { return "BrandMuse" }
        if baseProvider == "workbuddy" { return "BrandWorkBuddy" }
        if baseProvider == "kiro" { return "BrandKiro" }
        if baseProvider == "windsurf" { return "BrandWindsurf" }
        if baseProvider == "cursor" { return "CodeHarnessCursor" }
        if baseProvider == "devin" || model.hasPrefix("swe-") { return "BrandDevin" }
        return "BrandRelay"
    }

    var body: some View {
        Image(imageName).renderingMode(.template).resizable().scaledToFit()
            .frame(width: size * 0.58, height: size * 0.58)
            .frame(width: size, height: size)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: size * 0.3))
            .accessibilityHidden(true)
    }
}

struct SegmentedMeter: View {
    let fraction: Double
    var color: Color = BoardTheme.accent
    var height: CGFloat = 13
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Canvas { context, size in
            let isCompact = size.width < 95
            let spacing: CGFloat = isCompact ? 1.5 : 2
            let minCount = isCompact ? 10 : 20
            let count = max(minCount, Int(size.width / 6))
            let barWidth = max(1, (size.width - spacing * CGFloat(count - 1)) / CGFloat(count))
            let cornerRadius = min(1.5, max(0.8, size.height * 0.28))
            let clamped = min(1, max(0, fraction))
            let inactiveOpacity = contrast == .increased ? 0.3 : 0.14
            let activeStyle = GraphicsContext.Shading.color(color)
            let inactiveStyle = GraphicsContext.Shading.color(color.opacity(inactiveOpacity))

            for i in 0..<count {
                let x = CGFloat(i) * (barWidth + spacing)
                let rect = CGRect(x: x, y: 0, width: barWidth, height: size.height)
                let path = Path(roundedRect: rect, cornerRadius: cornerRadius)
                let isFilled = Double(i) / Double(count) < clamped
                context.fill(path, with: isFilled ? activeStyle : inactiveStyle)
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

struct DemoNotice: View {
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(BoardTheme.accent).frame(width: 5, height: 5)
            Text("演示数据").font(BoardFont.sans(12, weight: .medium))
        }.foregroundStyle(BoardTheme.accent)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(BoardTheme.accent.opacity(0.08), in: Capsule())
    }
}
