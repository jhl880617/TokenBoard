#if TOKENBOARD_SNAPSHOT_CHECKS
import Foundation
#else
import SwiftUI
import WidgetKit

struct TokenEntry: TimelineEntry {
    let date: Date
    let snapshot: DashboardSnapshot?
    let serviceID: String?
    var serviceName: String? = nil
    let isOffline: Bool
    let showUsed: Bool
    let hideAmounts: Bool
    let appearance: String
}
#endif

struct WidgetServiceTarget {
    let accountID: String
    let trackKey: String?

    static func parseQuota(_ serviceID: String?) -> WidgetServiceTarget? {
        guard let serviceID, serviceID.hasPrefix("quota:") else { return nil }
        let raw = String(serviceID.dropFirst("quota:".count))
        if let hash = raw.firstIndex(of: "#") {
            let accountID = String(raw[..<hash])
            let track = String(raw[raw.index(after: hash)...])
            return WidgetServiceTarget(accountID: accountID, trackKey: track.isEmpty ? nil : track)
        }
        return WidgetServiceTarget(accountID: raw, trackKey: nil)
    }

    static func parseBalanceID(_ serviceID: String?) -> String? {
        guard let serviceID, serviceID.hasPrefix("balance:") else { return nil }
        let raw = String(serviceID.dropFirst("balance:".count))
        return raw.isEmpty ? nil : raw
    }

    static func makeQuotaID(accountID: String, trackKey: String? = nil) -> String {
        guard let trackKey, !trackKey.isEmpty else { return "quota:" + accountID }
        return "quota:\(accountID)#\(trackKey)"
    }

    static func fallbackEntityName(for serviceID: String) -> String {
        if let target = parseQuota(serviceID) {
            let provider = fallbackProviderName(for: target.accountID)
            if let trackKey = target.trackKey {
                let track = fallbackTrackName(providerID: target.accountID, trackKey: trackKey)
                return track.isEmpty ? provider : "\(provider) · \(track)"
            }
            return provider
        }
        if let balanceID = parseBalanceID(serviceID) {
            return fallbackProviderName(for: balanceID)
        }
        return "TokenBoard"
    }

    static func fallbackHeaderName(for serviceID: String, savedName: String?) -> String {
        if let target = parseQuota(serviceID) {
            if let trackKey = target.trackKey {
                let track = fallbackTrackName(providerID: target.accountID, trackKey: trackKey)
                if !track.isEmpty { return track }
            }
            if let savedName, !savedName.isEmpty { return savedName }
            return fallbackProviderName(for: target.accountID)
        }
        if let savedName, !savedName.isEmpty { return savedName }
        if let balanceID = parseBalanceID(serviceID) {
            return fallbackProviderName(for: balanceID)
        }
        return "TokenBoard"
    }

    private static func fallbackProviderName(for id: String) -> String {
        switch id.lowercased() {
        case "codex": "Codex"
        case "claude": "Claude"
        case "antigravity": "Antigravity"
        case "grok": "Grok"
        case "museai": "Muse"
        case "workbuddy": "WorkBuddy"
        case "liangxin": "良心云"
        case "deepseek": "DeepSeek"
        case "kiro": "Kiro"
        case "devin": "Devin"
        case "cursor": "Cursor"
        case "grok-build": "Grok Build"
        case "windsurf": "Windsurf"
        default: id.hasPrefix("vpn") ? "机场订阅" : id
        }
    }

    private static func fallbackTrackName(providerID: String, trackKey: String) -> String {
        if providerID.lowercased() == "antigravity" {
            switch trackKey.lowercased() {
            case "gemini": return "Gemini"
            case "3p": return "Claude & GPT"
            default: break
            }
        }
        return trackKey
    }
}

/// 只比较小组件绑定的账户及子额度，其他服务的更新不能替它刷新时间。
struct WidgetRefresh {
    let cached: DashboardSnapshot?
    private let quota: WidgetServiceTarget?
    private let balanceID: String?
    private let sourceID: String?
    private let appOnly: Bool

