import CryptoKit
import Foundation
import Observation

struct DirectChatTokenUsage: Codable, Sendable {
    var inputTokens = 0
    var outputTokens = 0
    var cacheReadTokens = 0
    var cacheWriteTokens = 0
    var reportedTotal = 0

    var totalTokens: Int {
        max(reportedTotal, inputTokens + outputTokens)
    }

    mutating func capture(_ object: [String: Any]) {
        let message = object["message"] as? [String: Any]
        let response = object["response"] as? [String: Any]
        guard let usage = (object["usage"] ?? object["usageMetadata"] ?? message?["usage"]
                           ?? response?["usage"]) as? [String: Any] else { return }
        let details = (usage["prompt_tokens_details"] ?? usage["input_tokens_details"]) as? [String: Any]
        let cacheRead = (usage["cache_read_input_tokens"] ?? usage["prompt_cache_hit_tokens"]
                         ?? usage["cachedContentTokenCount"] ?? details?["cached_tokens"]) as? Int ?? 0
        let cacheWrite = usage["cache_creation_input_tokens"] as? Int ?? 0
        let input = (usage["input_tokens"] ?? usage["prompt_tokens"] ?? usage["promptTokenCount"]) as? Int ?? 0
        let output = (usage["output_tokens"] ?? usage["completion_tokens"] ?? usage["candidatesTokenCount"]) as? Int ?? 0

        inputTokens = max(inputTokens, input + (usage["cache_read_input_tokens"] != nil ||
                                                 usage["cache_creation_input_tokens"] != nil ? cacheRead + cacheWrite : 0))
        outputTokens = max(outputTokens, output)
        cacheReadTokens = max(cacheReadTokens, cacheRead)
        cacheWriteTokens = max(cacheWriteTokens, cacheWrite)
        reportedTotal = max(reportedTotal, (usage["total_tokens"] ?? usage["totalTokenCount"]) as? Int ?? 0)
    }
}

@MainActor @Observable
final class DirectChatUsageStore {
    static let shared = DirectChatUsageStore()
    nonisolated static let providerID = "chat-direct"
    private static let source = "直连 API"

    struct Record: Codable, Sendable {
        let timestamp: Date
        let presetID: String
        let providerProtocol: String
        let baseHost: String
        let keyFingerprint: String
        let model: String
        let usage: DirectChatTokenUsage
    }

