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
        all().filter { identifiers.contains($0.id) }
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
    private func entry(snapshot: DashboardSnapshot?, serviceID: String?, offline: Bool, date: Date = .now) -> TokenEntry {
        let settings = SharedStorage.readSettings()
        return TokenEntry(date: date, snapshot: snapshot, serviceID: serviceID, isOffline: offline,
                          showUsed: settings.showUsedQuota,
                          hideAmounts: settings.hideAmounts,
                          appearance: settings.appearance)
    }
    func placeholder(in context: Context) -> TokenEntry {
        entry(snapshot: nil, serviceID: nil, offline: false)
    }
    func snapshot(for configuration: ChooseService, in context: Context) async -> TokenEntry {
        let snapshot = SharedStorage.load()
        return entry(snapshot: snapshot, serviceID: configuration.service?.id, offline: snapshot?.isStale == true)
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
        var entries = [entry(snapshot: result, serviceID: serviceID, offline: offline, date: now)]
        var reloadAt = now.addingTimeInterval(30 * 60)
        let target = WidgetServiceTarget.parseQuota(serviceID)
            ?? (serviceID == nil ? result?.accounts.first.map { WidgetServiceTarget(accountID: $0.id, trackKey: nil) } : nil)
        if let target,
           let account = result?.accounts.first(where: { $0.id == target.accountID }),
           let reset = account.visibleWindows(forTrack: target.trackKey).compactMap(\.resetAt).filter({ $0 > now && $0 < reloadAt }).min() {
            if reset.timeIntervalSince(now) >= 5 * 60 {
                entries.append(entry(snapshot: result, serviceID: serviceID, offline: offline, date: reset))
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
