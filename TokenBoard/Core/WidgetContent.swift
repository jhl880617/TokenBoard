import SwiftUI
import WidgetKit

struct TokenEntry: TimelineEntry {
    let date: Date
    let snapshot: DashboardSnapshot?
    let serviceID: String?
    let isOffline: Bool
    let showUsed: Bool
    let hideAmounts: Bool
    let appearance: String
}

struct TokenWidgetView: View {
    let entry: TokenEntry
    private var colorScheme: ColorScheme? {
        switch entry.appearance { case "浅色": .light; case "深色": .dark; default: nil }
    }
    private var account: ProviderAccount? {
        guard let snapshot = entry.snapshot else { return nil }
        let id = entry.serviceID ?? snapshot.accounts.first.map { "quota:" + $0.id }
        return snapshot.accounts.first { id == "quota:" + $0.id }
    }
    private var balance: BalanceAccount? {
        guard let snapshot = entry.snapshot else { return nil }
        let id = entry.serviceID ?? (snapshot.accounts.isEmpty ? snapshot.balances.first.map { "balance:" + $0.id } : nil)
        return snapshot.balances.first { id == "balance:" + $0.id }
    }
    private var icon: String {
        switch account?.id ?? balance?.id {
        case "codex": "BrandCodex"
        case "claude": "BrandClaude"
        case "antigravity": "BrandAntigravity"
        case "grok": "BrandGrok"
        case "museai": "BrandMuse"
        case "workbuddy": "BrandWorkBuddy"
        case "liangxin": "BrandLiangxin"
        case "deepseek": "BrandDeepSeek"
        case "kiro": "BrandKiro"
        case "devin": "BrandDevin"
        default: (account?.id ?? balance?.id ?? "").hasPrefix("vpn") ? "BrandLiangxin" : "BrandRelay"
        }
    }
    var body: some View {
        GeometryReader { geometry in
            content(timestampAtBottom: timestampAtBottom(width: geometry.size.width))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
            .padding(12)
            .font(BoardFont.font(12))
            .containerBackground(for: .widget) { BoardTheme.card }
            .environment(\.colorScheme, colorScheme ?? currentScheme)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .privacySensitive()
    }
    @Environment(\.colorScheme) private var currentScheme
    private var observedAt: Date? { account?.observedAt ?? balance?.observedAt }
    private var providerName: String { account?.displayName ?? balance?.name ?? "" }
    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
    private var updateTime: String { observedAt.map { Self.clockFormatter.string(from: $0) } ?? "—" }
    private var updateText: String { (entry.isOffline ? "离线 · " : "") + "更新于 " + updateTime }
    private func timestampAtBottom(width: CGFloat) -> Bool {
        let nameWidth = (providerName as NSString).size(withAttributes: [.font: BoardFont.uiFont(12, weight: .semibold)]).width
        let timeWidth = (updateText as NSString).size(withAttributes: [.font: BoardFont.uiFont(10)]).width
        return balance?.id == "workbuddy" || 15 + 10 + nameWidth + 4 + timeWidth > width
    }
    @ViewBuilder private func content(timestampAtBottom: Bool) -> some View {
        if let account {
            let windows = account.visibleWindows
            VStack(alignment: .leading, spacing: 0) {
                header(account.displayName, timestampAtBottom: timestampAtBottom)
                if windows.count == 1, let window = windows.first {
                    single(window, providerID: account.id)
                } else if windows.count == 2 {
                    Spacer(minLength: 5)
                    ForEach(Array(windows.prefix(2).enumerated()), id: \.element.id) { index, window in
                        windowRow(window, providerID: account.id)
                        if index == 0 { Spacer(minLength: 8) }
                    }
                    Spacer(minLength: 5)
                } else {
                    Spacer(minLength: 4)
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(windows.prefix(4))) { window in
                            compactWindowRow(window, providerID: account.id)
                        }
                    }
                    Spacer(minLength: 2)
                }
                if timestampAtBottom { timestampFooter }
            }.watermark(icon)
        } else if let balance {
            VStack(alignment: .leading, spacing: 0) {
                header(balance.name, timestampAtBottom: timestampAtBottom)
                balanceContent(balance, timestampAtBottom: timestampAtBottom)
            }.watermark(icon)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("TokenBoard").font(BoardFont.font(14, weight: .semibold))
                Spacer()
                Text(entry.snapshot == nil ? "打开 App 更新数据" : "请编辑小组件选择服务")
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }
    private func header(_ name: String, timestampAtBottom: Bool) -> some View {
        HStack(spacing: 5) {
            WidgetProviderIcon(asset: icon)
            Text(name).font(BoardFont.font(12, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.75)
            Spacer(minLength: 2)
            if !timestampAtBottom {
                Text(updateText).font(BoardFont.font(10)).foregroundStyle(.secondary).lineLimit(1)
            }
        }.frame(height: 16)
    }
    private var timestampFooter: some View {
        infoRow(entry.isOffline ? "离线 · 更新于" : "更新于", updateTime).padding(.top, 3)
    }
    private func single(_ window: QuotaWindow, providerID: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 0)
            Text(window.displayTitle(for: providerID)).font(BoardFont.font(12)).foregroundStyle(.secondary).lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                if let n = QuotaDisplay.percentage(remaining: window.remaining, showUsed: entry.showUsed) {
                    Text("\(n)").font(BoardTheme.number(34)).monospacedDigit()
                    Text("%").font(BoardFont.font(12)).foregroundStyle(.secondary)
                } else { Text("—").font(BoardTheme.number(34)) }
                Spacer()
                Text(entry.showUsed ? "已用" : "剩余").font(BoardFont.font(10)).foregroundStyle(.secondary)
            }.padding(.top, 3)
            if let f = QuotaDisplay.fraction(remaining: window.remaining, showUsed: entry.showUsed) {
                SegmentedMeter(fraction: f, color: BoardTheme.quotaColor(remaining: window.remaining)).padding(.top, 9)
            }
            HStack {
                Text("重置时间"); Spacer(minLength: 4)
                resetText(window).lineLimit(1).minimumScaleFactor(0.65).multilineTextAlignment(.trailing)
            }.frame(maxWidth: .infinity, alignment: .trailing)
                .font(BoardFont.font(10)).foregroundStyle(.secondary).padding(.top, 7)
        }
    }
    private func windowRow(_ window: QuotaWindow, providerID: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .bottom, spacing: 2) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(window.displayTitle(for: providerID).replacingOccurrences(of: "额度", with: entry.showUsed ? "已用" : "剩余"))
                        .font(BoardFont.font(11)).lineLimit(1).minimumScaleFactor(0.75)
                    resetText(window).font(BoardFont.font(10)).lineLimit(1).minimumScaleFactor(0.7)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if let n = QuotaDisplay.percentage(remaining: window.remaining, showUsed: entry.showUsed) {
                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text("\(n)").font(BoardTheme.number(24)).monospacedDigit()
                        Text("%").font(BoardFont.font(10)).foregroundStyle(.secondary)
                    }
                } else { Text("—").font(BoardTheme.number(24)) }
            }
            if let f = QuotaDisplay.fraction(remaining: window.remaining, showUsed: entry.showUsed) {
                SegmentedMeter(fraction: f, color: BoardTheme.quotaColor(remaining: window.remaining))
            }
        }
    }
    private func compactWindowRow(_ window: QuotaWindow, providerID: String) -> some View {
        VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 4) {
                Text(window.displayTitle(for: providerID))
                    .font(BoardFont.font(10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Spacer(minLength: 4)
                if let n = QuotaDisplay.percentage(remaining: window.remaining, showUsed: entry.showUsed) {
                    Text("\(n)%")
                        .font(BoardTheme.number(12))
                        .monospacedDigit()
                } else {
                    Text("—").font(BoardTheme.number(12))
                }
            }
            if let f = QuotaDisplay.fraction(remaining: window.remaining, showUsed: entry.showUsed) {
                SegmentedMeter(fraction: f, color: BoardTheme.quotaColor(remaining: window.remaining))
                    .frame(height: 4)
            }
        }
    }
    private func balanceContent(_ balance: BalanceAccount, timestampAtBottom: Bool) -> some View {
        let isTraffic = balance.unit.uppercased() == "GB"
        return VStack(alignment: .leading, spacing: 6) {
            Spacer(minLength: 0)
            Text(balance.caption).font(BoardFont.font(12)).foregroundStyle(.secondary).lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(entry.hideAmounts ? "••••" : balance.formattedValue).font(BoardTheme.number(isTraffic ? 27 : 34))
                    .lineLimit(1).minimumScaleFactor(0.6)
                Text(balance.unit).font(BoardFont.font(12)).foregroundStyle(.secondary)
            }
            if isTraffic, let fraction = balance.remainingFraction {
                SegmentedMeter(fraction: entry.hideAmounts ? 0 : fraction,
                               color: entry.hideAmounts ? .secondary : BoardTheme.quotaColor(remaining: fraction)).padding(.vertical, 3)
            }
            if let total = balance.totalAmount, let remaining = balance.remainingAmount, balance.remainingFraction != nil {
                let totalLabel = isTraffic ? "总流量" : (balance.unit == "积分" ? "总积分" : "总余额")
                let usedLabel = balance.unit == "积分" ? "已用积分" : "已用余额"
                infoRow(totalLabel, entry.hideAmounts ? "••••" : "\(UsageFormat.amount(total))\(isTraffic ? " " + balance.unit : "")")
                if !isTraffic { infoRow(usedLabel, entry.hideAmounts ? "••••" : UsageFormat.amount(total - remaining)) }
            }
            if isTraffic, let expiry = balance.expiresAt {
                infoRow("到期时间", expiry.formatted(.dateTime.month().day()))
            }
            if timestampAtBottom {
                infoRow(entry.isOffline ? "离线 · 更新于" : "更新于", updateTime)
            }
        }
    }
    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack { Text(title); Spacer(); Text(value).lineLimit(1).minimumScaleFactor(0.7) }
            .font(BoardFont.font(10)).foregroundStyle(.secondary)
    }
    private func resetText(_ window: QuotaWindow) -> Text {
        if let resetAt = window.resetAt, resetAt > entry.date {
            return Text("\(resetAt, style: .relative)后重置")
        }
        return Text(window.resetText(at: entry.date))
    }
}

struct WidgetProviderIcon: View {
    let asset: String

    private var scale: CGFloat {
        switch asset {
        case "BrandCodex": 0.92
        case "BrandGrok": 1.12
        case "BrandWorkBuddy": 1.45
        case "BrandLiangxin": 0.95
        case "BrandDeepSeek": 1.05
        case "BrandRelay": 1.3
        default: 1
        }
    }
    private var adjustment: CGSize {
        switch asset {
        case "BrandWorkBuddy": CGSize(width: -0.8, height: -0.1)
        default: .zero
        }
    }
    var body: some View {
        Image(asset).renderingMode(.template).resizable().scaledToFit()
            .frame(width: 15, height: 15)
            .scaleEffect(scale)
            .offset(x: adjustment.width, y: adjustment.height)
            .frame(width: 15, height: 15)
            .accessibilityHidden(true)
    }
}

private extension View {
    func watermark(_ icon: String) -> some View {
        overlay(alignment: .bottomTrailing) {
            Image(icon).renderingMode(.template).resizable().scaledToFit()
                .foregroundStyle(Color.primary.opacity(0.035)).frame(width: 94, height: 94)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