    private actor DiskWriter {
        let file: URL
        var writtenCount = 0

        init(file: URL) { self.file = file }

        func save(_ records: [Record]) {
            guard records.count > writtenCount else { return }
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(records).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                var storedURL = file
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? storedURL.setResourceValues(values)
                writtenCount = records.count
            } catch {
                // 内存统计继续可用，下次记账重新写入。
            }
        }
    }

    private let writer: DiskWriter
    private(set) var records: [Record]
    private var balances: [UsageMatchKey: BalanceAccount] = [:]
    private var lastProbe: [UsageMatchKey: Date] = [:]
    private static let gregorianCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.firstWeekday = 2
        return calendar
    }()
    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = gregorianCalendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
    private var calendar: Calendar { Self.gregorianCalendar }

    init(file: URL = URL.applicationSupportDirectory.appending(path: "direct-chat-usage.json")) {
        self.writer = DiskWriter(file: file)
        let loaded = (try? JSONDecoder().decode([Record].self, from: Data(contentsOf: file))) ?? []
        let cutoff = Date().addingTimeInterval(-366 * 86_400)
        self.records = loaded.filter { $0.timestamp >= cutoff }
    }

    nonisolated static func matchKey(for config: DirectChatConfig) -> UsageMatchKey? {
        let address = DirectChatURLHelper.normalizedBaseURL(config.baseURL)
        guard let host = URLComponents(string: address)?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              !host.isEmpty else { return nil }
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        let prefix = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return UsageMatchKey(normalizedHost: host, keyHashPrefix: prefix)
    }

    func record(_ usage: DirectChatTokenUsage, config: DirectChatConfig, presetID: String, completed: Bool) async {
        guard (completed || usage.totalTokens > 0), let key = Self.matchKey(for: config) else { return }
        let record = Record(timestamp: .now, presetID: presetID, providerProtocol: config.providerProtocol.rawValue,
                            baseHost: key.normalizedHost, keyFingerprint: key.keyHashPrefix,
                            model: config.model, usage: usage)
        records.append(record)
        let cutoff = Date().addingTimeInterval(-366 * 86_400)
        if let first = records.first, first.timestamp < cutoff {
            records.removeAll { $0.timestamp < cutoff }
        }
        await writer.save(records)
    }

    func merge(with remote: DashboardSnapshot?, includeLocal: Bool, now: Date = .now) -> DashboardSnapshot? {
        guard remote?.isDemo != true, includeLocal || !records.isEmpty else { return remote }
        let grouped = Dictionary(grouping: records, by: \.model)
        let usage = UsagePeriod.allCases.map { period in
            let base = remote?.usage.first { $0.period == period }
            let unit: Calendar.Component = switch period {
            case .today: .day
            case .week: .weekOfYear
            case .month: .month
            }
            let start = calendar.dateInterval(of: unit, for: now)?.start ?? now
            let previousStart = calendar.date(byAdding: unit, value: -1, to: start) ?? start
            let previousEnd = min(start, previousStart.addingTimeInterval(now.timeIntervalSince(start)))
            let count = switch period {
            case .today: 24
            case .week: 7
            case .month: calendar.range(of: .day, in: .month, for: now)?.count ?? 31
            }
            var previousLocal = 0
            let models: [ModelUsage] = grouped.keys.sorted().compactMap { model in
                let rows = grouped[model, default: []]
                let previous = rows.filter { $0.timestamp >= previousStart && $0.timestamp <= previousEnd }
                    .reduce(0) { $0 + $1.usage.totalTokens }
                previousLocal += previous
                let current = rows.filter { $0.timestamp >= start && $0.timestamp <= now }
                guard !current.isEmpty else { return nil }
                var buckets = Array(repeating: 0, count: count)
                for row in current {
                    let index = switch period {
                    case .today: calendar.component(.hour, from: row.timestamp)
                    case .week: calendar.dateComponents([.day], from: start, to: row.timestamp).day ?? 0
                    case .month: calendar.component(.day, from: row.timestamp) - 1
                    }
                    if buckets.indices.contains(index) { buckets[index] += row.usage.totalTokens }
                }
                return ModelUsage(id: Self.providerID + ":" + model, name: model, providerID: Self.providerID, source: Self.source,
                                  tokenCount: current.reduce(0) { $0 + $1.usage.totalTokens }, estimatedCostUSD: nil,
                                  requestCount: current.count, bucketTokens: buckets,
                                  inputTokens: current.reduce(0) { $0 + $1.usage.inputTokens },
                                  outputTokens: current.reduce(0) { $0 + $1.usage.outputTokens },
                                  cacheReadTokens: current.reduce(0) { $0 + $1.usage.cacheReadTokens },
                                  cacheWriteTokens: current.reduce(0) { $0 + $1.usage.cacheWriteTokens },
                                  previousTokenCount: previous)
            }
            var previous = base?.previousByProvider ?? [:]
            previous[Self.providerID] = previousLocal
            return UsageSummary(period: period, models: (base?.models ?? []) + models,
                                previousTokenCount: (base?.previousTokenCount ?? 0) + previousLocal,
                                previousByProvider: previous)
        }
        let formatter = Self.dayFormatter
        let firstDay = formatter.string(from: calendar.date(byAdding: .day, value: -181, to: now) ?? now)
        let today = formatter.string(from: now)
        let activity = remote?.dailyActivity
        var days = Dictionary(grouping: activity?.days ?? [], by: \.date).mapValues { $0.flatMap(\.models) }
        for (date, rows) in Dictionary(grouping: records, by: { formatter.string(from: $0.timestamp) })
            where date >= firstDay && date <= today {
            let models = Dictionary(grouping: rows, by: \.model).map { model, items in
                DailyModel(id: Self.providerID + ":" + model, name: model, providerID: Self.providerID, source: Self.source,
                           tokenCount: items.reduce(0) { $0 + $1.usage.totalTokens }, requestCount: items.count,
                           estimatedCostUSD: nil)
            }
            days[date, default: []].append(contentsOf: models)
        }
        let dailyActivity = DailyActivity(startDate: min(activity?.startDate ?? firstDay, firstDay),
                                          endDate: max(activity?.endDate ?? today, today),
                                          days: days.keys.sorted().map { ActivityDay(date: $0, models: days[$0, default: []]) })
        return DashboardSnapshot(generatedAt: remote?.generatedAt ?? records.last?.timestamp ?? now, isDemo: false,
                                 accounts: remote?.accounts ?? [], balances: remote?.balances ?? [], usage: usage,
                                 dailyActivity: dailyActivity,
                                 isStale: remote?.isStale, kiroUsage: remote?.kiroUsage, matchKeys: remote?.matchKeys,
                                 monthlyActivity: dailyActivity.retainingHistory(from: remote?.monthlyActivity))
    }

    func balanceCard(config: DirectChatConfig, remote: DashboardSnapshot?) -> BalanceAccount? {
        guard remote?.isDemo != true, let key = Self.matchKey(for: config),
              remote?.matchKeys?.contains(key) != true else { return nil }
        if let balance = balances[key] { return balance }
        let count = records.filter { $0.baseHost == key.normalizedHost && $0.keyFingerprint == key.keyHashPrefix }
            .reduce(0) { $0 + $1.usage.totalTokens }
        return BalanceAccount(id: Self.providerID, name: "Chat 直连", symbol: "bubble.left", value: UsageFormat.tokens(count),
                              unit: "Tokens", caption: "累计消耗", remainingAmount: nil, totalAmount: nil)
    }

    func refreshBalance(config: DirectChatConfig, remote: DashboardSnapshot?, force: Bool = false) async {
        guard remote?.isDemo != true, let key = Self.matchKey(for: config),
              remote?.matchKeys?.contains(key) != true,
              force || Date().timeIntervalSince(lastProbe[key] ?? .distantPast) > 300 else { return }
        switch await DirectChatBalanceProbe.fetch(config: config, host: key.normalizedHost) {
        case .balance(let balance):
            lastProbe[key] = .now
            balances[key] = balance
        case .unauthorized:
            lastProbe[key] = .now
        case .transientFailure:
            break
        }
    }
}

