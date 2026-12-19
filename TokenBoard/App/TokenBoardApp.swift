import SwiftUI
import WidgetKit

@main
struct TokenBoardApp: App {
    @State private var store: DashboardStore = {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--skeleton-proof") {
            return DashboardStore(repository: PendingSnapshotRepository())
        }
        if ProcessInfo.processInfo.arguments.contains("--claude-usage-many-proof") {
            return DashboardStore(repository: ManySubscriptionsProofRepository())
        }
        if ProcessInfo.processInfo.arguments.contains("--claude-usage-live-proof") {
            return DashboardStore(repository: LiveProofSnapshotRepository())
        }
        if ProcessInfo.processInfo.arguments.contains("--claude-usage-short-proof") {
            return DashboardStore(repository: ShortProofSnapshotRepository())
        }
        if ProcessInfo.processInfo.arguments.contains("--claude-usage-tiny-proof") {
            return DashboardStore(repository: TinyProofSnapshotRepository())
        }
        if ProcessInfo.processInfo.arguments.contains("--claude-usage-minimal-proof") {
            return DashboardStore(repository: MinimalProofSnapshotRepository())
        }
        if ProcessInfo.processInfo.arguments.contains("--splash-demo") {
            return DashboardStore(repository: DemoSnapshotRepository())
        }
        #endif
        return DashboardStore(repository: RemoteSnapshotRepository())
    }()
    @State private var quotaReminders = QuotaReminderService()
    @AppStorage(BoardPreference.appearance, store: SharedStorage.preferences) private var appearance = AppAppearance.system.rawValue
    @AppStorage(BoardPreference.showUsedQuota, store: SharedStorage.preferences) private var showUsedQuota = false
    @AppStorage(BoardPreference.hideAmounts, store: SharedStorage.preferences) private var hideAmounts = false
    @AppStorage(BoardPreference.currency, store: SharedStorage.preferences) private var currency = "USD"
    @AppStorage(ClaudeConversationFontSize.preferenceKey) private var appFontSizeRaw = ClaudeConversationFontSize.standard.rawValue
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var splashVisible = true
    @State private var splashTransitionStartedAt: Date?

    @MainActor private func finishStartupIfReady() {
        guard splashVisible && splashTransitionStartedAt == nil else { return }
        if reduceMotion {
            splashTransitionStartedAt = .now
            splashVisible = false
            return
        }
        splashTransitionStartedAt = .now
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(StartupSplash.transitionDuration))
            splashVisible = false
        }
    }

    private var selectedAppearance: ColorScheme? {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--splash-dark") { return .dark }
        if ProcessInfo.processInfo.arguments.contains("--splash-light") { return .light }
        #endif
        return AppAppearance(rawValue: appearance)?.colorScheme
    }

    init() { SharedStorage.migratePreferences(); BoardFont.register(); MediaDiskCache.shared.schedulePeriodicCleanup() }

    var body: some Scene {
        WindowGroup {
            ZStack {
                BoardTheme.background.ignoresSafeArea()
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--refresh-proof") {
                    RefreshProofHost()
                } else if ProcessInfo.processInfo.arguments.contains("--usage-proof") {
                    UsageProofHost()
                } else if ProcessInfo.processInfo.arguments.contains("--widget-proof") {
                    WidgetProofHost(showUsed: ProcessInfo.processInfo.arguments.contains("--widget-proof-used"))
                } else if ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--chart-proof-") }) {
                    ChartProofHost(showRange: ProcessInfo.processInfo.arguments.contains("--chart-proof-range"))
                } else if ProcessInfo.processInfo.arguments.contains("--icon-audit") {
                    IconAuditView()
                } else {
                    AppShell(store: store, quotaReminders: quotaReminders)
                }
                #else
                AppShell(store: store, quotaReminders: quotaReminders)
                #endif
            }
            .overlayPreferenceValue(ClaudeWelcomeMarkBounds.self) { mark in
                if splashVisible {
                    TimelineView(.animation(paused: splashTransitionStartedAt == nil)) { timeline in
                        let elapsed = splashTransitionStartedAt.map { timeline.date.timeIntervalSince($0) } ?? 0
                        let progress = max(0, min(1, elapsed / StartupSplash.transitionDuration))
                        StartupSplash(transitionProgress: progress, welcomeMark: mark) {
                            finishStartupIfReady()
                        }
                    }
                }
            }
                .environment(\.claudeSplashVisible, splashVisible)
                .environment(\.appFontSize, ClaudeConversationFontSize.resolved(from: appFontSizeRaw))
                .font(BoardFont.sans(16))
                .preferredColorScheme(selectedAppearance)
                .environment(\.locale, Locale(identifier: "zh_CN"))
                .onChange(of: appFontSizeRaw) { _, _ in
                    UINavigationBar.appearance().titleTextAttributes = [.font: BoardFont.uiFont(17, weight: .semibold, family: .sans)]
                }
                .onChange(of: showUsedQuota) { _, _ in try? SharedStorage.publishSettings(); WidgetCenter.shared.reloadAllTimelines() }
                .onChange(of: hideAmounts) { _, _ in try? SharedStorage.publishSettings(); WidgetCenter.shared.reloadAllTimelines() }
                .onChange(of: appearance) { _, _ in try? SharedStorage.publishSettings(); WidgetCenter.shared.reloadAllTimelines() }
                .task {
                    #if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("--refresh-proof") || ProcessInfo.processInfo.arguments.contains("--usage-proof") || ProcessInfo.processInfo.arguments.contains("--widget-proof") || ProcessInfo.processInfo.arguments.contains("--icon-audit") || ProcessInfo.processInfo.arguments.contains("--settings-proof") || ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--chart-proof-") }) {
                        splashTransitionStartedAt = .now
                        splashVisible = false
                        return
                    }
                    if ProcessInfo.processInfo.arguments.contains("--splash-snapshot") { return }
                    if ProcessInfo.processInfo.arguments.contains("--shared-keychain-test") {
                        let result: String
                        do { try SharedStorage.verifyKeychainAccess(); result = "ok" }
                        catch { result = "failed" }
                        let path = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                            .appendingPathComponent("keychain-test-result.txt")
                        try? result.write(to: path, atomically: true, encoding: .utf8)
                        return
                    }
                    #endif
                    await store.load()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        Task {
                            if !splashVisible { await store.load() }
                        }
                    }
                    if phase == .active && currency == "CNY" { Task { await ExchangeRates.shared.refreshIfNeeded() } }
                }
                .task(id: scenePhase) {
                    // 停留在前台时定时刷新，数字保持最新；进入后台即停止。
                    guard scenePhase == .active else { return }
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(120))
                        guard !Task.isCancelled, !splashVisible else { continue }
                        await store.load()
                    }
                }
                .task(id: currency) {
                    if currency == "CNY" { await ExchangeRates.shared.refreshIfNeeded() }
                }
                .onChange(of: store.isLoading) { _, loading in
                    if !loading && store.errorMessage == nil, let snapshot = store.snapshot {
                        Task { await quotaReminders.sync(snapshot) }
                    }
                }
        }
    }
}

struct AppShell: View {
    let store: DashboardStore
    var quotaReminders = QuotaReminderService()

    var body: some View {
        ClaudeReplicaRootView(dashboardStore: store, quotaReminders: quotaReminders)
            .sensoryFeedback(trigger: store.manualRefreshCount) { _, _ in
                store.errorMessage == nil ? .impact(weight: .light, intensity: 1) : .warning
            }
    }
}
