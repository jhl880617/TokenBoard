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
        print("重试、认证错误、取消、快速回退、窗口过期和缓存警告检查通过。")
    }
}