    init(serviceID: String?, cached: DashboardSnapshot?) {
        self.cached = cached
        quota = WidgetServiceTarget.parseQuota(serviceID)
        balanceID = WidgetServiceTarget.parseBalanceID(serviceID)
        if let quota {
            sourceID = "quota:" + quota.accountID
            let source = cached?.accounts.first { $0.id == quota.accountID }?.quotaSource
            // 旧快照缺少来源时兼容旧网关，只跳过能确认属于 T3 的多实例。
            appOnly = source.map { $0 == .t3 } ?? quota.accountID.contains("@")
        } else if let balanceID {
            sourceID = "balance:" + balanceID
            appOnly = balanceID == "chat-direct" || balanceID.hasPrefix("vpnlocal-")
        } else {
            sourceID = nil
            appOnly = true
        }
    }

    private struct Reading {
        let date: Date
        let hasValue: Bool
        let stale: Bool
    }

    private func reading(_ snapshot: DashboardSnapshot?, now: Date) -> Reading? {
        guard let snapshot, let sourceID else { return nil }
        let stale = !appOnly && (snapshot.isStale == true
            || snapshot.staleSources?.contains(sourceID) == true
            || snapshot.refreshingSources?.contains(sourceID) == true)
        if let quota, let account = snapshot.accounts.first(where: { $0.id == quota.accountID }) {
            let windows = account.windows(forTrack: quota.trackKey)
            // 无权限、上游异常等状态也有自己的观测时间。其他子额度不能替代所选子额度。
            guard !windows.isEmpty || (account.windows.isEmpty && account.normalizedStatusMessage != nil) else { return nil }
            let valid = windows.contains { ($0.resetAt ?? .distantFuture) > now }
            return Reading(date: account.observedAt ?? snapshot.generatedAt, hasValue: valid,
                           stale: stale || !valid || account.isUpstreamIssue || account.normalizedStatusMessage != nil)
        }
        if let balanceID, let balance = snapshot.balances.first(where: { $0.id == balanceID }) {
            let value = balance.value.trimmingCharacters(in: .whitespacesAndNewlines)
            let valid = balance.remainingAmount != nil || (!value.isEmpty && value != "—")
            return Reading(date: balance.observedAt ?? snapshot.generatedAt, hasValue: valid, stale: stale || !valid)
        }
        return nil
    }

    func shouldFetch(now: Date = .now) -> Bool {
        guard !appOnly else { return false }
        guard let saved = reading(cached, now: now) else { return true }
        return saved.stale || now.timeIntervalSince(saved.date) >= 90
    }

    func resolve(remote: DashboardSnapshot?, attempted: Bool, now: Date) -> (snapshot: DashboardSnapshot?, offline: Bool) {
        let saved = reading(cached, now: now)
        if attempted, !appOnly {
            guard let incoming = reading(remote, now: now),
                  incoming.date >= (saved?.date ?? .distantPast),
                  incoming.hasValue || saved?.hasValue != true else { return (cached, true) }
            return (remote, incoming.stale || now.timeIntervalSince(incoming.date) > 30 * 60)
        }
        guard let saved else { return (cached, !appOnly && cached?.isStale == true) }
        return (cached, saved.stale || now.timeIntervalSince(saved.date) > 30 * 60)
    }

    func schedule(snapshot: DashboardSnapshot?, offline: Bool, now: Date) -> (resets: [Date], reloadAt: Date) {
        let next = now.addingTimeInterval(offline ? 10 * 60 : 30 * 60)
        guard let quota, let account = snapshot?.accounts.first(where: { $0.id == quota.accountID }) else {
            return ([], next)
        }
        // 即使下一次联网刷新要等五分钟，也预先安排期间每次额度重置时的本地展示。
        let dates = Set(account.windows(forTrack: quota.trackKey).compactMap(\.resetAt))
            .filter { $0 > now && $0 < next }.sorted()
        guard let first = dates.first else { return ([], next) }
        let reloadAt = max(now.addingTimeInterval(5 * 60), first.addingTimeInterval(5))
        return (dates.filter { $0 <= reloadAt }, reloadAt)
    }
}

