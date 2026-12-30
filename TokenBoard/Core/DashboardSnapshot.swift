import Foundation
import Observation
#if !WIDGET_EXTENSION && !TOKENBOARD_SNAPSHOT_CHECKS
import WidgetKit
#endif

// The native app owns presentation. A future authenticated Mac API can replace
// this repository without teaching the phone how to scan desktop session files.
protocol SnapshotRepository: Sendable {
    func fetchSnapshot() async throws -> DashboardSnapshot
    func fetchSnapshot(force: Bool) async throws -> DashboardSnapshot
    func fetchSettledSnapshot() async throws -> DashboardSnapshot
    func cachedSnapshot() async -> DashboardSnapshot?
    func cacheWarning() async -> String?
}

extension SnapshotRepository {
    func fetchSnapshot(force: Bool) async throws -> DashboardSnapshot { try await fetchSnapshot() }
    func fetchSettledSnapshot() async throws -> DashboardSnapshot { try await fetchSnapshot() }
    func cachedSnapshot() async -> DashboardSnapshot? { nil }
    func cacheWarning() async -> String? { nil }
}

enum ConnectionError: Error {
    case invalid, keychain, unauthorized, forbidden, server(Int), badResponse, invalidData
}

enum SnapshotRequest {
    static func load(
        perform: () async throws -> (Data, URLResponse),
        allowsRetry: Bool = true,
        waitBeforeRetry: () async throws -> Void = { try await Task.sleep(for: .milliseconds(800)) }
    ) async throws -> Data {
        for attempt in 0...(allowsRetry ? 1 : 0) {
            do {
                let (data, response) = try await perform()
                guard let http = response as? HTTPURLResponse else { throw ConnectionError.badResponse }
                switch http.statusCode {
                case 200: break
                case 401: throw ConnectionError.unauthorized
                case 403: throw ConnectionError.forbidden
                default: throw ConnectionError.server(http.statusCode)
                }
                guard data.count <= 8_000_000 else { throw ConnectionError.invalidData }
                return data
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                guard allowsRetry && attempt == 0 && shouldRetry(error) else { throw error }
                try await waitBeforeRetry()
            }
        }
        throw ConnectionError.badResponse
    }

    private static func shouldRetry(_ error: Error) -> Bool {
        if case ConnectionError.server(let status) = error { return (500...599).contains(status) }
        guard let error = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
                .dnsLookupFailed, .notConnectedToInternet].contains(error.code)
    }

    static func description(for error: Error) -> String {
        switch error {
        case ConnectionError.invalid: return "连接地址无效，请检查数据连接。"
        case ConnectionError.keychain: return "无法读取访问密钥，请检查数据连接。"
        case ConnectionError.unauthorized: return "认证已失效，请重新配对或检查访问密钥。"
        case ConnectionError.forbidden: return "服务拒绝访问，请检查网络或入口规则。"
        case ConnectionError.server(let status) where (502...530).contains(status):
            return "无法连接 Mac，请确认电脑已开机并保持网络畅通。"
        case ConnectionError.server:
            return "服务暂时无法响应，请稍后重试。"
        case ConnectionError.badResponse: return "服务返回异常，请稍后重试。"
        case ConnectionError.invalidData, is DecodingError: return "数据格式暂时无法解析，请稍后重试。"
        case let error as URLError where error.code == .timedOut: return "连接超时，请确认 Mac 已开机并检查网络。"
        case is URLError: return "无法连接 Mac，请确认电脑已开机并保持网络畅通。"
        default: return "暂时无法刷新，请稍后重试。"
        }
    }
}

enum SnapshotCache {
    static func persist(file: () throws -> Void, shared: () throws -> Void) -> String? {
        var warnings: [String] = []
        do { try file() } catch { warnings.append("离线缓存保存失败") }
        do { try shared() } catch { warnings.append("小组件共享缓存保存失败") }
        return warnings.isEmpty ? nil : "数据已更新，但" + warnings.joined(separator: "、") + "。"
    }
}

enum UsageSourcePolicy {
    static func name(_ source: String, provider: String) -> String {
        if ["codex", "openai-codex"].contains(provider.lowercased()), source.lowercased() == "openai" {
            return "Codex"
        }
        return source
    }

    static func isVisible(_ id: String) -> Bool {
        let normalized = id.lowercased().filter { $0.isLetter || $0.isNumber }
        return normalized != "ciyuan" && normalized != "commandcode"
    }

    /// 匹配来源筛选：当按基础服务（如 "antigravity"）筛选时，同时聚合同一服务按本地目录拆出的 `@source-*` 子源。
    static func matches(_ id: String, filter providerID: String?) -> Bool {
        guard isVisible(id) else { return false }
        guard let providerID else { return true }
        return id == providerID || id.hasPrefix(providerID + "@source-")
    }
}

struct UsageMatchKey: Codable, Hashable, Sendable {
    let normalizedHost: String
    let keyHashPrefix: String
}

struct DashboardSnapshot: Codable, Sendable {
    let generatedAt: Date
    let isDemo: Bool
    let accounts: [ProviderAccount]
    let balances: [BalanceAccount]
    let usage: [UsageSummary]
    var dailyActivity: DailyActivity? = nil
    var isStale: Bool? = nil
    var kiroUsage: [KiroUsage]? = nil
    var matchKeys: [UsageMatchKey]? = nil
    var monthlyActivity: DailyActivity? = nil
    var timeZone: String? = nil
    var refreshingSources: [String]? = nil
    var staleSources: [String]? = nil
    var t3Windows: [UsageSummary]? = nil

    func usageSummary(for period: UsagePeriod, providerID: String? = nil, model: String? = nil) -> UsageSummary? {
        usage.first { $0.period == period }?.filtered(providerID: providerID, model: model)
    }

    func t3Summary(for window: T3UsageWindow, providerID: String? = nil, model: String? = nil) -> UsageSummary? {
        t3Windows?.first { $0.window == window }?.filtered(providerID: providerID, model: model)
    }

    func usageOutsideT3(for period: UsagePeriod, providerID: String? = nil) -> UsageSummary? {
        guard var summary = usageSummary(for: period, providerID: providerID) else { return nil }
        summary.models.removeAll { $0.id.hasPrefix("t3:") }
        let previous = summary.models.compactMap(\.previousTokenCount)
        summary.previousTokenCount = previous.isEmpty ? nil : previous.reduce(0, +)
        return summary
    }

