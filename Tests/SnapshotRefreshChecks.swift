import Foundation

private actor CacheWarningProbe: SnapshotRepository {
    func fetchSnapshot() async throws -> DashboardSnapshot { try await DemoSnapshotRepository().fetchSnapshot() }
    func cacheWarning() async -> String? { "数据已更新，但离线缓存保存失败。" }
}

private actor StaleProbe: SnapshotRepository {
    func fetchSnapshot() async throws -> DashboardSnapshot {
        var snapshot = try await DemoSnapshotRepository().fetchSnapshot()
        snapshot.isStale = true
        return snapshot
    }
}

private actor StaleSourcesProbe: SnapshotRepository {
    var stale: [String]
    var refreshing: [String]? = nil
    var failSettle = false

    init(stale: [String], refreshing: [String]? = nil, failSettle: Bool = false) {
        self.stale = stale
        self.refreshing = refreshing
        self.failSettle = failSettle
    }

    func update(stale: [String], refreshing: [String]? = nil, failSettle: Bool = false) {
        self.stale = stale
        self.refreshing = refreshing
        self.failSettle = failSettle
    }

    func fetchSnapshot() async throws -> DashboardSnapshot {
        var snapshot = try await DemoSnapshotRepository().fetchSnapshot()
        snapshot.staleSources = stale.isEmpty ? nil : stale
        snapshot.refreshingSources = refreshing
        return snapshot
    }

    func fetchSettledSnapshot() async throws -> DashboardSnapshot {
        if failSettle { throw URLError(.timedOut) }
        return try await fetchSnapshot()
    }
}

@main struct SnapshotRefreshChecks {
    @MainActor static func main() async throws {
        let url = URL(string: "https://example.invalid/api/v1/snapshot")!
        func response(_ status: Int) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        }
        var calls = 0
        var waits = 0
        let data = try await SnapshotRequest.load(perform: {
            calls += 1
            return (Data("ok".utf8), response(calls == 1 ? 503 : 200))
        }, waitBeforeRetry: { waits += 1 })
        precondition(data == Data("ok".utf8) && calls == 2 && waits == 1)

        calls = 0
        _ = try await SnapshotRequest.load(perform: {
            calls += 1
            if calls == 1 { throw URLError(.timedOut) }
            return (Data(), response(200))
        }, waitBeforeRetry: {})
        precondition(calls == 2)

        for status in [401, 403, 404] {
            calls = 0
            do {
                _ = try await SnapshotRequest.load(perform: {
                    calls += 1
                    return (Data(), response(status))
                }, waitBeforeRetry: {})
                preconditionFailure("错误响应不应被视为成功")
            } catch {
                precondition(calls == 1)
                precondition(!SnapshotRequest.description(for: error).isEmpty)
            }
        }
        calls = 0
        do {
            _ = try await SnapshotRequest.load(perform: {
                calls += 1
                throw URLError(.cancelled)
            }, waitBeforeRetry: {})
            preconditionFailure("取消的请求不应重试")
        } catch is CancellationError { precondition(calls == 1) }

        enum DiskFailure: Error { case failed }
        var sharedSaved = false
        let warning = SnapshotCache.persist(file: { throw DiskFailure.failed }, shared: { sharedSaved = true })
        precondition(sharedSaved && warning == "数据已更新，但离线缓存保存失败。")
        precondition(SnapshotCache.persist(file: {}, shared: {}) == nil)

        let store = DashboardStore(repository: CacheWarningProbe())
        await store.load()
        precondition(store.snapshot != nil && store.errorMessage == nil)
        precondition(store.cacheWarningMessage == "数据已更新，但离线缓存保存失败。")
        let staleStore = DashboardStore(repository: StaleProbe())
        await staleStore.load()
        precondition(staleStore.snapshot?.isStale == true && staleStore.errorMessage != nil)

        // allowsRetry: false 时遇到 503/超时不再额外重试，保证快速回退。
        calls = 0
        do {
            _ = try await SnapshotRequest.load(perform: {
                calls += 1
                return (Data(), response(503))
            }, allowsRetry: false, waitBeforeRetry: {})
            preconditionFailure("allowsRetry=false 时 503 应直接抛错")
        } catch {
            precondition(calls == 1)
        }

        // 小组件/额度窗口按参考时间点过滤已过期窗口。
        let now = Date(timeIntervalSince1970: 1_765_600_000)
        let acct = ProviderAccount(
            id: "codex", name: "Codex", plan: "Pro", symbol: "bolt",
            windows: [
                QuotaWindow(id: "5h", title: "5 小时", remaining: 0.4, resetDescription: "", resetAt: now.addingTimeInterval(-3600)),
                QuotaWindow(id: "7d", title: "7 天", remaining: 0.8, resetDescription: "", resetAt: now.addingTimeInterval(3600)),
            ]
        )
        precondition(acct.visibleWindows(forTrack: nil, asOf: now).map(\.id) == ["7d"])
        precondition(acct.hasExpiredWindows(forTrack: nil, asOf: now) == false)
        precondition(acct.visibleWindows(forTrack: nil, asOf: now.addingTimeInterval(7200)).isEmpty)
        precondition(acct.hasExpiredWindows(forTrack: nil, asOf: now.addingTimeInterval(7200)) == true)

        // 按来源 ID 持久化隐藏失效来源提示：关闭后同来源永不再显，新来源出现再提示，整份快照失效不受影响。
        let suiteName = "TokenBoard.SnapshotRefreshChecks.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName)!
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let sourcesProbe = StaleSourcesProbe(stale: ["balance:workbuddy"])
        let staleSourceStore = DashboardStore(repository: sourcesProbe, preferences: isolatedDefaults)
        await staleSourceStore.load()
        precondition(staleSourceStore.errorMessage == nil)
        precondition(staleSourceStore.visibleStaleSources == ["balance:workbuddy"])
        precondition(staleSourceStore.visibleStaleMessage?.contains("WorkBuddy") == true)

        staleSourceStore.dismissCurrentStaleSources()
        precondition(staleSourceStore.visibleStaleSources.isEmpty)
        precondition(staleSourceStore.visibleStaleMessage == nil)

        // 再次刷新仍为同一来源，且重新初始化 Store（模拟重启 App），仍保持隐藏。
        await staleSourceStore.load(force: true)
        precondition(staleSourceStore.visibleStaleMessage == nil)
        let restartedStore = DashboardStore(repository: sourcesProbe, preferences: isolatedDefaults)
        await restartedStore.load()
        precondition(restartedStore.visibleStaleSources.isEmpty)
        precondition(restartedStore.visibleStaleMessage == nil)

        // 出现新的失效来源时，仅提示新来源，不重复提示已忽略来源。
        await sourcesProbe.update(stale: ["balance:workbuddy", "t3"])
        await restartedStore.load(force: true)
        precondition(restartedStore.visibleStaleSources == ["t3"])
        precondition(restartedStore.visibleStaleMessage == "T3 用量暂时无法更新，已保留可用数据。")

        // 后台 settle 超时失败时，若只涉及已忽略来源则不打扰；涉及未忽略来源时可提示并永久关闭。
        await sourcesProbe.update(stale: [], refreshing: ["balance:workbuddy"], failSettle: true)
        await restartedStore.load(force: true)
        try? await Task.sleep(for: .milliseconds(50))
        precondition(restartedStore.errorMessage == nil)
        precondition(restartedStore.visibleStaleMessage == nil)

        print("重试、认证错误、取消、快速回退、窗口过期、按来源持久屏蔽和缓存警告检查通过。")
    }
}