#if !TOKENBOARD_SNAPSHOT_CHECKS
struct TokenWidgetView: View {
    let entry: TokenEntry
    private var colorScheme: ColorScheme? {
        switch entry.appearance { case "浅色": .light; case "深色": .dark; default: nil }
    }
    /// 严格按已绑定的 serviceID 匹配，绝不自动替补为 accounts.first，避免某订阅掉线或新增服务时顶掉现有小组件。
    private var quotaTarget: WidgetServiceTarget? {
        WidgetServiceTarget.parseQuota(entry.serviceID)
    }
    private var account: ProviderAccount? {
        guard let snapshot = entry.snapshot, let target = quotaTarget else { return nil }
        return snapshot.accounts.first { $0.id == target.accountID }
    }
    private var selectedTrackKey: String? { quotaTarget?.trackKey }
    private var displayedWindows: [QuotaWindow] {
        account?.visibleWindows(forTrack: selectedTrackKey, asOf: entry.date) ?? []
    }
    private var allWindowsExpiredAtEntryDate: Bool {
        account?.hasExpiredWindows(forTrack: selectedTrackKey, asOf: entry.date) == true
    }
    private var balance: BalanceAccount? {
        guard let snapshot = entry.snapshot, let balanceID = WidgetServiceTarget.parseBalanceID(entry.serviceID) else {
            return nil
        }
        return snapshot.balances.first { $0.id == balanceID }
    }
    private var resolvedEntityID: String? {
        account?.id ?? balance?.id ?? quotaTarget?.accountID ?? WidgetServiceTarget.parseBalanceID(entry.serviceID)
    }
    private var icon: String {
        let baseID = resolvedEntityID?.split(separator: "@", maxSplits: 1).first.map(String.init) ?? resolvedEntityID
        return switch baseID {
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
        case "cursor": "CodeHarnessCursor"
        case "windsurf": "BrandWindsurf"
        default: (baseID ?? "").hasPrefix("vpn") ? "BrandVpn" : "BrandRelay"
        }
    }
    private enum HeaderTimestampMode {
        case fullTop
        case compactTop
        case bottom
    }