    var availableUsageProviders: [(id: String, name: String)] {
        var names: [String: String] = [:]
        for day in (monthlyActivity ?? dailyActivity)?.days ?? [] {
            for model in day.matching(nil) { names[model.providerID] = model.source }
        }
        for model in usage.flatMap(\.models) where UsageSourcePolicy.isVisible(model.providerID) && (model.tokenCount > 0 || model.requestCount > 0) {
            names[model.providerID] = model.source
        }
        for model in (t3Windows ?? []).flatMap(\.models) where UsageSourcePolicy.isVisible(model.providerID) {
            names[model.providerID] = model.source
        }
        for account in accounts where names[account.id] != nil { names[account.id] = account.displayName }
        for account in balances where names[account.id] != nil { names[account.id] = account.name }
        return names.map { (id: $0.key, name: UsageSourcePolicy.name($0.value, provider: $0.key)) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 只替换余额卡片，其余字段原样保留（用于合并手机直连读到的机场流量）。
    func replacingBalances(_ balances: [BalanceAccount]) -> DashboardSnapshot {
        DashboardSnapshot(generatedAt: generatedAt, isDemo: isDemo, accounts: accounts, balances: balances,
                          usage: usage, dailyActivity: dailyActivity, isStale: isStale,
                          kiroUsage: kiroUsage, matchKeys: matchKeys, monthlyActivity: monthlyActivity,
                          timeZone: timeZone, refreshingSources: refreshingSources, staleSources: staleSources, t3Windows: t3Windows)
    }
}

struct KiroUsage: Codable, Sendable {
    let period: UsagePeriod
    let credits: Double
    let requests: Int
    let turns: Int
    let models: [KiroModelUsage]
}

struct KiroModelUsage: Codable, Sendable {
    let name: String
    let credits: Double
    let requests: Int
}

struct DailyModel: Identifiable, Codable, Sendable {
    let id: String
    let name: String
    let providerID: String
    let source: String
    let tokenCount: Int
    let requestCount: Int
    let estimatedCostUSD: Double?
    var unpricedRecords: Int? = nil
    var usageOrigin: String? = nil
    var isPartlyUnpriced: Bool { estimatedCostUSD == nil || (unpricedRecords ?? 0) > 0 }
}

struct ActivityDay: Identifiable, Codable, Sendable {
    let date: String
    let models: [DailyModel]
    var id: String { date }
    var tokenCount: Int { models.reduce(0) { $0 + $1.tokenCount } }
    var requestCount: Int { models.reduce(0) { $0 + $1.requestCount } }
    var estimatedCostUSD: Double? {
        let known = models.compactMap(\.estimatedCostUSD)
        return known.isEmpty ? nil : known.reduce(0, +)
    }
    var hasUnpricedModels: Bool { models.contains { $0.isPartlyUnpriced } }

    func matching(_ providerID: String?) -> [DailyModel] {
        models.filter { UsageSourcePolicy.matches($0.providerID, filter: providerID) }
    }
}

struct DailyActivity: Codable, Sendable {
    let startDate: String
    let endDate: String
    let days: [ActivityDay]

    private static var gregorianCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        calendar.locale = Locale(identifier: "zh_CN")
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        return calendar
    }

    private static func parseDay(_ value: String, calendar: Calendar) -> Date? {
        let parts = value.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    private static func formatDay(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    func retainingHistory(from previous: DailyActivity?) -> DailyActivity {
        guard let previous else { return self }
        var history: [String: [String: DailyModel]] = [:]
        for activity in [previous, self] {
            for day in activity.days where day.date >= activity.startDate && day.date <= activity.endDate {
                for model in day.models {
                    if let saved = history[day.date]?[model.id] {
                        guard model.requestCount >= saved.requestCount, model.tokenCount >= saved.tokenCount else { continue }
                        if model.requestCount == saved.requestCount, model.tokenCount == saved.tokenCount,
                           model.estimatedCostUSD == nil, saved.estimatedCostUSD != nil { continue }
                    }
                    history[day.date, default: [:]][model.id] = model
                }
            }
        }
        return DailyActivity(startDate: min(startDate, previous.startDate), endDate: max(endDate, previous.endDate),
                             days: history.keys.sorted().map { date in
            ActivityDay(date: date, models: history[date, default: [:]].values.sorted { $0.id < $1.id })
        })
    }

    struct Month: Identifiable, Sendable {
        struct ProviderStat: Identifiable, Sendable {
            let id: String
            let name: String
            let tokenCount: Int
            let requestCount: Int
            let estimatedCostUSD: Double?
            let hasUnpricedModels: Bool
            let modelCount: Int
            let tokenShare: Double
            let costShare: Double?
        }

        struct ModelStat: Identifiable, Sendable {
            let id: String
            let name: String
            let providerID: String
            let source: String
            let tokenCount: Int
            let requestCount: Int
            let activeDayCount: Int
            let estimatedCostUSD: Double?
            let hasUnpricedDays: Bool
            let share: Double
        }

        struct PeakDay: Sendable {
            let date: String
            let tokenCount: Int
            let requestCount: Int
            let estimatedCostUSD: Double?
        }

        struct DailyPoint: Identifiable, Sendable {
            let date: String
            let dayDate: Date
            let tokenCount: Int
            var id: String { date }
        }

        let id: String
        let tokenCount: Int
        let days: [ActivityDay]
        let isPartial: Bool
        var hasRecords: Bool { !days.isEmpty }

        var displayTitle: String {
            let parts = id.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 2 else { return id.replacingOccurrences(of: "-", with: " 年 ") + " 月" }
            return "\(parts[0]) 年 \(parts[1]) 月"
        }

        var requestCount: Int {
            days.reduce(0) { $0 + $1.requestCount }
        }

        var estimatedCostUSD: Double? {
            let known = days.flatMap(\.models).compactMap(\.estimatedCostUSD)
            return known.isEmpty ? nil : known.reduce(0, +)
        }

        var hasUnpricedModels: Bool {
            days.contains(where: \.hasUnpricedModels)
        }

        var activeDayCount: Int { days.count }

        var averageTokensPerRequest: Int? {
            requestCount > 0 ? tokenCount / requestCount : nil
        }

        var averageTokensPerActiveDay: Int? {
            activeDayCount > 0 ? tokenCount / activeDayCount : nil
        }

        var averageCostPerActiveDayUSD: Double? {
            guard activeDayCount > 0, let cost = estimatedCostUSD else { return nil }
            return cost / Double(activeDayCount)
        }

        var providerBreakdown: [ProviderStat] {
            let allModels = days.flatMap(\.models)
            guard !allModels.isEmpty else { return [] }
            let totalTokens = max(1, tokenCount)
            let totalCost = estimatedCostUSD
            let grouped = Dictionary(grouping: allModels, by: \.providerID)
            return grouped.map { providerID, entries in
                let groupTokens = entries.reduce(0) { $0 + $1.tokenCount }
                let groupRequests = entries.reduce(0) { $0 + $1.requestCount }
                let knownCosts = entries.compactMap(\.estimatedCostUSD)
                let groupCost = knownCosts.isEmpty ? nil : knownCosts.reduce(0, +)
                let hasUnpriced = entries.contains { $0.isPartlyUnpriced }
                let modelCount = Set(entries.map(\.id)).count
                let primarySource = entries
                    .sorted { lhs, rhs in
                        lhs.tokenCount == rhs.tokenCount ? lhs.id < rhs.id : lhs.tokenCount > rhs.tokenCount
                    }
                    .lazy
                    .map { $0.source.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
                let name = primarySource ?? Self.fallbackProviderLabel(providerID)
                let tokenShare = tokenCount > 0 ? Double(groupTokens) / Double(totalTokens) : 0
                let costShare: Double? = if let totalCost, totalCost > 0, let groupCost {
                    groupCost / totalCost
                } else {
                    nil
                }
                return ProviderStat(
                    id: providerID,
                    name: name,
                    tokenCount: groupTokens,
                    requestCount: groupRequests,
                    estimatedCostUSD: groupCost,
                    hasUnpricedModels: hasUnpriced,
                    modelCount: modelCount,
                    tokenShare: tokenShare,
                    costShare: costShare
                )
            }
            .sorted { lhs, rhs in
                lhs.tokenCount == rhs.tokenCount ? lhs.id < rhs.id : lhs.tokenCount > rhs.tokenCount
            }
        }

        var modelBreakdown: [ModelStat] {
            struct Accumulator {
                var name: String
                var providerID: String
                var source: String
                var tokenCount: Int = 0
                var requestCount: Int = 0
                var dates: Set<String> = []
                var knownCost: Double = 0
                var hasKnownCost: Bool = false
                var hasUnpricedDays: Bool = false
            }

            var map: [String: Accumulator] = [:]
            for day in days {
                for model in day.models {
                    var acc = map[model.id] ?? Accumulator(
                        name: model.name,
                        providerID: model.providerID,
                        source: model.source
                    )
                    if acc.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        acc.source = model.source
                    }
                    acc.tokenCount += model.tokenCount
                    acc.requestCount += model.requestCount
                    acc.dates.insert(day.date)
                    if let cost = model.estimatedCostUSD {
                        acc.knownCost += cost
                        acc.hasKnownCost = true
                    }
                    if model.isPartlyUnpriced { acc.hasUnpricedDays = true }
                    map[model.id] = acc
                }
            }

            let totalTokens = max(1, tokenCount)
            return map.map { id, acc in
                ModelStat(
                    id: id,
                    name: acc.name,
                    providerID: acc.providerID,
                    source: acc.source,
                    tokenCount: acc.tokenCount,
                    requestCount: acc.requestCount,
                    activeDayCount: acc.dates.count,
                    estimatedCostUSD: acc.hasKnownCost ? acc.knownCost : nil,
                    hasUnpricedDays: acc.hasUnpricedDays,
                    share: tokenCount > 0 ? Double(acc.tokenCount) / Double(totalTokens) : 0
                )
            }
            .sorted { lhs, rhs in
                lhs.tokenCount == rhs.tokenCount ? lhs.id < rhs.id : lhs.tokenCount > rhs.tokenCount
            }
        }

        var topProvider: ProviderStat? { providerBreakdown.first }
        var topModel: ModelStat? { modelBreakdown.first }

        var topCostModel: ModelStat? {
            modelBreakdown
                .filter { ($0.estimatedCostUSD ?? 0) > 0 }
                .max { lhs, rhs in
                    let lCost = lhs.estimatedCostUSD ?? 0
                    let rCost = rhs.estimatedCostUSD ?? 0
                    if lCost != rCost { return lCost < rCost }
                    return lhs.tokenCount < rhs.tokenCount
                }
        }

        var peakDay: PeakDay? {
            guard let best = days.max(by: { lhs, rhs in
                lhs.tokenCount == rhs.tokenCount ? lhs.date < rhs.date : lhs.tokenCount < rhs.tokenCount
            }) else { return nil }
            return PeakDay(
                date: best.date,
                tokenCount: best.tokenCount,
                requestCount: best.requestCount,
                estimatedCostUSD: best.estimatedCostUSD
            )
        }

        func monthOverMonthChange(comparedTo previous: Month?) -> Double? {
            guard hasRecords, let previous, previous.hasRecords, previous.tokenCount > 0 else { return nil }
            return (Double(tokenCount) - Double(previous.tokenCount)) / Double(previous.tokenCount) * 100
        }

        func dailySeries(in activity: DailyActivity) -> [DailyPoint] {
            let parts = id.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 2 else { return [] }
            let calendar = DailyActivity.gregorianCalendar
            guard let monthStart = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: 1)),
                  let monthInterval = calendar.dateInterval(of: .month, for: monthStart),
                  let monthEnd = calendar.date(byAdding: .day, value: -1, to: monthInterval.end) else { return [] }

            let rangeStart: Date
            let rangeEnd: Date
            if let parsedStart = DailyActivity.parseDay(activity.startDate, calendar: calendar),
               let parsedEnd = DailyActivity.parseDay(activity.endDate, calendar: calendar) {
                let clampedStart = max(monthStart, parsedStart)
                let clampedEnd = min(monthEnd, parsedEnd)
                if clampedStart <= clampedEnd {
                    rangeStart = clampedStart
                    rangeEnd = clampedEnd
                } else {
                    rangeStart = monthStart
                    rangeEnd = monthEnd
                }
            } else {
                rangeStart = monthStart
                rangeEnd = monthEnd
            }

            let countsByDate = Dictionary(uniqueKeysWithValues: days.map { ($0.date, $0.tokenCount) })
            var points: [DailyPoint] = []
            var cursor = rangeStart
            while cursor <= rangeEnd {
                let dateKey = DailyActivity.formatDay(cursor, calendar: calendar)
                points.append(DailyPoint(date: dateKey, dayDate: cursor, tokenCount: countsByDate[dateKey] ?? 0))
                guard let next = calendar.date(byAdding: .day, value: 1, to: cursor), next > cursor else { break }
                cursor = next
            }
            return points
        }

        func calendarDayCount(in activity: DailyActivity) -> Int {
            max(activeDayCount, dailySeries(in: activity).count)
        }

        private static func fallbackProviderLabel(_ id: String) -> String {
            switch id.lowercased() {
            case "codex": "Codex"
            case "claude": "Claude"
            case "claude_code", "claude-code": "Claude Code"
            case "antigravity": "Antigravity"
            case "workbuddy": "WorkBuddy"
            case "grok": "Grok"
            case "deepseek": "DeepSeek"
            case "direct-chat": "直连对话"
            default: id.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").capitalized
            }
        }
    }

    func months(providerID: String?) -> [Month] {
        let calendar = Self.gregorianCalendar
        guard let start = Self.parseDay(startDate, calendar: calendar),
              let end = Self.parseDay(endDate, calendar: calendar), start <= end,
              var month = calendar.dateInterval(of: .month, for: start)?.start else { return [] }
        let matchingDays = days.filter { $0.date >= startDate && $0.date <= endDate }.compactMap { day -> ActivityDay? in
            let models = day.matching(providerID)
            return models.isEmpty ? nil : ActivityDay(date: day.date, models: models)
        }
        let daysByMonth = Dictionary(grouping: matchingDays) { String($0.date.prefix(7)) }
        var result: [Month] = []
        while month <= end {
            let parts = calendar.dateComponents([.year, .month], from: month)
            let id = String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
            let monthDays = (daysByMonth[id] ?? []).sorted { $0.date > $1.date }
            let total = monthDays.flatMap(\.models).reduce(0) { $0 + $1.tokenCount }
            result.append(Month(id: id, tokenCount: total, days: monthDays, isPartial: month < start))
            guard let next = calendar.date(byAdding: .month, value: 1, to: month), next > month else { break }
            month = next
        }
        return result.reversed()
    }
}

struct QuotaWindow: Identifiable, Codable, Sendable, Equatable {
    let id: String
    let title: String
    let remaining: Double
    let resetDescription: String
    var resetAt: Date? = nil
    var kind: String? = nil

