import Foundation
import UserNotifications

struct QuotaReminder: Equatable {
    let identifier: String
    let providerName: String
    let windowTitle: String
    let date: Date
}

enum QuotaReminderPlan {
    static let prefix = "tokenboard.quota-reset."

    static func reminders(for snapshot: DashboardSnapshot, now: Date) -> [QuotaReminder]? {
        guard !snapshot.isDemo, snapshot.isStale != true else { return nil }
        var seen = Set<String>()
        return snapshot.accounts.flatMap { account in
            account.windows.compactMap { window -> QuotaReminder? in
                guard let date = window.resetAt, date > now.addingTimeInterval(1) else { return nil }
                let key = Data("\(account.id)\u{0}\(window.id)".utf8).base64EncodedString()
                let identifier = prefix + key
                guard seen.insert(identifier).inserted else { return nil }
                return QuotaReminder(identifier: identifier, providerName: account.displayName,
                                     windowTitle: window.title, date: date)
            }
        }.sorted { $0.date < $1.date }.prefix(48).map { $0 }
    }
}

@MainActor
protocol QuotaNotificationCenter {
    func requestAuthorization() async throws -> Bool
    func isAuthorized() async -> Bool
    func pending() async -> [UNNotificationRequest]
    func add(_ request: UNNotificationRequest) async throws
    func remove(_ identifiers: [String])
}

@MainActor
struct SystemQuotaNotificationCenter: QuotaNotificationCenter {
    private let center = UNUserNotificationCenter.current()
    func requestAuthorization() async throws -> Bool { try await center.requestAuthorization(options: [.alert, .sound]) }
    func isAuthorized() async -> Bool {
        let status = await center.notificationSettings().authorizationStatus
        return [.authorized, .provisional].contains(status)
    }
    func pending() async -> [UNNotificationRequest] { await center.pendingNotificationRequests() }
    func add(_ request: UNNotificationRequest) async throws { try await center.add(request) }
    func remove(_ identifiers: [String]) { center.removePendingNotificationRequests(withIdentifiers: identifiers) }
}

@MainActor @Observable
final class QuotaReminderService {
    private let center: any QuotaNotificationCenter
    private let preferences: UserDefaults
    private let enabledKey = "quotaResetRemindersEnabled"
    private(set) var isEnabled: Bool
    private(set) var isBusy = false
    private(set) var message: String?
    private var syncing = false
    private var queuedSnapshot: DashboardSnapshot?

    init(center: (any QuotaNotificationCenter)? = nil, preferences: UserDefaults = SharedStorage.preferences) {
        self.center = center ?? SystemQuotaNotificationCenter()
        self.preferences = preferences
        isEnabled = preferences.bool(forKey: enabledKey)
    }

    func setEnabled(_ enabled: Bool, snapshot: DashboardSnapshot?) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        if enabled {
            do {
                guard try await center.requestAuthorization() else {
                    isEnabled = false
                    preferences.set(false, forKey: enabledKey)
                    message = "请在系统设置中允许 TokenBoard 通知。"
                    return
                }
            } catch {
                isEnabled = false
                preferences.set(false, forKey: enabledKey)
                message = "无法启用通知，请检查系统通知设置。"
                return
            }
            isEnabled = true
            preferences.set(true, forKey: enabledKey)
            if let snapshot { await sync(snapshot) }
            else { message = "等待额度数据更新后安排提醒。" }
        } else {
            isEnabled = false
            preferences.set(false, forKey: enabledKey)
            queuedSnapshot = nil
            let pending = await center.pending()
            center.remove(pending.map(\.identifier).filter { $0.hasPrefix(QuotaReminderPlan.prefix) })
            message = nil
        }
    }

    func sync(_ snapshot: DashboardSnapshot) async {
        guard isEnabled else { return }
        guard QuotaReminderPlan.reminders(for: snapshot, now: .now) != nil else {
            message = "等待最新额度数据后安排提醒。"
            return
        }
        queuedSnapshot = snapshot
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        while isEnabled, let current = queuedSnapshot {
            queuedSnapshot = nil
            await reconcile(current)
        }
    }

    private func reconcile(_ snapshot: DashboardSnapshot) async {
        guard let reminders = QuotaReminderPlan.reminders(for: snapshot, now: .now) else { return }
        guard await center.isAuthorized(), isEnabled else {
            message = "请在系统设置中允许 TokenBoard 通知。"
            return
        }
        let pending = await center.pending()
        guard isEnabled else { return }
        let existing = Dictionary(uniqueKeysWithValues: pending.filter { $0.identifier.hasPrefix(QuotaReminderPlan.prefix) }.map { ($0.identifier, $0) })
        for reminder in reminders {
            guard isEnabled else { return }
            let title = "\(reminder.providerName) 额度重置"
            let body = "\(reminder.windowTitle)预计已重置，打开 TokenBoard 查看最新额度。"
            if let request = existing[reminder.identifier],
               let trigger = request.trigger as? UNTimeIntervalNotificationTrigger,
               let date = trigger.nextTriggerDate(), abs(date.timeIntervalSince(reminder.date)) < 2,
               request.content.title == title, request.content.body == body { continue }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let interval = reminder.date.timeIntervalSinceNow
            guard interval > 1 else { continue }
            do {
                try await center.add(UNNotificationRequest(identifier: reminder.identifier, content: content,
                    trigger: UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)))
                if !isEnabled { center.remove([reminder.identifier]); return }
            } catch {
                message = "部分提醒安排失败，请稍后刷新。"
                return
            }
        }
        guard isEnabled else { return }
        let wanted = Set(reminders.map(\.identifier))
        center.remove(existing.keys.filter { !wanted.contains($0) })
        message = reminders.isEmpty ? "当前没有可安排的重置时间。" : nil
    }
}
