import Foundation
import UserNotifications

@MainActor final class FakeQuotaCenter: QuotaNotificationCenter {
    var authorized = true
    var requests: [String: UNNotificationRequest] = [:]
    var added = 0
    func requestAuthorization() async throws -> Bool { authorized }
    func isAuthorized() async -> Bool { authorized }
    func pending() async -> [UNNotificationRequest] { Array(requests.values) }
    func add(_ request: UNNotificationRequest) async throws { requests[request.identifier] = request; added += 1 }
    func remove(_ identifiers: [String]) { for id in identifiers { requests.removeValue(forKey: id) } }
}

@main struct QuotaReminderChecks {
    @MainActor static func main() async {
        let now = Date()
        let windows = [
            QuotaWindow(id: "weekly", title: "本周额度", remaining: 0.5, resetDescription: "", resetAt: now.addingTimeInterval(3600)),
            QuotaWindow(id: "unknown", title: "未知额度", remaining: 0.5, resetDescription: ""),
            QuotaWindow(id: "past", title: "过期额度", remaining: 0.5, resetDescription: "", resetAt: now.addingTimeInterval(-1))
        ]
        let account = ProviderAccount(id: "codex", name: "Codex", plan: "Plus", symbol: "circle", windows: windows)
        let snapshot = DashboardSnapshot(generatedAt: now, isDemo: false, accounts: [account], balances: [], usage: [])
        let plan = QuotaReminderPlan.reminders(for: snapshot, now: now)!
        precondition(plan.count == 1 && plan[0].windowTitle == "本周额度")
        let stale = DashboardSnapshot(generatedAt: now, isDemo: false, accounts: [account], balances: [], usage: [], isStale: true)
        let demo = DashboardSnapshot(generatedAt: now, isDemo: true, accounts: [account], balances: [], usage: [])
        precondition(QuotaReminderPlan.reminders(for: stale, now: now) == nil)
        precondition(QuotaReminderPlan.reminders(for: demo, now: now) == nil)
        let fake = FakeQuotaCenter()
        let suite = "TokenBoard.ReminderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = QuotaReminderService(center: fake, preferences: defaults)
        let unrelated = UNNotificationRequest(identifier: "unrelated", content: UNMutableNotificationContent(), trigger: nil)
        fake.requests[unrelated.identifier] = unrelated
        await service.setEnabled(true, snapshot: snapshot)
        precondition(service.isEnabled && fake.requests.count == 2 && fake.added == 1)
        await service.sync(snapshot)
        precondition(fake.added == 1)
        await service.sync(stale)
        precondition(fake.requests.count == 2)
        await service.setEnabled(false, snapshot: nil)
        precondition(!service.isEnabled && fake.requests.keys.sorted() == ["unrelated"])
        fake.authorized = false
        await service.setEnabled(true, snapshot: snapshot)
        precondition(!service.isEnabled && service.message != nil && fake.requests.keys.sorted() == ["unrelated"])
        precondition(UsageFormat.currency(1.5, code: "USD", usdToCNY: 0) == "$1.50")
        precondition(UsageFormat.currency(1.5, code: "CNY", usdToCNY: 7) == "¥10.50")
        precondition(UsageFormat.currency(1.5, code: "CNY", usdToCNY: 0) == "汇率暂缺")
        print("重置提醒计划、权限、去重、停用及货币换算检查通过。")
    }
}