    var body: some View {
        GeometryReader { geometry in
            content(timestampMode: headerTimestampMode(width: geometry.size.width))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
            .padding(12)
            .font(BoardFont.widgetSans(12))
            .containerBackground(for: .widget) { BoardTheme.card }
            .environment(\.colorScheme, colorScheme ?? currentScheme)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .privacySensitive()
    }
    @Environment(\.colorScheme) private var currentScheme
    private var observedAt: Date? { account?.observedAt ?? balance?.observedAt }
    private var providerName: String {
        if let account {
            if let trackKey = selectedTrackKey,
               let group = account.allTrackGroups.first(where: { $0.id == trackKey }),
               !group.title.isEmpty {
                return group.title
            }
            return account.displayName
        }
        return balance?.name ?? ""
    }
    private var usesCompactHeader: Bool { account != nil && displayedWindows.count >= 3 }
    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
    private var updateTime: String { observedAt.map { Self.clockFormatter.string(from: $0) } ?? "—" }
    private var updateText: String { (entry.isOffline ? "缓存 · " : "") + "更新于 " + updateTime }
    private var compactUpdateText: String { (entry.isOffline ? "缓存 " : "") + updateTime }
    private func headerTimestampMode(width: CGFloat) -> HeaderTimestampMode {
        if balance?.id == "workbuddy" { return .bottom }
        if usesCompactHeader { return .compactTop }
        let nameWidth = (providerName as NSString).size(withAttributes: [.font: BoardFont.widgetUIFont(12, weight: .semibold, family: .serif)]).width
        let timeWidth = (updateText as NSString).size(withAttributes: [.font: BoardFont.widgetUIFont(10, family: .sans)]).width
        // header 为 4 子视图的 HStack(spacing: 4) + Spacer(minLength: 2)：图标 15 + 间距 12 + Spacer 2 + 余量 3 = 32pt。
        if 32 + nameWidth + timeWidth <= width {
            return .fullTop
        }
        return .compactTop
    }
    @ViewBuilder private func content(timestampMode: HeaderTimestampMode) -> some View {
        let timestampAtBottom = timestampMode == .bottom
        if let account, !displayedWindows.isEmpty {
            let windows = displayedWindows
            let trackGroups = selectedTrackKey == nil ? account.visibleTrackGroups(asOf: entry.date) : []
            VStack(alignment: .leading, spacing: 0) {
                header(providerName, timestampMode: timestampMode)
                if windows.count == 1, let window = windows.first {
                    single(window, providerID: account.id, stripTrackPrefix: selectedTrackKey != nil)
                } else if windows.count == 2 {
                    Spacer(minLength: 5)
                    ForEach(Array(windows.prefix(2).enumerated()), id: \.element.id) { index, window in
                        windowRow(window, providerID: account.id, stripTrackPrefix: selectedTrackKey != nil)
                        if index == 0 { Spacer(minLength: 8) }
                    }
                    Spacer(minLength: 5)
                } else if trackGroups.count >= 2 {
                    multiTrackMatrix(groups: Array(trackGroups.prefix(2)), providerID: account.id)
                } else {
                    compactWindowList(windows: Array(windows.prefix(4)), providerID: account.id)
                }
                if timestampAtBottom { timestampFooter }
            }.watermark(icon)
        } else if let balance {
            VStack(alignment: .leading, spacing: 0) {
                header(balance.name, timestampMode: timestampMode)
                balanceContent(balance, timestampAtBottom: timestampAtBottom)
            }.watermark(icon)
        } else if let account, displayedWindows.isEmpty {
            missingServiceSkeleton(
                serviceID: entry.serviceID ?? WidgetServiceTarget.makeQuotaID(accountID: account.id, trackKey: selectedTrackKey),
                account: account
            )
        } else if let serviceID = entry.serviceID {
            missingServiceSkeleton(serviceID: serviceID, account: nil)
        } else {
            unconfiguredSkeleton
        }
    }
    private func missingServiceSkeleton(serviceID: String, account: ProviderAccount?) -> some View {
        let title = account.map { _ in providerName }
            ?? WidgetServiceTarget.fallbackHeaderName(for: serviceID, savedName: entry.serviceName)
        let statusMessage = account?.normalizedStatusMessage
            ?? (allWindowsExpiredAtEntryDate ? "额度已重置，待更新" : nil)
        let isUpstream = account?.isUpstreamIssue == true
        let statusAccent = Color(red: 0.71, green: 0.57, blue: 0.38)
        let trailingText = allWindowsExpiredAtEntryDate ? "待更新" : (statusMessage != nil ? updateTime : (entry.isOffline ? "离线" : "暂无"))
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                WidgetProviderIcon(asset: icon)
                    .foregroundStyle(statusMessage != nil ? .primary : .secondary)
                Text(title)
                    .font(BoardFont.widgetSerif(12, weight: .semibold))
                    .foregroundStyle(statusMessage != nil ? .primary : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Spacer(minLength: 2)
                Text(trailingText)
                    .font(BoardFont.widgetSans(10))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
            .frame(height: 16)
            if let statusMessage {
                Spacer(minLength: 10)
                skeletonQuotaBlock
                Spacer(minLength: 10)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(isUpstream ? statusAccent : Color.secondary.opacity(0.6))
                            .frame(width: 5.5, height: 5.5)
                        Text(statusMessage)
                            .font(BoardFont.widgetSans(10.5, weight: .medium))
                            .foregroundStyle(isUpstream ? Color.primary.opacity(0.85) : Color.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Spacer(minLength: 0)
                    }
                    SegmentedMeter(
                        fraction: 0,
                        color: (isUpstream ? statusAccent : Color.secondary).opacity(0.7),
                        height: 8
                    )
                }
                Spacer(minLength: 2)
            } else {
                Spacer(minLength: 10)
                skeletonQuotaBlock
                Spacer(minLength: 10)
                skeletonQuotaBlock
                Spacer(minLength: 4)
            }
        }
        .watermark(icon)
    }
    private var unconfiguredSkeleton: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Image("BrandTokenBoard")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 15, height: 15)
                    .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                    .accessibilityHidden(true)
                Text("TokenBoard")
                    .font(BoardFont.widgetSerif(12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(height: 16)
            Spacer(minLength: 8)
            skeletonQuotaBlock
            Spacer(minLength: 8)
            Text(entry.snapshot == nil ? "打开 App 更新数据" : "长按编辑选择服务")
                .font(BoardFont.widgetSans(10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
    private var skeletonQuotaBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                VStack(alignment: .leading, spacing: 4) {
                    skeletonPill(width: 52, height: 7)
                    skeletonPill(width: 38, height: 5)
                }
                Spacer(minLength: 4)
                skeletonPill(width: 32, height: 15, cornerRadius: 4)
            }
            SegmentedMeter(fraction: 0, color: .secondary.opacity(0.65), height: 9)
        }
    }
    private func skeletonPill(width: CGFloat, height: CGFloat, cornerRadius: CGFloat = 3) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.primary.opacity(0.08))
            .frame(width: width, height: height)
    }
    private func header(_ name: String, timestampMode: HeaderTimestampMode) -> some View {
        HStack(spacing: 4) {
            WidgetProviderIcon(asset: icon)
            Text(name)
                .font(BoardFont.widgetSerif(12, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.65)
            Spacer(minLength: 2)
            if timestampMode != .bottom {
                Text(timestampMode == .compactTop ? compactUpdateText : updateText)
                    .font(BoardFont.widgetSans(10))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .layoutPriority(1)
            }
        }.frame(height: 16)
    }
    private var timestampFooter: some View {
        infoRow(entry.isOffline ? "离线 · 更新于" : "更新于", updateTime).padding(.top, 3)
    }
    private func windowDisplayTitle(_ window: QuotaWindow, providerID: String, stripTrackPrefix: Bool) -> String {
        stripTrackPrefix ? window.title : window.displayTitle(for: providerID)
    }
    private func single(_ window: QuotaWindow, providerID: String, stripTrackPrefix: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 0)
            Text(windowDisplayTitle(window, providerID: providerID, stripTrackPrefix: stripTrackPrefix))
                .font(BoardFont.widgetSans(12)).foregroundStyle(.secondary).lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                if let n = QuotaDisplay.percentage(remaining: window.remaining, showUsed: entry.showUsed) {
                    Text("\(n)").font(BoardFont.widgetSerif(34)).monospacedDigit()
                    Text("%").font(BoardFont.widgetSans(12)).foregroundStyle(.secondary)
                } else { Text("—").font(BoardFont.widgetSerif(34)) }
                Spacer()
                Text(entry.showUsed ? "已用" : "剩余").font(BoardFont.widgetSans(10)).foregroundStyle(.secondary)
            }.padding(.top, 3)
            if let f = QuotaDisplay.fraction(remaining: window.remaining, showUsed: entry.showUsed) {
                SegmentedMeter(fraction: f, color: BoardTheme.quotaColor(remaining: window.remaining)).padding(.top, 9)
            }
            HStack {
                Text("重置时间").fixedSize()
                Spacer(minLength: 4)
                resetText(window)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .multilineTextAlignment(.trailing)
            }.frame(maxWidth: .infinity, alignment: .trailing)
                .font(BoardFont.widgetSans(10)).foregroundStyle(.secondary).padding(.top, 7)
        }
    }
    private func windowRow(_ window: QuotaWindow, providerID: String, stripTrackPrefix: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .bottom, spacing: 2) {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(windowDisplayTitle(window, providerID: providerID, stripTrackPrefix: stripTrackPrefix)
                        .replacingOccurrences(of: "额度", with: entry.showUsed ? "已用" : "剩余"))
                        .font(BoardFont.widgetSans(11)).lineLimit(1).minimumScaleFactor(0.75)
                    resetText(window)
                        .font(BoardFont.widgetSans(10))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 2)
                if let n = QuotaDisplay.percentage(remaining: window.remaining, showUsed: entry.showUsed) {
                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text("\(n)").font(BoardFont.widgetSerif(23)).monospacedDigit()
                        Text("%").font(BoardFont.widgetSans(10)).foregroundStyle(.secondary)
                    }
                    .fixedSize()
                } else { Text("—").font(BoardFont.widgetSerif(23)).fixedSize() }
            }
            if let f = QuotaDisplay.fraction(remaining: window.remaining, showUsed: entry.showUsed) {
                SegmentedMeter(fraction: f, color: BoardTheme.quotaColor(remaining: window.remaining))
            }
        }
    }
    private func multiTrackMatrix(groups: [QuotaTrackGroup], providerID: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 8)
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                if index > 0 {
                    Rectangle()
                        .fill(BoardTheme.line.opacity(0.85))
                        .frame(height: 0.5)
                        .padding(.vertical, 8)
                }
                trackSection(group, providerID: providerID, showModeBadge: index == 0)
            }
            Spacer(minLength: 4)
        }
    }
    private func trackSection(_ group: QuotaTrackGroup, providerID: String, showModeBadge: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3.5) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(group.title.isEmpty ? "额度" : group.title)
                    .font(BoardFont.widgetSerif(10.5, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.82))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                if showModeBadge {
                    Text(entry.showUsed ? "已用" : "剩余")
                        .font(BoardFont.widgetSans(9.5))
                        .foregroundStyle(.secondary.opacity(0.8))
                }
            }
            if group.windows.count == 1, let window = group.windows.first {
                wideTrackCell(window, providerID: providerID)
            } else {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(Array(group.windows.prefix(2))) { window in
                        compactTrackCell(window, providerID: providerID)
                    }
                }
            }
        }
    }
    private func compactTrackCell(_ window: QuotaWindow, providerID: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(window.compactPeriodLabel(for: providerID))
                    .font(BoardFont.widgetSans(10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Spacer(minLength: 2)
                if let n = QuotaDisplay.percentage(remaining: window.remaining, showUsed: entry.showUsed) {
                    HStack(alignment: .firstTextBaseline, spacing: 0.5) {
                        Text("\(n)")
                            .font(BoardFont.widgetSerif(17))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Text("%")
                            .font(BoardFont.widgetSans(9))
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize()
                } else {
                    Text("—").font(BoardFont.widgetSerif(17))
                }
            }
            if let f = QuotaDisplay.fraction(remaining: window.remaining, showUsed: entry.showUsed) {
                SegmentedMeter(fraction: f, color: BoardTheme.quotaColor(remaining: window.remaining), height: 7)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    private func wideTrackCell(_ window: QuotaWindow, providerID: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(window.compactPeriodLabel(for: providerID))
                        .font(BoardFont.widgetSans(10))
                        .foregroundStyle(.secondary)
                    Text("·")
                        .font(BoardFont.widgetSans(9.5))
                        .foregroundStyle(.tertiary)
                    resetText(window)
                        .font(BoardFont.widgetSans(9.5))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                Spacer(minLength: 4)
                if let n = QuotaDisplay.percentage(remaining: window.remaining, showUsed: entry.showUsed) {
                    HStack(alignment: .firstTextBaseline, spacing: 0.5) {
                        Text("\(n)")
                            .font(BoardFont.widgetSerif(17))
                            .monospacedDigit()
                        Text("%")
                            .font(BoardFont.widgetSans(9))
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize()
                } else {
                    Text("—").font(BoardFont.widgetSerif(17))
                }
            }
            if let f = QuotaDisplay.fraction(remaining: window.remaining, showUsed: entry.showUsed) {
                SegmentedMeter(fraction: f, color: BoardTheme.quotaColor(remaining: window.remaining), height: 7)
            }
        }
    }
    private func compactWindowList(windows: [QuotaWindow], providerID: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 5)
            VStack(alignment: .leading, spacing: windows.count <= 3 ? 7 : 5) {
                ForEach(windows) { window in
                    compactWindowRow(window, providerID: providerID)
                }
            }
            Spacer(minLength: 2)
        }
    }
    private func compactWindowRow(_ window: QuotaWindow, providerID: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(window.displayTitle(for: providerID)
                    .replacingOccurrences(of: "额度", with: entry.showUsed ? "已用" : "剩余"))
                    .font(BoardFont.widgetSans(10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Spacer(minLength: 4)
                if let n = QuotaDisplay.percentage(remaining: window.remaining, showUsed: entry.showUsed) {
                    HStack(alignment: .firstTextBaseline, spacing: 0.5) {
                        Text("\(n)")
                            .font(BoardFont.widgetSerif(14))
                            .monospacedDigit()
                        Text("%")
                            .font(BoardFont.widgetSans(9))
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize()
                } else {
                    Text("—").font(BoardFont.widgetSerif(14))
                }
            }
            if let f = QuotaDisplay.fraction(remaining: window.remaining, showUsed: entry.showUsed) {
                SegmentedMeter(fraction: f, color: BoardTheme.quotaColor(remaining: window.remaining), height: 5)
            }
        }
    }
    private func balanceContent(_ balance: BalanceAccount, timestampAtBottom: Bool) -> some View {
        let isTraffic = balance.unit.uppercased() == "GB"
        return VStack(alignment: .leading, spacing: 6) {
            Spacer(minLength: 0)
            Text(balance.caption).font(BoardFont.widgetSans(12)).foregroundStyle(.secondary).lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(entry.hideAmounts ? "••••" : balance.formattedValue).font(BoardFont.widgetSerif(isTraffic ? 27 : 34))
                    .lineLimit(1).minimumScaleFactor(0.6)
                Text(balance.unit).font(BoardFont.widgetSans(12)).foregroundStyle(.secondary)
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
        HStack { Text(title); Spacer(); Text(value).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7) }
            .font(BoardFont.widgetSans(10)).foregroundStyle(.secondary)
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
        case "BrandVpn": 0.98
        case "BrandRelay": 1.04
        case "BrandWindsurf": 1.08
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
#endif