    func resetText(at now: Date) -> String {
        guard let resetAt else { return resetDescription }
        let seconds = Int(resetAt.timeIntervalSince(now))
        guard seconds > 0 else { return "正在重置" }
        let minutes = max(1, (seconds + 59) / 60)
        let days = minutes / 1440, hours = (minutes % 1440) / 60, mins = minutes % 60
        if days > 0 { return "\(days) 天 \(hours) 小时后重置" }
        if hours > 0 { return "\(hours) 小时 \(mins) 分后重置" }
        return "\(mins) 分后重置"
    }
}

struct ProviderAccount: Identifiable, Codable, Sendable, Equatable {
    enum QuotaSource: String, Codable, Sendable { case gateway, t3 }

    let id: String
    let name: String
    let plan: String
    let symbol: String
    let windows: [QuotaWindow]
    var observedAt: Date? = nil
    var resetCredits: Int? = nil
    var creditRemaining: Double? = nil
    var creditTotal: Double? = nil
    var statusCode: String? = nil
    var statusMessage: String? = nil
    /// 由主应用合并时标记。旧版共享快照没有该字段。
    var quotaSource: QuotaSource? = nil

    var displayName: String { id == "museai" ? "Muse" : name }
    /// 真实会员/套餐名；若为空或与服务名重复（如 "Antigravity" / "Grok"），则不显示重复副标题。
    var displayPlan: String? {
        let trimmed = plan.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.caseInsensitiveCompare(displayName) == .orderedSame
            || trimmed.caseInsensitiveCompare(name) == .orderedSame {
            return nil
        }
        return trimmed
    }
    var normalizedStatusMessage: String? {
        guard let raw = statusMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return raw
    }
    var isUpstreamIssue: Bool {
        statusCode?.hasPrefix("upstream_") == true
    }
    /// 是否展示「重置次数」详情项：优先以服务端下发的 `resetCredits` 为准，兼容 Codex 及其多实例标识。
    var supportsResetCredits: Bool {
        if resetCredits != nil { return true }
        let base = id.lowercased().split(separator: "@", maxSplits: 1).first.map(String.init) ?? id.lowercased()
        return base == "codex" || base.hasPrefix("codex-") || base.hasPrefix("codex_")
    }
}

extension QuotaWindow {
    func displayTitle(for providerID: String) -> String {
        if title.contains("·") { return title }
        if providerID.lowercased() == "antigravity" {
            let lowered = id.lowercased()
            if lowered.hasPrefix("gemini") { return "Gemini · \(title)" }
            if lowered.hasPrefix("3p") { return "Claude & GPT · \(title)" }
        }
        return title
    }