private enum DirectChatBalanceProbe {
    enum Outcome {
        case balance(BalanceAccount)
        case unauthorized
        case transientFailure
    }

    static func fetch(config: DirectChatConfig, host: String) async -> Outcome {
        guard var base = URLComponents(string: DirectChatURLHelper.normalizedBaseURL(config.baseURL)),
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
              base.scheme == "https" || (base.scheme == "http" && ConnectionSettings.isPrivateOrLocalHost(host)) else { return .transientFailure }
        let paths: [String]
        switch host {
        case "api.deepseek.com":
            base.path = ""
            paths = ["/user/balance"]
        case "openrouter.ai":
            base.path = ""
            paths = ["/api/v1/credits"]
        case "api.openai.com":
            base.path = ""
            paths = ["/dashboard/billing/credit_grants"]
        case "api.moonshot.cn", "api.moonshot.ai":
            base.path = ""
            paths = ["/v1/users/me/balance"]
        case "api.siliconflow.cn", "api.siliconflow.com":
            base.path = ""
            paths = ["/v1/user/info"]
        case "api.anthropic.com", "generativelanguage.googleapis.com":
            return .transientFailure
        default:
            if base.path.hasSuffix("/v1") { base.path = String(base.path.dropLast(3)) }
            paths = ["/api/user/info", "/user/balance"]
        }
        guard let root = base.url else { return .transientFailure }
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        for path in paths {
            let url = root.appending(path: String(path.dropFirst()))
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
            request.setValue("Bearer " + config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "Authorization")
            guard let (data, response) = try? await session.data(for: request),
                  let status = (response as? HTTPURLResponse)?.statusCode else { continue }
            if status == 401 || status == 403 { return .unauthorized }
            guard status == 200, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let (amount, currency) = amount(in: object, host: host) else { continue }
            return .balance(BalanceAccount(id: DirectChatUsageStore.providerID, name: "Chat 直连", symbol: "bubble.left",
                                           value: UsageFormat.amount(amount), unit: currency, caption: "剩余额度",
                                           remainingAmount: amount, totalAmount: nil))
        }
        return .transientFailure
    }

    private static func amount(in object: [String: Any], host: String) -> (Double, String)? {
        let data = object["data"] as? [String: Any] ?? object
        let firstBalance = (object["balance_infos"] as? [[String: Any]])?.first
        func number(_ raw: Any?) -> Double? {
            let value = (raw as? NSNumber)?.doubleValue ?? (raw as? String).flatMap(Double.init)
            return value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        }
        if host == "openrouter.ai", let total = number(data["total_credits"]), let used = number(data["total_usage"]) {
            return (max(0, total - used), "USD")
        }
        let currency = (firstBalance?["currency"] ?? data["currency"] ?? object["currency"]) as? String
        let fixedCurrency = switch host {
        case "api.openai.com", "api.moonshot.ai", "api.siliconflow.com": "USD"
        case "api.moonshot.cn", "api.siliconflow.cn": "CNY"
        default: ""
        }
        let unit = (currency ?? fixedCurrency).uppercased()
        guard let amount = number(firstBalance?["total_balance"] ?? data["total_available_credits"] ??
                                  data["available_balance"] ?? data["totalBalance"] ?? data["balance"]),
              ["USD", "CNY", "EUR", "GBP"].contains(unit) else { return nil }
        return (amount, unit)
    }
}
