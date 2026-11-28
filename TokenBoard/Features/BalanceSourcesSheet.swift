import SwiftUI

struct BalanceSourcesSheet: View {
    let dashboardStore: DashboardStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var payload: BalanceSourcesPayload?
    @State private var localSources: [VpnSubscriptionSource] = []
    @State private var localRecords: [String: VpnTrafficRecord] = [:]
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showsEditor = false
    @State private var pendingDeletion: PendingDeletion?

    /// 本机机场来源与 Mac 端余额来源合并展示，删除时按来源类型分流。
    private enum PendingDeletion: Identifiable {
        case local(VpnSubscriptionSource)
        case remote(BalanceSourceItem)

        var id: String {
            switch self {
            case .local(let source): return "local-" + source.id
            case .remote(let item): return "remote-" + item.id
            }
        }

        var name: String {
            switch self {
            case .local(let source): return source.name
            case .remote(let item): return item.name
            }
        }

        var isLocal: Bool {
            if case .local = self { return true }
            return false
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let errorMessage {
                        Text(errorMessage)
                            .font(BoardFont.sans(13))
                            .foregroundStyle(ClaudePalette.destructive)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                ClaudePalette.destructive.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                            )
                            .padding(.bottom, 14)
                    }

                    if isLoading && payload == nil && localSources.isEmpty {
                        VStack(spacing: 14) {
                            ProgressView()
                            Text("正在读取余额与订阅来源…")
                                .font(BoardFont.sans(13))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                        .frame(maxWidth: .infinity, minHeight: 180)
                    } else {
                        if let proxy = payload?.detectedLocalProxy {
                            ClaudeSectionHeader(title: "自动探测 · 本地反代", leading: 4, top: 8, bottom: 8)
                            detectedProxyCard(proxy)
                        }

                        ClaudeSectionHeader(title: "已添加的余额与订阅", leading: 4, top: 20, bottom: 8)
                        sourcesCard

                        Button {
                            ClaudeHaptics.impact()
                            showsEditor = true
                        } label: {
                            Label("添加 API 余额或机场订阅", systemImage: "plus")
                                .font(BoardFont.sans(15.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, minHeight: 48)
                                .background(BoardTheme.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 20)

                        Text("机场订阅由手机直接读取（链接只存本机钥匙串），不再经过 Mac；DeepSeek、OpenAI、OpenRouter、New API / One API 中转站仍由 Mac 探测端点与币种。支持扫码解析 Clash 订阅。")
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .padding(.horizontal, 6)
                            .padding(.top, 12)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .navigationTitle("余额与订阅来源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    ClaudeToolbarCloseButton(accessibilityLabel: "关闭") {
                        dismiss()
                    }
                }
                .sharedBackgroundVisibility(.hidden)

                ToolbarItem(placement: .primaryAction) {
                    Button {
                        ClaudeHaptics.impact()
                        showsEditor = true
                    } label: {
                        ClaudeGlyph.plus.sized(18)
                            .foregroundStyle(ClaudePalette.iconInk)
                    }
                    .accessibilityLabel("新增来源")
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .task { await loadSources() }
            .refreshable { await refreshEverything() }
            .sheet(isPresented: $showsEditor) {
                BalanceSourceEditorSheet(
                    onSaved: {
                        Task { await refreshEverything() }
                    }
                )
                .environment(\.colorScheme, colorScheme)
                .presentationDetents([.medium, .large])
                .presentationCornerRadius(32)
                .presentationDragIndicator(.visible)
                .presentationBackground(ClaudePalette.canvas)
            }
            .confirmationDialog(
                "删除来源？",
                isPresented: Binding(
                    get: { pendingDeletion != nil },
                    set: { if !$0 { pendingDeletion = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDeletion
            ) { pending in
                Button("删除「\(pending.name)」", role: .destructive) {
                    pendingDeletion = nil
                    Task {
                        switch pending {
                        case .local(let source): await deleteLocal(source)
                        case .remote(let item): await deleteRemote(item.id)
                        }
                    }
                }
                Button("取消", role: .cancel) {
                    pendingDeletion = nil
                }
            } message: { pending in
                Text(pending.isLocal
                     ? "删除后将从本机钥匙串移除订阅链接与最近一次流量记录。"
                     : "删除后将清除保存的凭据与余额记录。")
            }
        }
    }

    private func detectedProxyCard(_ proxy: BalanceAccount) -> some View {
        HStack(spacing: 12) {
            ProviderIcon(id: proxy.id, symbol: proxy.symbol, color: ClaudePalette.ink, size: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(proxy.name)
                    .font(BoardFont.sans(15.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                Text("\(proxy.caption) · \(proxy.formattedValue) \(proxy.unit)")
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            Spacer(minLength: 8)
            Text("自动读取")
                .font(BoardFont.sans(11.5, weight: .semibold))
                .foregroundStyle(ClaudePalette.statusGreen)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(ClaudePalette.statusGreen.opacity(0.12), in: Capsule())
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .claudeCard()
    }

    /// 本机机场订阅与 Mac 端来源合并后的行模型。
    private enum SourceRow: Identifiable {
        case local(VpnSubscriptionSource, VpnTrafficRecord?)
        case remote(BalanceSourceItem)

        var id: String {
            switch self {
            case .local(let source, _): return "local-" + source.id
            case .remote(let item): return "remote-" + item.id
            }
        }
    }

    /// 本机订阅优先；本机已有机场来源时不再显示 Mac 端那张卡，避免同一订阅出现两张。
    private var sourceRows: [SourceRow] {
        let local = localSources.map { SourceRow.local($0, localRecords[$0.id]) }
        let remote = (payload?.sources ?? [])
            .filter { $0.kind != "vpn_subscription" || localSources.isEmpty }
            .map { SourceRow.remote($0) }
        return local + remote
    }

    private var sourcesCard: some View {
        let rows = sourceRows
        return VStack(spacing: 0) {
            if rows.isEmpty {
                Text("尚未添加外部 API 余额或机场订阅，点击下方按钮添加。")
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.tertiaryInk)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 18)
            } else {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    sourceRowView(row)
                    if index + 1 < rows.count {
                        ClaudeDivider(leading: 58, trailing: 18)
                    }
                }
            }
        }
        .claudeCard()
    }

    @ViewBuilder
    private func sourceRowView(_ row: SourceRow) -> some View {
        switch row {
        case .local(let source, let record):
            localRow(source, record: record)
        case .remote(let item):
            remoteRow(item)
        }
    }

    /// 机场订阅统一用像素云（BrandLiangxin），与仪表盘余额卡保持一致。
    @ViewBuilder private func sourceIcon(vpn: Bool) -> some View {
        if vpn {
            Image("BrandLiangxin")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 18, height: 18)
                .foregroundStyle(Color.blue)
                .frame(width: 28)
        } else {
            Image(systemName: "creditcard")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(BoardTheme.accent)
                .frame(width: 28)
        }
    }

    private func localRow(_ source: VpnSubscriptionSource, record: VpnTrafficRecord?) -> some View {
        HStack(spacing: 12) {
            sourceIcon(vpn: true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(source.name)
                        .font(BoardFont.sans(15.5, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                    Text("本机直连")
                        .font(BoardFont.sans(11, weight: .medium))
                        .foregroundStyle(ClaudePalette.statusGreen)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(ClaudePalette.statusGreen.opacity(0.14), in: Capsule())
                }
                if let record, let info = record.info {
                    Text("\(info.unlimited ? "已用" : "剩余") \(VpnTrafficInfo.format(gb: info.remainingGB ?? info.usedGB)) GB · \(source.hostDescription)")
                        .font(BoardFont.mono(12))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                        .lineLimit(2)
                } else if let message = record?.errorMessage {
                    Text(message)
                        .font(BoardFont.mono(12))
                        .foregroundStyle(ClaudePalette.destructive)
                        .lineLimit(3)
                } else {
                    Text(source.hostDescription)
                        .font(BoardFont.mono(12))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Button {
                ClaudeHaptics.impact()
                pendingDeletion = .local(source)
            } label: {
                ClaudeGlyph.trash.sized(16)
                    .foregroundStyle(ClaudePalette.destructive.opacity(0.85))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("删除 \(source.name)")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func remoteRow(_ item: BalanceSourceItem) -> some View {
        HStack(spacing: 12) {
            sourceIcon(vpn: item.kind == "vpn_subscription")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(BoardFont.sans(15.5, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                    Text(item.kind == "vpn_subscription" ? "Mac 读取" : (item.currency ?? "AUTO"))
                        .font(BoardFont.sans(11, weight: .medium))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(ClaudePalette.warmSand, in: Capsule())
                }
                if let base = item.baseUrl, !base.isEmpty {
                    Text(base)
                        .font(BoardFont.mono(12))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                        .lineLimit(1)
                } else if let masked = item.maskedSecret, !masked.isEmpty {
                    Text(masked)
                        .font(BoardFont.mono(12))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Button {
                ClaudeHaptics.impact()
                pendingDeletion = .remote(item)
            } label: {
                ClaudeGlyph.trash.sized(16)
                    .foregroundStyle(ClaudePalette.destructive.opacity(0.85))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("删除 \(item.name)")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func loadSources() async {
        guard !isLoading else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--claude-sources-demo") {
            payload = Self.debugSample
            localSources = []
            localRecords = [:]
            return
        }
        #endif
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        let local = await VpnTrafficStore.shared.sources()
        let records = await VpnTrafficStore.shared.records()
        localSources = local
        localRecords = records
        do {
            payload = try await BalanceSourcesClient.shared.fetchSources()
        } catch {
            if dashboardStore.snapshot?.isDemo == true {
                #if DEBUG
                payload = Self.debugSample
                #endif
            } else if local.isEmpty {
                errorMessage = error.localizedDescription
            } else {
                // 本机订阅照常可用，只提示 Mac 端那部分读不到。
                errorMessage = "Mac 端来源暂时读不到（\(error.localizedDescription)），不影响本机机场订阅。"
            }
        }
    }

    /// 下拉刷新：先用真实网络重读本机机场订阅，再刷新 Mac 端来源。
    private func refreshEverything() async {
        _ = await VpnTrafficStore.shared.refreshAll(force: true)
        await loadSources()
        await dashboardStore.reloadNow()
    }

    private func deleteLocal(_ source: VpnSubscriptionSource) async {
        do {
            localSources = try await VpnTrafficStore.shared.delete(id: source.id)
            localRecords = await VpnTrafficStore.shared.records()
            await dashboardStore.reloadNow()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteRemote(_ id: String) async {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--claude-sources-demo") {
            if let existing = payload {
                payload = BalanceSourcesPayload(
                    sources: existing.sources.filter { $0.id != id },
                    detectedLocalProxy: existing.detectedLocalProxy
                )
            }
            return
        }
        #endif
        do {
            payload = try await BalanceSourcesClient.shared.deleteSource(id: id)
            await dashboardStore.reloadNow()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    #if DEBUG
    private static let debugSample = BalanceSourcesPayload(
        sources: [
            BalanceSourceItem(
                id: "vpn-demo",
                kind: "vpn_subscription",
                name: "示例机场",
                enabled: true,
                maskedSecret: "https://sub.example.com/link?••••"
            ),
            BalanceSourceItem(
                id: "api-ds",
                kind: "api_balance",
                name: "DeepSeek 官方",
                enabled: true,
                baseUrl: "https://api.deepseek.com",
                serviceType: "deepseek",
                balanceUrl: "user/balance",
                balancePath: "balance_infos.0.total_balance",
                currency: "CNY",
                hasSecret: true,
                maskedSecret: "sk-••••89ab"
            )
        ],
        detectedLocalProxy: BalanceAccount(
            id: "workbuddy",
            name: "WorkBuddy",
            symbol: "sparkles",
            value: "2,137.13",
            unit: "积分",
            caption: "剩余积分",
            remainingAmount: 2137.13,
            totalAmount: 4050
        )
    )
    #endif
}

private enum BalanceSourceKind: String, CaseIterable, Identifiable {
    case apiBalance = "api_balance"
    case vpnSubscription = "vpn_subscription"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .apiBalance: "API / 中转余额"
        case .vpnSubscription: "机场 / VPN 订阅"
        }
    }
}

private struct BalanceSourceEditorSheet: View {
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var kind: BalanceSourceKind = .apiBalance
    @State private var name: String = ""
    @State private var baseUrl: String = ""
    @State private var apiKey: String = ""
    @State private var currency: String = "AUTO"
    @State private var balanceUrl: String = ""
    @State private var balancePath: String = ""
    @State private var vpnUrl: String = ""
    @State private var showAdvanced = false

    @State private var isProbing = false
    @State private var isSaving = false
    @State private var probeResult: BalanceSourceProbeResult?
    @State private var errorMessage: String?
    @State private var showsQRScanner = false

    private var canSave: Bool {
        let hasName = !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !hasName || isSaving { return false }
        if kind == .vpnSubscription {
            return !vpnUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !baseUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ClaudeSegmentedPicker(
                        options: BalanceSourceKind.allCases,
                        selection: $kind,
                        compact: false,
                        title: \.title
                    )
                    .onChange(of: kind) { _, _ in
                        probeResult = nil
                        errorMessage = nil
                    }

                    fieldBlock("显示名称", placeholder: kind == .apiBalance ? "例如 DeepSeek / 中转站" : "例如 我的机场", text: $name, mono: false)

                    if kind == .apiBalance {
                        fieldBlock("Base URL", placeholder: "https://api.deepseek.com 或中转域名", text: $baseUrl, mono: true)
                        secureBlock("API Key / 访问令牌", placeholder: "sk-... 或中转站系统访问令牌", text: $apiKey)

                        VStack(alignment: .leading, spacing: 8) {
                            Text("货币符号（AUTO 会结合响应与域名自动识别）")
                                .font(BoardFont.sans(13, weight: .semibold))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .padding(.leading, 8)
                            HStack(spacing: 6) {
                                ForEach(["AUTO", "USD", "CNY", "EUR", "GBP"], id: \.self) { cur in
                                    let selected = currency == cur
                                    Button {
                                        ClaudeHaptics.impact()
                                        currency = cur
                                    } label: {
                                        Text(cur == "AUTO" ? "自动" : cur)
                                            .font(BoardFont.sans(13, weight: selected ? .semibold : .regular))
                                            .foregroundStyle(selected ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                                            .frame(maxWidth: .infinity, minHeight: 38)
                                            .background(selected ? ClaudePalette.warmSand : ClaudePalette.surface, in: Capsule())
                                            .overlay { Capsule().strokeBorder(selected ? ClaudePalette.ink.opacity(0.24) : ClaudePalette.border, lineWidth: 1) }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        DisclosureGroup("高级接口覆盖（可选）", isExpanded: $showAdvanced) {
                            VStack(spacing: 12) {
                                fieldBlock("余额路径 Subpath", placeholder: "例如 user/balance 或 api/user/info", text: $balanceUrl, mono: true)
                                fieldBlock("JSON 字段路径", placeholder: "例如 data.balance", text: $balancePath, mono: true)
                            }
                            .padding(.top, 10)
                        }
                        .font(BoardFont.sans(13.5, weight: .medium))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .padding(.horizontal, 6)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("订阅链接（支持 https:// 或 Clash 扫码结果）")
                                .font(BoardFont.sans(13, weight: .semibold))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .padding(.leading, 8)
                            HStack(spacing: 8) {
                                TextField("https://...", text: $vpnUrl)
                                    .font(BoardFont.mono(13.5))
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(.never)
                                    .keyboardType(.URL)
                                    .padding(.horizontal, 15)
                                    .frame(height: 46)
                                    .background(ClaudePalette.surface, in: Capsule())
                                    .overlay { Capsule().strokeBorder(ClaudePalette.border, lineWidth: 1) }

                                Button {
                                    ClaudeHaptics.impact()
                                    showsQRScanner = true
                                } label: {
                                    Image(systemName: "qrcode.viewfinder")
                                        .font(.system(size: 18, weight: .medium))
                                        .foregroundStyle(BoardTheme.accent)
                                        .frame(width: 46, height: 46)
                                        .background(ClaudePalette.surface, in: Circle())
                                        .overlay { Circle().strokeBorder(ClaudePalette.border, lineWidth: 1) }
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("扫码读取订阅链接")
                            }
                            Text("链接只保存在本机钥匙串，由手机直连机场读取流量，不再经过 Mac。")
                                .font(BoardFont.sans(12))
                                .foregroundStyle(ClaudePalette.tertiaryInk)
                                .padding(.leading, 8)
                                .padding(.top, 2)
                        }
                    }

                    Button {
                        ClaudeHaptics.impact()
                        Task { await runProbe() }
                    } label: {
                        HStack(spacing: 8) {
                            if isProbing { ProgressView().controlSize(.small) }
                            Text(isProbing ? "正在探测接口…" : (kind == .apiBalance ? "自动探测端点与余额" : "测试读取剩余流量"))
                                .font(BoardFont.sans(14.5, weight: .semibold))
                        }
                        .foregroundStyle(BoardTheme.accent)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(BoardTheme.accent.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isProbing)

                    if let probeResult {
                        probeStatusCard(probeResult)
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(BoardFont.sans(13))
                            .foregroundStyle(ClaudePalette.destructive)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(ClaudePalette.destructive.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .navigationTitle("添加余额与订阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    ClaudeToolbarCloseButton(accessibilityLabel: "取消") { dismiss() }
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    ClaudeToolbarSaveButton(accessibilityLabel: "保存来源", canSave: canSave, saving: isSaving) {
                        Task { await save() }
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .fullScreenCover(isPresented: $showsQRScanner) {
                GenericQRScannerSheet(
                    title: "对准机场 / VPN 订阅二维码",
                    subtitle: "自动提取 https:// 或 clash:// 中的真实订阅链接"
                ) { scanned in
                    vpnUrl = extractClashSubscriptionURL(scanned)
                    probeResult = nil
                }
            }
        }
    }

    private func probeStatusCard(_ res: BalanceSourceProbeResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if res.ok {
                let display = "\(res.currencySymbol ?? "")\(res.formattedValue ?? "—") \(res.unit ?? res.currency ?? "")"
                Text("探测成功：\(display)")
                    .font(BoardFont.sans(14, weight: .semibold))
                    .foregroundStyle(ClaudePalette.statusGreen)
                if let note = res.note, !note.isEmpty {
                    Text(note)
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
            } else {
                Text(res.error ?? "探测失败")
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.destructive)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            (res.ok ? ClaudePalette.statusGreen : ClaudePalette.destructive).opacity(0.08),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }

    private func fieldBlock(_ title: String, placeholder: String, text: Binding<String>, mono: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(BoardFont.sans(13, weight: .semibold))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .padding(.leading, 8)
            TextField(placeholder, text: text)
                .font(mono ? BoardFont.mono(13.5) : BoardFont.sans(15))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(.horizontal, 15)
                .frame(height: 46)
                .background(ClaudePalette.surface, in: Capsule())
                .overlay { Capsule().strokeBorder(ClaudePalette.border, lineWidth: 1) }
        }
    }

    private func secureBlock(_ title: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(BoardFont.sans(13, weight: .semibold))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .padding(.leading, 8)
            SecureField(placeholder, text: text)
                .font(BoardFont.mono(13.5))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(.horizontal, 15)
                .frame(height: 46)
                .background(ClaudePalette.surface, in: Capsule())
                .overlay { Capsule().strokeBorder(ClaudePalette.border, lineWidth: 1) }
        }
    }

    private func extractClashSubscriptionURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "clash",
              let urlVal = comps.queryItems?.first(where: { $0.name == "url" })?.value else {
            return trimmed
        }
        return urlVal
    }

    private func runProbe() async {
        isProbing = true
        errorMessage = nil
        defer { isProbing = false }
        if kind == .vpnSubscription {
            // 机场流量由手机自己请求，不依赖 Mac 的 DNS / 代理环境。
            do {
                let info = try await VpnTrafficStore.fetchTraffic(urlString: vpnUrl)
                let expiry = info.expiresAt.map { ISO8601DateFormatter().string(from: $0) }
                if let remaining = info.remainingGB, let total = info.totalGB {
                    probeResult = BalanceSourceProbeResult(
                        ok: true,
                        amount: remaining,
                        totalAmount: total,
                        formattedValue: VpnTrafficInfo.format(gb: remaining),
                        unit: "GB",
                        expiresAt: expiry,
                        note: "手机直连读取成功"
                    )
                } else {
                    probeResult = BalanceSourceProbeResult(
                        ok: true,
                        amount: info.usedGB,
                        formattedValue: VpnTrafficInfo.format(gb: info.usedGB),
                        unit: "GB",
                        expiresAt: expiry,
                        note: "订阅不限量，已用 \(VpnTrafficInfo.format(gb: info.usedGB)) GB"
                    )
                }
            } catch {
                probeResult = BalanceSourceProbeResult(
                    ok: false,
                    error: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                )
            }
            return
        }
        do {
            let res = try await BalanceSourcesClient.shared.probeSource(
                kind: kind.rawValue,
                name: name.isEmpty ? nil : name,
                baseUrl: kind == .apiBalance ? baseUrl : nil,
                apiKey: kind == .apiBalance ? apiKey : nil,
                currency: kind == .apiBalance ? currency : nil,
                balanceUrl: balanceUrl.isEmpty ? nil : balanceUrl,
                balancePath: balancePath.isEmpty ? nil : balancePath,
                vpnUrl: kind == .vpnSubscription ? vpnUrl : nil
            )
            probeResult = res
            if res.ok {
                if let sub = res.balanceUrl, !sub.isEmpty { balanceUrl = sub }
                if let path = res.balancePath, !path.isEmpty { balancePath = path }
                if currency == "AUTO", let cur = res.currency, !cur.isEmpty { currency = cur }
                if let resolved = res.resolvedUrl, !resolved.isEmpty { vpnUrl = resolved }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func save() async {
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        if kind == .vpnSubscription {
            let trimmedURL = vpnUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            let source = VpnSubscriptionSource(
                id: "vpnlocal-" + UUID().uuidString.prefix(8).lowercased(),
                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                url: trimmedURL
            )
            do {
                try await VpnTrafficStore.shared.save(source)
                // 存完立刻读一次，把失败原因留在卡片上，而不是存完才发现读不到。
                _ = await VpnTrafficStore.shared.refreshAll(force: true)
                ClaudeHaptics.impact()
                onSaved()
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            return
        }
        do {
            _ = try await BalanceSourcesClient.shared.saveSource(
                kind: kind.rawValue,
                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                baseUrl: kind == .apiBalance ? baseUrl.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
                apiKey: kind == .apiBalance ? apiKey.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
                serviceType: probeResult?.serviceType,
                balanceUrl: balanceUrl.isEmpty ? nil : balanceUrl.trimmingCharacters(in: .whitespacesAndNewlines),
                balancePath: balancePath.isEmpty ? nil : balancePath.trimmingCharacters(in: .whitespacesAndNewlines),
                currency: currency,
                vpnUrl: kind == .vpnSubscription ? vpnUrl.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            )
            ClaudeHaptics.impact()
            onSaved()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