    var periodTier: QuotaPeriodTier? {
        if let kind = kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !kind.isEmpty {
            if kind == "five_hour" || kind == "fivehour" || kind == "5h" || kind == "five-hour" || kind == "session" { return .fiveHour }
            if kind == "daily" || kind == "day" { return .daily }
            if kind == "weekly" || kind == "week" { return .weekly }
            if kind == "monthly" || kind == "month" { return .monthly }
        }
        let loweredID = id.lowercased()
        if loweredID.contains("monthly") || loweredID.contains("month") || loweredID.contains("30d") {
            return .monthly
        }
        if loweredID.contains("weekly") || loweredID.contains("week") || loweredID.contains("7d") {
            return .weekly
        }
        if loweredID.contains("daily") || loweredID.contains("day") || loweredID.contains("today") {
            return .daily
        }
        if loweredID.contains("5h") || loweredID.contains("five") || loweredID.contains("session") {
            return .fiveHour
        }
        let loweredTitle = title.lowercased()
        if loweredTitle.contains("本月") || loweredTitle.contains("每月") || loweredTitle.contains("月") {
            return .monthly
        }
        if loweredTitle.contains("本周") || loweredTitle.contains("每周") || loweredTitle.contains("周") {
            return .weekly
        }
        if loweredTitle.contains("今日") || loweredTitle.contains("每日") || loweredTitle.contains("日") {
            return .daily
        }
        if loweredTitle.contains("5 小时") || loweredTitle.contains("5小时") || loweredTitle.contains("当前会话") {
            return .fiveHour
        }
        return nil
    }

