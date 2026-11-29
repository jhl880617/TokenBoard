import AppIntents
import SwiftUI
import WidgetKit

struct WidgetService: AppEntity {
    let id: String
    let name: String
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "服务")
    static let defaultQuery = ServiceQuery()
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct ServiceQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [WidgetService] {
        let liveByID = Dictionary(uniqueKeysWithValues: all().map { ($0.id, $0) })
        // 即使某项订阅暂时掉线不在当前快照里，也要保留已绑定的实体 ID，避免 WidgetKit 将其清空或顶替成别的服务。
        return identifiers.map { id in
            liveByID[id] ?? WidgetService(id: id, name: WidgetServiceTarget.fallbackEntityName(for: id))
        }
    }
    func suggestedEntities() async throws -> [WidgetService] { all() }
    func entities(matching string: String) async throws -> [WidgetService] {
        all().filter { $0.name.localizedCaseInsensitiveContains(string) }
    }
    private func all() -> [WidgetService] {
        guard let snapshot = SharedStorage.load() else { return [] }
        let quotaServices = snapshot.accounts.flatMap { account -> [WidgetService] in
            var items = [WidgetService(id: WidgetServiceTarget.makeQuotaID(accountID: account.id), name: account.displayName)]
            let tracks = account.allTrackGroups
            if tracks.count > 1 {
                items += tracks.compactMap { group -> WidgetService? in
                    guard !group.title.isEmpty else { return nil }
                    return WidgetService(
                        id: WidgetServiceTarget.makeQuotaID(accountID: account.id, trackKey: group.id),
                        name: "\(account.displayName) · \(group.title)"
                    )
                }
            }
            return items
        }
        return quotaServices
            + snapshot.balances.map { WidgetService(id: "balance:" + $0.id, name: $0.name) }
    }
}

struct ChooseService: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "选择服务"
    static var description = IntentDescription("选择要显示的额度或余额。")
    @Parameter(title: "服务") var service: WidgetService?
}

struct TokenProvider: AppIntentTimelineProvider {
    init() { BoardFont.register() }
    private func entry(snapshot: DashboardSnapshot?, serviceID: String?, serviceName: String? = nil, offline: Bool, date: Date = .now) -> TokenEntry {
        let settings = SharedStorage.readSettings()
        return TokenEntry(date: date, snapshot: snapshot, serviceID: serviceID, serviceName: serviceName, isOffline: offline,
                          showUsed: settings.showUsedQuota,
                          hideAmounts: settings.hideAmounts,
                          appearance: settings.appearance)
    }
    func placeholder(in context: Context) -> TokenEntry {
        entry(snapshot: nil, serviceID: nil, offline: false)
    }
    func snapshot(for configuration: ChooseService, in context: Context) async -> TokenEntry {
        let snapshot = SharedStorage.load()
        // 仅在“添加小组件”画廊预览时展示首个可用服务；桌面实装小组件绝不自动替补别的服务。
        let previewFallbackID: String? = context.isPreview
            ? (snapshot?.accounts.first.map { WidgetServiceTarget.makeQuotaID(accountID: $0.id) }
                ?? snapshot?.balances.first.map { "balance:" + $0.id })
            : nil
        let serviceID = configuration.service?.id ?? previewFallbackID
        return entry(snapshot: snapshot, serviceID: serviceID, serviceName: configuration.service?.name, offline: snapshot?.isStale == true)
    }
    func timeline(for configuration: ChooseService, in context: Context) async -> Timeline<TokenEntry> {
        let result: DashboardSnapshot?
        let offline: Bool
        do {
            result = try await RemoteSnapshotRepository.shared.fetchSnapshot()
            offline = result?.isStale == true
        } catch {
            result = SharedStorage.load()
            offline = true
        }
        let now = Date.now
        let serviceID = configuration.service?.id
        let serviceName = configuration.service?.name
        var entries = [entry(snapshot: result, serviceID: serviceID, serviceName: serviceName, offline: offline, date: now)]
        var reloadAt = now.addingTimeInterval(30 * 60)
        if let target = WidgetServiceTarget.parseQuota(serviceID),
           let account = result?.accounts.first(where: { $0.id == target.accountID }),
           let reset = account.visibleWindows(forTrack: target.trackKey).compactMap(\.resetAt).filter({ $0 > now && $0 < reloadAt }).min() {
            if reset.timeIntervalSince(now) >= 5 * 60 {
                entries.append(entry(snapshot: result, serviceID: serviceID, serviceName: serviceName, offline: offline, date: reset))
            }
            reloadAt = max(now.addingTimeInterval(5 * 60), reset.addingTimeInterval(5))
        }
        return Timeline(entries: entries, policy: .after(reloadAt))
    }
}

@main
struct TokenBoardWidget: Widget {
    let kind = "TokenBoardWidget"
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: ChooseService.self, provider: TokenProvider()) { entry in
            TokenWidgetView(entry: entry)
        }
        .configurationDisplayName("服务额度")
        .description("查看服务额度、积分与流量。")
        .supportedFamilies([.systemSmall])
        .contentMarginsDisabled()
    }
}
