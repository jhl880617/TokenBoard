import Foundation

@main
struct WidgetRefreshChecks {
    static let now = Date(timeIntervalSince1970: 1_790_000_000)
    static let valid = window("5h", 0.5)

    static func window(_ id: String, _ value: Double, reset: Double = 3600) -> QuotaWindow {
        QuotaWindow(id: id, title: id, remaining: value, resetDescription: "", resetAt: now.addingTimeInterval(reset))
    }

    static func account(_ id: String, _ source: ProviderAccount.QuotaSource?, age: Double = 120,
                        windows: [QuotaWindow] = [valid], status: String? = nil) -> ProviderAccount {
        ProviderAccount(id: id, name: id, plan: "", symbol: "circle", windows: windows,
                        observedAt: now.addingTimeInterval(-age), statusMessage: status, quotaSource: source)
    }

    static func balance(_ id: String, _ amount: Double?, age: Double = 120) -> BalanceAccount {
        BalanceAccount(id: id, name: id, symbol: "circle", value: amount.map { String($0) } ?? "—",
                       unit: "USD", caption: "余额", remainingAmount: amount, totalAmount: nil,
                       observedAt: amount == nil ? nil : now.addingTimeInterval(-age))
    }

    static func snapshot(_ accounts: [ProviderAccount] = [], _ balances: [BalanceAccount] = []) -> DashboardSnapshot {
        DashboardSnapshot(generatedAt: now, isDemo: false, accounts: accounts, balances: balances, usage: [])
    }

    static func main() throws {
        let status = "需要在 T3 中允许读取用量"
        let t3 = snapshot([account("codex", .t3, windows: [], status: status),
                           account("claude", .t3), account("codex@work%231", .t3),
                           account("old@relay", .gateway)], [balance("chat-direct", 0), balance("vpnlocal-x", 0)])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let cached = try decoder.decode(DashboardSnapshot.self, from: encoder.encode(t3))
        for id in ["quota:codex", "quota:claude", "quota:codex@work%231", "balance:chat-direct", "balance:vpnlocal-x"] {
            precondition(!WidgetRefresh(serviceID: id, cached: cached).shouldFetch(now: now))
        }
        precondition(WidgetRefresh(serviceID: "quota:old@relay", cached: cached).shouldFetch(now: now))
        let selected = WidgetRefresh(serviceID: "quota:codex", cached: cached)
        for remote in [snapshot([], [balance("api", 3)]), snapshot([account("codex", .gateway, age: 0)])] {
            let result = selected.resolve(remote: remote, attempted: true, now: now)
            precondition(result.snapshot?.accounts.first?.normalizedStatusMessage == status)
        }

        // 只有网关离线时，手机直接维护的额度不应跟着报错。
        var staleGateway = cached
        staleGateway.isStale = true
        staleGateway.staleSources = ["quota:claude"]
        let local = WidgetRefresh(serviceID: "quota:claude", cached: staleGateway)
        precondition(!local.resolve(remote: nil, attempted: false, now: now).offline)
        precondition(local.resolve(remote: nil, attempted: false, now: now.addingTimeInterval(1801)).offline)

        // 没有来源标记的历史快照仍兼容旧网关，缺少选中项不能用别的服务覆盖。
        let legacy = try decoder.decode(DashboardSnapshot.self, from: encoder.encode(
            snapshot([account("codex", nil, windows: [], status: status), account("codex@work", nil)])))
        let original = WidgetRefresh(serviceID: "quota:codex", cached: legacy)
        precondition(original.shouldFetch(now: now))
        precondition(!WidgetRefresh(serviceID: "quota:codex@work", cached: legacy).shouldFetch(now: now))
        for remote in [nil, snapshot([account("other", nil)]), snapshot([account("codex", nil, age: 200)])] {
            let resolved = original.resolve(remote: remote, attempted: true, now: now)
            precondition(resolved.offline && resolved.snapshot?.accounts.first?.normalizedStatusMessage == status)
        }
        let recovered = original.resolve(remote: snapshot([account("codex", nil, age: 0, windows: [window("5h", 0)])]),
                                         attempted: true, now: now)
        precondition(!recovered.offline && recovered.snapshot?.accounts.first?.windows.first?.remaining == 0)

        let otherTrack = window("3p-5h", 0.7, reset: 60)
        let windows = [window("gemini-5h", 0.3, reset: 120), window("gemini-weekly", 0, reset: 30), otherTrack]
        let multi = account("antigravity", .gateway, age: 1, windows: windows)
        let track = WidgetRefresh(serviceID: "quota:antigravity#gemini", cached: snapshot([multi]))
        precondition(!track.shouldFetch(now: now))
        let missingTrack = snapshot([account("antigravity", nil, age: 0, windows: [otherTrack])])
        precondition(track.resolve(remote: missingTrack, attempted: true, now: now).snapshot?.accounts.first == multi)
        let afterWeek = now.addingTimeInterval(30)
        let schedule = track.schedule(snapshot: snapshot([multi]), offline: false, now: now)
        precondition(schedule.resets == [afterWeek, now.addingTimeInterval(120)])
        precondition(schedule.reloadAt == now.addingTimeInterval(300))
        precondition(multi.visibleWindows(forTrack: "gemini", asOf: afterWeek).map(\.id) == ["gemini-5h"])
        precondition(!multi.hasExpiredWindows(forTrack: "gemini", asOf: afterWeek))
        precondition(!track.shouldFetch(now: afterWeek))
        precondition(track.shouldFetch(now: now.addingTimeInterval(120)))
        precondition(multi.hasExpiredWindows(forTrack: "gemini", asOf: now.addingTimeInterval(120)))
        let renewed = account("antigravity", .gateway, age: 0, windows: [window("gemini-weekly", 1)])
        let fresh = track.resolve(remote: snapshot([renewed]), attempted: true, now: now.addingTimeInterval(120))
        precondition(fresh.snapshot?.accounts.first == renewed && !fresh.offline)

        let first = snapshot([], [balance("api", 5), balance("other", 8, age: 0)])
        let api = WidgetRefresh(serviceID: "balance:api", cached: first)
        precondition(api.shouldFetch(now: now))
        for remote in [nil, snapshot([], [balance("other", 6)]), snapshot([], [balance("api", nil)]),
                       snapshot([], [balance("api", 2, age: 300)])] {
            let resolved = api.resolve(remote: remote, attempted: true, now: now)
            precondition(resolved.offline && resolved.snapshot?.balances.first?.remainingAmount == 5)
        }
        var latest = snapshot([], [balance("api", 0, age: 0)])
        let zero = api.resolve(remote: latest, attempted: true, now: now)
        precondition(!zero.offline && zero.snapshot?.balances.first?.remainingAmount == 0)
        latest.staleSources = ["balance:other"]
        precondition(!WidgetRefresh(serviceID: "balance:api", cached: latest).shouldFetch(now: now))
        latest.refreshingSources = ["balance:api"]
        precondition(WidgetRefresh(serviceID: "balance:api", cached: latest).shouldFetch(now: now))
        print("小组件来源、旧快照、无窗口状态、独立子额度、重置与余额恢复检查通过。")
    }
}