    func quotaTrackKey(for providerID: String) -> String {
        if providerID.lowercased() == "antigravity" {
            let loweredID = id.lowercased()
            if loweredID.hasPrefix("gemini") { return "gemini" }
            if loweredID.hasPrefix("3p") { return "3p" }
            let displayed = displayTitle(for: providerID)
            if let range = displayed.range(of: "·") {
                return displayed[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
        }
        if let range = title.range(of: "·") {
            return title[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        return "default"
    }

    func trackDisplayName(for providerID: String) -> String {
        if providerID.lowercased() == "antigravity" {
            let key = quotaTrackKey(for: providerID)
            if key == "gemini" { return "Gemini" }
            if key == "3p" { return "Claude & GPT" }
        }
        let displayed = displayTitle(for: providerID)
        if let range = displayed.range(of: "·") {
            return displayed[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    func compactPeriodLabel(for providerID: String) -> String {
        switch periodTier {
        case .fiveHour: return "5h"
        case .daily: return "今日"
        case .weekly: return "本周"
        case .monthly: return "本月"
        case nil:
            let displayed = displayTitle(for: providerID)
            let base: String
            if let range = displayed.range(of: "·") {
                base = displayed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                base = displayed
            }
            let stripped = base.replacingOccurrences(of: "额度", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            return stripped.isEmpty ? base : stripped
        }
    }

    var isExhaustedForDisplay: Bool {
        guard remaining.isFinite, (0...1).contains(remaining) else { return false }
        return (QuotaDisplay.percentage(remaining: remaining, showUsed: true) ?? 0) >= 100
    }
}

struct QuotaTrackGroup: Identifiable, Sendable {
    let id: String
    let title: String
    let windows: [QuotaWindow]
}

enum QuotaPeriodTier: Int, Comparable, Sendable {
    case fiveHour = 1
    case daily = 2
    case weekly = 3
    case monthly = 4

    static func < (lhs: QuotaPeriodTier, rhs: QuotaPeriodTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

extension ProviderAccount {
    /// 同轨道内若周额度/月额度已用尽（展示为 100%），则隐藏同轨道内更短周期的额度行；多轨道互不影响。
    var visibleWindows: [QuotaWindow] {
        visibleWindows(in: windows)
    }

    private func visibleWindows(in windows: [QuotaWindow]) -> [QuotaWindow] {
        var highestExhaustedByTrack: [String: QuotaPeriodTier] = [:]
        for window in windows {
            guard window.isExhaustedForDisplay,
                  let tier = window.periodTier,
                  tier >= .weekly else {
                continue
            }
            let track = window.quotaTrackKey(for: id)
            if let existing = highestExhaustedByTrack[track] {
                if tier > existing { highestExhaustedByTrack[track] = tier }
            } else {
                highestExhaustedByTrack[track] = tier
            }
        }
        guard !highestExhaustedByTrack.isEmpty else { return windows }
        return windows.filter { window in
            let track = window.quotaTrackKey(for: id)
            guard let highestExhausted = highestExhaustedByTrack[track],
                  let tier = window.periodTier else {
                return true
            }
            return tier >= highestExhausted
        }
    }

    func windows(forTrack trackKey: String?) -> [QuotaWindow] {
        guard let trackKey, !trackKey.isEmpty else { return windows }
        return windows.filter { $0.quotaTrackKey(for: id) == trackKey }
    }

    func visibleWindows(forTrack trackKey: String?) -> [QuotaWindow] {
        visibleWindows(in: windows(forTrack: trackKey))
    }

    func visibleWindows(forTrack trackKey: String?, asOf date: Date) -> [QuotaWindow] {
        // 先剔除已重置的长周期，避免它继续遮住同轨道仍有效的短周期。
        visibleWindows(in: windows(forTrack: trackKey).filter { ($0.resetAt ?? .distantFuture) > date })
    }

    func hasExpiredWindows(forTrack trackKey: String?, asOf date: Date) -> Bool {
        let base = windows(forTrack: trackKey)
        guard !base.isEmpty else { return false }
        return base.allSatisfy { window in
            guard let resetAt = window.resetAt else { return false }
            return resetAt <= date
        }
    }

    var allTrackGroups: [QuotaTrackGroup] {
        trackGroups(from: windows)
    }

    var visibleTrackGroups: [QuotaTrackGroup] {
        trackGroups(from: visibleWindows)
    }

    func visibleTrackGroups(asOf date: Date) -> [QuotaTrackGroup] {
        trackGroups(from: visibleWindows(forTrack: nil, asOf: date))
    }

    private func trackGroups(from source: [QuotaWindow]) -> [QuotaTrackGroup] {
        var order: [String] = []
        var grouped: [String: [QuotaWindow]] = [:]
        var titles: [String: String] = [:]
        for window in source {
            let key = window.quotaTrackKey(for: id)
            if grouped[key] == nil {
                order.append(key)
                titles[key] = window.trackDisplayName(for: id)
            }
            grouped[key, default: []].append(window)
        }
        return order.compactMap { key in
            guard let items = grouped[key], !items.isEmpty else { return nil }
            return QuotaTrackGroup(id: key, title: titles[key] ?? "", windows: items)
        }
    }
}

struct BalanceAccount: Identifiable, Codable, Sendable {
    let id: String
    let name: String
    let symbol: String
    let value: String
    let unit: String
    let caption: String
    let remainingAmount: Double?
    let totalAmount: Double?
    var usedCaption: String? = nil
    var plan: String? = nil
    var observedAt: Date? = nil
    var expiresAt: Date? = nil
    var currencySymbol: String? = nil

    var resolvedCurrencySymbol: String? {
        if let currencySymbol, !currencySymbol.isEmpty { return currencySymbol }
        switch unit.uppercased() {
        case "USD": return "$"
        case "CNY", "RMB": return "¥"
        case "EUR": return "€"
        case "GBP": return "£"
        default: return nil
        }
    }

    var formattedValue: String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "—" else { return value }
        guard let sym = resolvedCurrencySymbol else { return value }
        if trimmed.hasPrefix(sym) || trimmed.hasPrefix("￥") { return value }
        return "\(sym)\(trimmed)"
    }

    var remainingFraction: Double? {
        guard let remainingAmount, let totalAmount,
              remainingAmount.isFinite, totalAmount.isFinite,
              totalAmount > 0, remainingAmount >= 0, remainingAmount <= totalAmount else { return nil }
        return remainingAmount / totalAmount
    }

}

enum QuotaDisplay {
    static func fraction(remaining: Double, showUsed: Bool) -> Double? {
        guard remaining.isFinite, (0...1).contains(remaining) else { return nil }
        return showUsed ? 1 - remaining : remaining
    }

    static func percentage(remaining: Double, showUsed: Bool) -> Int? {
        fraction(remaining: remaining, showUsed: showUsed).map { Int(($0 * 100).rounded()) }
    }
}

enum QuotaLevel: Equatable {
    case normal, caution, warning, exhausted
    static func forRemaining(_ remaining: Double) -> QuotaLevel? {
        guard remaining.isFinite, (0...1).contains(remaining) else { return nil }
        let used = 1 - remaining
        if used >= 1 { return .exhausted }
        if used >= 0.75 { return .warning }
        if used >= 0.5 { return .caution }
        return .normal
    }
}

enum UsagePeriod: String, CaseIterable, Identifiable, Codable, Sendable {
    case today = "今日", week = "本周", month = "本月"
    var id: String { rawValue }
}

struct ModelUsage: Identifiable, Codable, Sendable {
    let id: String
    let name: String
    let providerID: String
    let source: String
    let tokenCount: Int
    let estimatedCostUSD: Double?
    let requestCount: Int
    let bucketTokens: [Int]
    var inputTokens: Int? = nil
    var outputTokens: Int? = nil
    var cacheReadTokens: Int? = nil
    var cacheWriteTokens: Int? = nil
    var reasoningTokens: Int? = nil
    var previousTokenCount: Int? = nil
    var estimatedPoints: Double? = nil
    var unpricedRecords: Int? = nil
    var usageOrigin: String? = nil
    var isPartlyUnpriced: Bool { estimatedCostUSD == nil || (unpricedRecords ?? 0) > 0 }

    var tokens: String { UsageFormat.tokens(tokenCount) }
    var cost: String { estimatedCostUSD.map(UsageFormat.currency) ?? "价格待填写" }
}

enum T3UsageWindow: Int, CaseIterable, Identifiable, Codable, Sendable {
    case hours = 1, week = 7, month = 30, quarter = 90
    var id: Int { rawValue }
    var title: String { self == .hours ? "24 小时" : "\(rawValue) 天" }
}

struct UsageSummary: Codable, Sendable {
    let period: UsagePeriod
    var models: [ModelUsage]
    var previousTokenCount: Int? = nil
    var previousByProvider: [String: Int]? = nil
    var window: T3UsageWindow? = nil
    var bucketStart: Date? = nil
    var timeZone: String? = nil

    func filtered(providerID: String?, model: String? = nil) -> UsageSummary {
        func matches(_ id: String) -> Bool {
            UsageSourcePolicy.matches(id, filter: providerID)
        }
        var result = self
        result.models = models.filter {
            matches($0.providerID) && ($0.tokenCount > 0 || $0.requestCount > 0) && (model == nil || model == $0.name)
        }
        if model == nil {
            result.previousTokenCount = previousByProvider.map { counts in
                counts.reduce(0) { $0 + (matches($1.key) ? $1.value : 0) }
            }
        } else {
            let previous = result.models.compactMap(\.previousTokenCount)
            result.previousTokenCount = previous.isEmpty ? nil : previous.reduce(0, +)
        }
        return result
    }

    var tokenCount: Int { models.reduce(0) { $0 + $1.tokenCount } }
    var requestCount: Int { models.reduce(0) { $0 + $1.requestCount } }
    var tokens: String { UsageFormat.tokens(tokenCount) }
    var estimatedCost: Double? {
        let known = models.compactMap(\.estimatedCostUSD)
        return known.isEmpty ? nil : known.reduce(0, +)
    }
    var cost: String {
        estimatedCost.map(UsageFormat.currency) ?? "价格待填写"
    }
    var hasUnpricedModels: Bool { models.contains { $0.isPartlyUnpriced } }
    var requests: String { requestCount.formatted(.number.grouping(.automatic)) }
    var hasWorkBuddyModels: Bool { models.contains { $0.providerID == "workbuddy" } }
    var estimatedPoints: Double? {
        let buddy = models.filter { $0.providerID == "workbuddy" }
        guard !buddy.isEmpty, buddy.allSatisfy({ $0.estimatedPoints != nil }) else { return nil }
        return buddy.compactMap(\.estimatedPoints).reduce(0, +)
    }

    var bucketTotals: [Int] {
        let count = models.map(\.bucketTokens.count).max() ?? 0
        return (0..<count).map { index in
            models.reduce(0) { sum, model in
                sum + (index < model.bucketTokens.count ? model.bucketTokens[index] : 0)
            }
        }
    }

    var bars: [Double] {
        let values = bucketTotals
        guard let highest = values.max(), highest > 0 else { return values.map { _ in 0 } }
        return values.map { Double($0) / Double(highest) }
    }

    func share(for model: ModelUsage) -> Double {
        tokenCount > 0 ? Double(model.tokenCount) / Double(tokenCount) : 0
    }
}

enum UsageFormat {
    static func amount(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 2
        return formatter.string(from: NSNumber(value: value)) ?? "—"
    }

    static func tokens(_ count: Int) -> String {
        if count >= 1_000_000 { return compact(Double(count) / 1_000_000) + "M" }
        if count >= 1_000 { return compact(Double(count) / 1_000) + "K" }
        return String(count)
    }

    static func currency(_ amount: Double) -> String {
        String(format: "$%.2f", locale: Locale(identifier: "en_US_POSIX"), amount)
    }

    static func currency(_ amount: Double, code: String, usdToCNY: Double) -> String {
        guard code == "CNY" else { return currency(amount) }
        guard usdToCNY.isFinite && usdToCNY > 0 else { return "汇率暂缺" }
        return String(format: "¥%.2f", locale: Locale(identifier: "en_US_POSIX"), amount * usdToCNY)
    }

    static func percentage(_ share: Double) -> String {
        guard share.isFinite, share > 0 else { return "0%" }
        if share < 0.005 { return "<1%" }
        if share >= 0.9995 { return "100%" }
        var result = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), share * 100)
        if result.hasSuffix(".0") { result.removeLast(2) }
        return result + "%"
    }

    private static func compact(_ value: Double) -> String {
        var result = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
        while result.last == "0" { result.removeLast() }
        if result.last == "." { result.removeLast() }
        return result
    }
}

@MainActor @Observable
final class DashboardStore {
    static let dismissedStaleSourcesKey = "dismissedStaleSources"

    private let repository: any SnapshotRepository
    private let preferences: UserDefaults
    private let usageRefreshFailed: @MainActor () -> Bool
    private var remoteSnapshot: DashboardSnapshot?
    private var settledFailedSources: [String] = []
    private(set) var dismissedStaleSources: Set<String>
    #if !WIDGET_EXTENSION && !TOKENBOARD_SNAPSHOT_CHECKS
    /// 手机自己读取的机场流量，优先于 Mac 快照里的同名卡片。
    private var vpnBalances: [BalanceAccount] = []
    #endif
    var hasRemoteSnapshot: Bool { remoteSnapshot != nil }
    var snapshot: DashboardSnapshot? {
        #if WIDGET_EXTENSION || TOKENBOARD_SNAPSHOT_CHECKS
        return remoteSnapshot
        #else
        var base = DirectChatUsageStore.shared.merge(with: snapshotApplyingVPN(remoteSnapshot),
                                                    includeLocal: DirectChatSettings.isConfigured)
        base?.timeZone = remoteSnapshot?.timeZone
        base?.refreshingSources = remoteSnapshot?.refreshingSources
        base?.staleSources = remoteSnapshot?.staleSources
        return T3UsageStore.shared.merge(with: base)
        #endif
    }

    #if !WIDGET_EXTENSION && !TOKENBOARD_SNAPSHOT_CHECKS
    /// 本地已有机场来源时丢掉 Mac 快照里的机场卡片，避免同一订阅出现两张卡；无远端快照时也能独立展示手机来源。
    private func snapshotApplyingVPN(_ base: DashboardSnapshot?) -> DashboardSnapshot? {
        guard !vpnBalances.isEmpty else { return base }
        guard let base else {
            let observed = vpnBalances.compactMap(\.observedAt).max() ?? .now
            return DashboardSnapshot(generatedAt: observed, isDemo: false, accounts: [], balances: vpnBalances, usage: [])
        }
        let kept = base.balances.filter { !Self.isVPNSource($0.id) }
        return base.replacingBalances(kept + vpnBalances)
    }

    nonisolated static func isVPNSource(_ id: String) -> Bool {
        id.hasPrefix("vpn-") || id.hasPrefix("vpnlocal-")
    }
    #endif

    #if !WIDGET_EXTENSION && !TOKENBOARD_SNAPSHOT_CHECKS
    var usesGatewayRepository: Bool { repository is RemoteSnapshotRepository }
    @ObservationIgnored private var widgetTask: Task<Void, Never>?
    @ObservationIgnored private let widgetQueue = DispatchQueue(label: "TokenBoard.widget.publish", qos: .utility)

    private func publishWidget() {
        widgetTask?.cancel()
        guard var merged = snapshot, !merged.isDemo else {
            // 仅在所有来源都被显式移除（未配网关且无手机本地来源）时清理旧小组件快照；临时断线保留上次成功值。
            if !ConnectionSettings.configured && !T3Settings.isConfigured && vpnBalances.isEmpty
                && !DirectChatSettings.isConfigured && remoteSnapshot == nil {
                widgetQueue.async {
                    SharedStorage.clearSnapshot()
                    WidgetCenter.shared.reloadAllTimelines()
                }
            }
            return
        }
        var seenAccounts = Set<String>()
        let dedupAccounts = merged.accounts.filter { seenAccounts.insert($0.id).inserted }
        var combinedBalances = merged.balances
        if let direct = directBalance, !combinedBalances.contains(where: { $0.id == direct.id }) {
            combinedBalances.append(direct)
        }
        var seenBalances = Set<String>()
        let dedupBalances = combinedBalances.filter { seenBalances.insert($0.id).inserted }
        merged = DashboardSnapshot(
            generatedAt: merged.generatedAt,
            isDemo: false,
            accounts: dedupAccounts,
            balances: dedupBalances,
            usage: merged.usage,
            isStale: merged.isStale,
            timeZone: merged.timeZone,
            refreshingSources: merged.refreshingSources,
            staleSources: merged.staleSources
        )
        widgetQueue.async { [weak self] in
            do {
                try SharedStorage.save(merged)
                WidgetCenter.shared.reloadAllTimelines()
            } catch {
                Task { @MainActor [weak self] in self?.cacheWarningMessage = "小组件共享缓存保存失败。" }
            }
        }
    }

    private func scheduleWidgetUpdate() {
        guard !isLoading else { return }
        widgetTask?.cancel()
        widgetTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self, !self.isLoading else { return }
            self.publishWidget()
        }
    }

    var directBalance: BalanceAccount? {
        guard DirectChatSettings.isConfigured else { return nil }
        return DirectChatUsageStore.shared.balanceCard(config: DirectChatSettings.currentConfig, remote: remoteSnapshot)
    }
    #endif
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var cacheWarningMessage: String?

    // 仅在没有可展示内容时显示整页错误。已有数据时沿用各来源的过期提示，其他来源照常同步。
    var refreshFailureMessage: String? {
        if let errorMessage { return errorMessage }
        return usageRefreshFailed() ? "暂时无法读取 T3 用量，请检查连接后重试。" : nil
    }

    /// 每次下拉刷新结束加一，界面据此给出成功或失败的触感反馈；自动刷新不计入。
    private(set) var manualRefreshCount = 0
    private(set) var manualRefreshFailed = false

    init(repository: any SnapshotRepository, preferences: UserDefaults? = nil,
         usageRefreshFailed: (@MainActor () -> Bool)? = nil) {
        self.repository = repository
        #if !WIDGET_EXTENSION && !TOKENBOARD_SNAPSHOT_CHECKS
        self.usageRefreshFailed = usageRefreshFailed ?? { repository is RemoteSnapshotRepository && T3UsageStore.shared.refreshFailed }
        let resolvedPreferences = preferences ?? SharedStorage.preferences
        #else
        self.usageRefreshFailed = usageRefreshFailed ?? { false }
        let resolvedPreferences = preferences ?? .standard
        #endif
        self.preferences = resolvedPreferences
        self.dismissedStaleSources = Set(resolvedPreferences.stringArray(forKey: Self.dismissedStaleSourcesKey) ?? [])
    }

    var visibleStaleSources: [String] {
        var seen = Set<String>()
        var result: [String] = []
        let combined = (snapshot?.staleSources ?? remoteSnapshot?.staleSources ?? []) + settledFailedSources
        for raw in combined {
            let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !dismissedStaleSources.contains(key), seen.insert(key).inserted else { continue }
            result.append(key)
        }
        return result
    }

    var visibleStaleMessage: String? {
        let active = visibleStaleSources
        guard !active.isEmpty else { return nil }
        let current = snapshot ?? remoteSnapshot
        let names = active.map { Self.staleSourceDisplayName($0, snapshot: current) }
        if names.count <= 2 {
            return "\(names.joined(separator: "、"))暂时无法更新，已保留可用数据。"
        }
        return "\(names.prefix(2).joined(separator: "、"))等 \(names.count) 个来源暂时无法更新，已保留可用数据。"
    }

    func dismissCurrentStaleSources() {
        let targets = visibleStaleSources
        guard !targets.isEmpty else { return }
        dismissedStaleSources.formUnion(targets)
        preferences.set(Array(dismissedStaleSources).sorted(), forKey: Self.dismissedStaleSourcesKey)
    }

    static func staleSourceDisplayName(_ raw: String, snapshot: DashboardSnapshot?) -> String {
        if raw == "t3" { return "T3 用量" }
        if raw == "usage:points" { return "WorkBuddy 积分" }
        if raw.hasPrefix("quota:") {
            let id = String(raw.dropFirst("quota:".count))
            let name = snapshot?.accounts.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame })?.displayName
                ?? UsageSourcePolicy.name(id, provider: id)
            return "\(name) 额度"
        }
        if raw.hasPrefix("balance:") {
            let id = String(raw.dropFirst("balance:".count))
            let name = snapshot?.balances.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame })?.name
                ?? (id.caseInsensitiveCompare("workbuddy") == .orderedSame ? "WorkBuddy" : id)
            return "\(name) 余额"
        }
        if raw.hasPrefix("usage:") {
            let id = String(raw.dropFirst("usage:".count))
            let name = UsageSourcePolicy.name(id, provider: id)
            return "\(name) 用量"
        }
        return raw
    }

    @ObservationIgnored private var loadingTask: Task<Void, Never>?
    @ObservationIgnored private var settlingTask: Task<Void, Never>?
    @ObservationIgnored private var loadingForced = false
    @ObservationIgnored private var forceRequested = false
    @ObservationIgnored private var manualRefreshPending = false

    func refresh() async {
        guard !manualRefreshPending else { return }
        manualRefreshPending = true
        defer { manualRefreshPending = false }
        await load(force: true)
        manualRefreshFailed = refreshFailureMessage != nil
        manualRefreshCount += 1
    }

    func reloadNow() async {
        await load(force: true)
    }

    func load(force: Bool = false) async {
        if let loadingTask {
            if force && !loadingForced { forceRequested = true }
            await loadingTask.value
            return
        }
        isLoading = true
        loadingForced = force
        forceRequested = false
        let work = Task { [self] in
            settlingTask?.cancel()
            await loadOnce(force: loadingForced)
            if forceRequested {
                loadingForced = true
                settlingTask?.cancel()
                await loadOnce(force: true)
            }
            loadingTask = nil
            isLoading = false
        }
        loadingTask = work
        await work.value
    }

    private func accept(_ snapshot: DashboardSnapshot) {
        remoteSnapshot = snapshot
        settledFailedSources = []
        if snapshot.isStale == true {
            errorMessage = "后台暂时无法刷新，仍显示上次快照。"
        } else {
            errorMessage = nil
        }
    }

    private func settleIfNeeded(_ snapshot: DashboardSnapshot) {
        guard let refreshing = snapshot.refreshingSources, !refreshing.isEmpty else { return }
        // 初次响应先上屏。只再等待本轮完成一次，新一轮开始后丢弃旧响应。
        settlingTask = Task { [weak self, repository] in
            do {
                let complete = try await repository.fetchSettledSnapshot()
                let warning = await repository.cacheWarning()
                guard let self, !Task.isCancelled else { return }
                self.accept(complete)
                self.cacheWarningMessage = warning
                #if !WIDGET_EXTENSION && !TOKENBOARD_SNAPSHOT_CHECKS
                self.scheduleWidgetUpdate()
                #endif
            } catch {
                guard let self, !Task.isCancelled else { return }
                let failed = refreshing.filter { $0 != "snapshot" }
                if !failed.isEmpty {
                    self.settledFailedSources = failed
                } else {
                    self.errorMessage = "部分来源未能刷新，已显示可用数据。"
                }
            }
        }
    }

    private func loadOnce(force: Bool) async {
        #if !WIDGET_EXTENSION && !TOKENBOARD_SNAPSHOT_CHECKS
        if usesGatewayRepository {
            T3UsageStore.shared.onAccountsChanged = { [weak self] in self?.scheduleWidgetUpdate() }
        }
        let zone = remoteSnapshot?.timeZone.flatMap(TimeZone.init(identifier:)) ?? .current
        async let t3Refresh: Void = T3UsageStore.shared.refresh(force: force, zone: zone)
        if usesGatewayRepository, !ConnectionSettings.configured {
            try? ConnectionSettings.importProvisionIfPresent()
        }
        if usesGatewayRepository, !ConnectionSettings.configured {
            remoteSnapshot = nil
            errorMessage = nil
            cacheWarningMessage = nil
            async let vpnRefresh: [BalanceAccount] = VpnTrafficStore.shared.refreshAll(force: force)
            if DirectChatSettings.isConfigured {
                await DirectChatUsageStore.shared.refreshBalance(config: DirectChatSettings.currentConfig, remote: nil, force: force)
            }
            vpnBalances = await vpnRefresh
            await t3Refresh
            publishWidget()
            return
        }
        async let vpnRefresh: [BalanceAccount] = VpnTrafficStore.shared.refreshAll(force: force)
        #endif
        if remoteSnapshot == nil {
            remoteSnapshot = await repository.cachedSnapshot()
            if remoteSnapshot?.isStale == true { errorMessage = "后台暂时无法刷新，仍显示上次快照。" }
        }
        do {
            let first = try await repository.fetchSnapshot(force: force)
            accept(first)
            settleIfNeeded(first)
            cacheWarningMessage = await repository.cacheWarning()
        } catch is CancellationError {
            // Keep the last rendered snapshot when a view task is cancelled.
        } catch {
            if remoteSnapshot == nil { remoteSnapshot = await repository.cachedSnapshot() }
            let reason = SnapshotRequest.description(for: error)
            errorMessage = remoteSnapshot == nil ? reason : reason + "仍显示上次快照。"
        }
        #if !WIDGET_EXTENSION && !TOKENBOARD_SNAPSHOT_CHECKS
        if DirectChatSettings.isConfigured {
            await DirectChatUsageStore.shared.refreshBalance(config: DirectChatSettings.currentConfig, remote: remoteSnapshot, force: force)
        }
        vpnBalances = await vpnRefresh
        await t3Refresh
        if let zoneID = remoteSnapshot?.timeZone, let macZone = TimeZone(identifier: zoneID), macZone != zone {
            await T3UsageStore.shared.refresh(zone: macZone)
        }
        publishWidget()
        #endif
    }
}
