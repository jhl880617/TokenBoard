import SwiftUI

struct ModelPricingView: View {
    let dashboardStore: DashboardStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.boardBottomBarHeight) private var bottomBarHeight

    @State private var payload: ModelPricesPayload?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var searchQuery = ""
    @State private var showOfficialSection = true
    @State private var isSyncingRemote = false
    @State private var editorTarget: PriceEditorDraft?

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    struct PriceEditorDraft: Identifiable {
        let id = UUID()
        let originalProvider: String
        let originalModel: String
        var provider: String
        var model: String
        var currency: String
        var input: String
        var output: String
        var cacheRead: String
        var cacheWrite: String
        var isNew: Bool
        var canDelete: Bool

        init(
            provider: String,
            model: String,
            currency: String,
            input: String,
            output: String,
            cacheRead: String,
            cacheWrite: String,
            isNew: Bool,
            canDelete: Bool
        ) {
            self.originalProvider = provider
            self.originalModel = model
            self.provider = provider
            self.model = model
            self.currency = currency
            self.input = input
            self.output = output
            self.cacheRead = cacheRead
            self.cacheWrite = cacheWrite
            self.isNew = isNew
            self.canDelete = canDelete
        }
    }

    private var libraryEntries: [ModelPriceEntry] {
        guard let payload else { return [] }
        var seen = Set<String>()
        var merged: [ModelPriceEntry] = []
        for entry in payload.official + payload.remote where seen.insert(entry.id).inserted {
            merged.append(entry)
        }
        return merged
    }

    /// 价格库 = 内置官方价格 + 线上同步价格（litellm/openrouter），去重后展示。
    private var filteredLibrary: [ModelPriceEntry] {
        let base = libraryEntries.sorted {
            if $0.provider != $1.provider { return $0.provider < $1.provider }
            return $0.model < $1.model
        }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.model.lowercased().contains(q) || $0.provider.lowercased().contains(q)
        }
    }

    /// 只列真正读到过使用记录的 CLI 来源（后端 `providers`），没装/没数据的不出现。
    private var providerOptions: [String] {
        var seen = Set<String>()
        var detected: [String] = []
        for id in payload?.providers ?? [] {
            let key = id.lowercased()
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            detected.append(key)
        }
        let order = Self.providerOrder
        return detected.sorted { lhs, rhs in
            let l = order.firstIndex(of: lhs) ?? order.count
            let r = order.firstIndex(of: rhs) ?? order.count
            return l == r ? lhs < rhs : l < r
        }
    }

    private static let providerOrder = [
        "claude-code", "codex", "antigravity", "grok", "workbuddy", "deepseek", "kimi", "openrouter"
    ]

    static func providerTitle(_ id: String) -> String {
        switch id.lowercased() {
        case "claude-code", "claude_code": return "Claude Code"
        case "codex", "openai-codex": return "Codex"
        case "antigravity": return "Antigravity"
        case "grok": return "Grok"
        case "workbuddy": return "WorkBuddy"
        case "deepseek": return "DeepSeek"
        case "kimi", "moonshot": return "Kimi"
        case "openrouter": return "OpenRouter"
        case "ciyuan": return "Ciyuan"
        case "command-code": return "Command Code"
        case "trytokenfactory": return "Token Factory"
        case "devin": return "Devin"
        default: return id
        }
    }

    static func numberText(_ value: Double) -> String {
        if value == 0 { return "0" }
        var text = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), value)
        while text.last == "0" { text.removeLast() }
        if text.last == "." { text.removeLast() }
        return text
    }

    private var fxAutoUpdateNote: String? {
        guard let payload else { return nil }
        var parts: [String] = []
        if let source = payload.fxSource, !source.isEmpty { parts.append(source) }
        if let raw = payload.fxUpdatedAt,
           let date = Self.isoFractionalFormatter.date(from: raw) ?? Self.isoFormatter.date(from: raw) {
            parts.append(date.formatted(.relative(presentation: .named)))
        }
        return parts.isEmpty ? nil : "汇率自动更新 · " + parts.joined(separator: " · ")
    }

    private var customList: [ModelPriceEntry] {
        (payload?.custom ?? []).sorted {
            if $0.provider != $1.provider { return $0.provider < $1.provider }
            return $0.model < $1.model
        }
    }

    private var unpricedList: [UnpricedModelItem] {
        payload?.unpriced ?? []
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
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
                            .padding(.bottom, 16)
                    }

                    if isLoading && payload == nil {
                        VStack(spacing: 14) {
                            ProgressView()
                            Text("正在读取模型价格表…")
                                .font(BoardFont.sans(13))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                        .frame(maxWidth: .infinity, minHeight: 200)
                    } else if let payload {
                        summaryBanner(fxUsdCny: payload.fxUsdCny)
                            .padding(.bottom, 12)

                        if !unpricedList.isEmpty {
                            ClaudeSectionHeader(title: "待填写价格", leading: 4, top: 14, bottom: 8)
                            unpricedCard
                        }

                        ClaudeSectionHeader(title: "自定义价格", leading: 4, top: 22, bottom: 8)
                        customCard

                        officialHeaderRow
                        if showOfficialSection {
                            libraryCard
                        }
                    } else if dashboardStore.snapshot?.isDemo == true {
                        demoUnavailableCard
                    }
                    UsageUpdatedFooter(
                        updatedAt: payload?.remoteSyncedAt.flatMap {
                            Self.isoFractionalFormatter.date(from: $0) ?? Self.isoFormatter.date(from: $0)
                        },
                        isRefreshing: isLoading || isSyncingRemote
                    )
                    .padding(.top, 18)
                    .id("pricing.footer")
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 36)
            }
            .task(id: payload?.remoteSyncedAt) {
                #if DEBUG
                guard ProcessInfo.processInfo.arguments.contains("--claude-pricing-bottom") else { return }
                try? await Task.sleep(for: .milliseconds(300))
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) { scrollProxy.scrollTo("pricing.footer", anchor: .bottom) }
                #endif
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // 底部 dock 叠在页面之上，导航栈级别的安全区传不进这层 ScrollView，
                // 推入的价格页只能自己让出高度，否则最后一屏（「更新于」）会被盖住。
                if bottomBarHeight > 0 {
                    Color.clear.frame(height: bottomBarHeight)
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            ClaudeFloatingHeaderBar(title: "模型价格", leading: .back { dismiss() }) {
                HStack(spacing: 8) {
                    ClaudeCircleIconButton(accessibilityLabel: "同步官方价格") {
                        ClaudeHaptics.impact()
                        Task { await syncRemotePrices() }
                    } label: {
                        if isSyncingRemote {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(ClaudePalette.iconInk)
                        }
                    }
                    .disabled(isSyncingRemote)

                    ClaudeCircleIconButton(accessibilityLabel: "新增自定义价格") {
                        ClaudeHaptics.impact()
                        editorTarget = PriceEditorDraft(
                            provider: "antigravity",
                            model: "",
                            currency: "USD",
                            input: "",
                            output: "",
                            cacheRead: "",
                            cacheWrite: "",
                            isNew: true,
                            canDelete: false
                        )
                    } label: {
                        ClaudeGlyph.plus.sized(19)
                            .foregroundStyle(ClaudePalette.iconInk)
                    }
                }
            }
        }
        .boardBackground()
        .background(ClaudeInteractivePopEnabler(enabled: true))
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .task { await loadPrices() }
        .refreshable { await loadPrices() }
        .sheet(item: $editorTarget) { target in
            ModelPriceEditorSheet(
                draft: target,
                library: libraryEntries,
                providers: providerOptions,
                onSaved: { updated in
                    payload = updated
                    Task { await dashboardStore.reloadNow() }
                },
                onDeleted: { updated in
                    payload = updated
                    Task { await dashboardStore.reloadNow() }
                }
            )
            .environment(\.colorScheme, colorScheme)
            .presentationDetents([.medium, .large])
            .presentationCornerRadius(36)
            .presentationDragIndicator(.visible)
            .presentationBackground(ClaudePalette.canvas)
        }
    }

    private func summaryBanner(fxUsdCny: Double) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("计价单位：每百万 Token（1M）")
                    .font(BoardFont.sans(13, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                if let count = payload?.remoteModelCount, count > 0 {
                    Text("价格库 \(count) 个模型（\(payload?.remoteSource ?? "线上")），查不到才需手填")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                } else {
                    Text("自定义规则覆盖内置官方价格，保存后自动重算账单")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                }
                if let note = fxAutoUpdateNote {
                    Text(note)
                        .font(BoardFont.sans(11))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                }
            }
            Spacer(minLength: 8)
            Text(String(format: "1 USD = ¥%.2f", fxUsdCny))
                .font(BoardFont.mono(12, weight: .medium))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(ClaudePalette.warmSand, in: Capsule())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .claudeCard()
    }

    private var unpricedCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(unpricedList.enumerated()), id: \.element.id) { index, item in
                Button {
                    ClaudeHaptics.impact()
                    editorTarget = PriceEditorDraft(
                        provider: item.provider,
                        model: item.model,
                        currency: "USD",
                        input: "",
                        output: "",
                        cacheRead: "",
                        cacheWrite: "",
                        isNew: true,
                        canDelete: false
                    )
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.model)
                                .font(BoardFont.sans(15, weight: .medium))
                                .foregroundStyle(ClaudePalette.ink)
                                .lineLimit(1)
                            Text("\(item.source ?? item.provider) · 已统计 \(UsageFormat.tokens(item.tokenCount)) Tokens")
                                .font(BoardFont.sans(12))
                                .foregroundStyle(ClaudePalette.tertiaryInk)
                        }
                        Spacer(minLength: 8)
                        Text("去填写")
                            .font(BoardFont.sans(12, weight: .semibold))
                            .foregroundStyle(BoardTheme.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(BoardTheme.accent.opacity(0.12), in: Capsule())
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if index + 1 < unpricedList.count {
                    ClaudeDivider(leading: 18, trailing: 18)
                }
            }
        }
        .claudeCard()
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(BoardTheme.accent.opacity(0.28), lineWidth: 1)
        }
    }

    private var customCard: some View {
        VStack(spacing: 0) {
            if customList.isEmpty {
                HStack(spacing: 10) {
                    Text("暂无自定义价格，点击右上角「+」或点选下方官方模型即可覆盖。")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
            } else {
                ForEach(Array(customList.enumerated()), id: \.element.id) { index, entry in
                    priceRow(entry: entry, isCustom: true)
                    if index + 1 < customList.count {
                        ClaudeDivider(leading: 18, trailing: 18)
                    }
                }
            }
        }
        .claudeCard()
    }

    private var officialHeaderRow: some View {        VStack(alignment: .leading, spacing: 10) {
            Button {
                ClaudeHaptics.impact()
                withAnimation(.snappy(duration: 0.22)) {
                    showOfficialSection.toggle()
                }
            } label: {
                HStack {
                    ClaudeSectionHeader(title: "模型价格库（\(filteredLibrary.count)）", leading: 4, top: 22, bottom: 0)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                        .rotationEffect(.degrees(showOfficialSection ? 0 : -90))
                        .padding(.top, 22)
                        .padding(.trailing, 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showOfficialSection {
                HStack(spacing: 8) {
                    ClaudeGlyph.search.sized(15)
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                    TextField("搜索模型名或来源（如 opus、grok）", text: $searchQuery)
                        .font(BoardFont.sans(14))
                        .foregroundStyle(ClaudePalette.ink)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(ClaudePalette.tertiaryInk)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 40)
                .background(ClaudePalette.surface, in: Capsule())
                .overlay { Capsule().strokeBorder(ClaudePalette.border, lineWidth: 1) }
                .padding(.bottom, 8)
            }
        }
    }

    private var libraryCard: some View {
        LazyVStack(spacing: 0) {
            if filteredLibrary.isEmpty {
                Text("未找到匹配的模型价格")
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.tertiaryInk)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 16)
            } else {
                ForEach(Array(filteredLibrary.enumerated()), id: \.element.id) { index, entry in
                    priceRow(entry: entry, isCustom: false)
                    if index + 1 < filteredLibrary.count {
                        ClaudeDivider(leading: 18, trailing: 18)
                    }
                }
            }
        }
        .claudeCard()
    }

    private func priceRow(entry: ModelPriceEntry, isCustom: Bool) -> some View {
        Button {
            ClaudeHaptics.impact()
            editorTarget = PriceEditorDraft(
                provider: entry.provider,
                model: entry.model,
                currency: entry.currency,
                input: formatNumber(entry.input),
                output: formatNumber(entry.output),
                cacheRead: formatNumber(entry.cacheRead),
                cacheWrite: formatNumber(entry.cacheWrite),
                isNew: !isCustom,
                canDelete: isCustom
            )
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.model)
                        .font(BoardFont.sans(15, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(entry.provider)
                            .font(BoardFont.mono(12))
                            .foregroundStyle(ClaudePalette.tertiaryInk)
                        Text("·")
                            .foregroundStyle(ClaudePalette.tertiaryInk)
                        Text("入 \(entry.currencySymbol)\(formatNumber(entry.input)) / 出 \(entry.currencySymbol)\(formatNumber(entry.output))")
                            .font(BoardFont.mono(12))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if isCustom {
                    Button {
                        ClaudeHaptics.impact()
                        Task { await deleteCustom(entry) }
                    } label: {
                        ClaudeGlyph.trash.sized(16)
                            .foregroundStyle(ClaudePalette.destructive.opacity(0.85))
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("删除自定义价格 \(entry.model)")
                } else {
                    ClaudeGlyph.chevron.sized(12)
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var demoUnavailableCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("当前处于演示模式")
                .font(BoardFont.sans(15, weight: .medium))
                .foregroundStyle(ClaudePalette.ink)
            Text("连接 Mac 网关后即可查看官方价格库、待填写模型及写入自定义单价。")
                .font(BoardFont.sans(13))
                .foregroundStyle(ClaudePalette.secondaryInk)
        }
        .padding(18)
        .claudeCard()
        .padding(.top, 8)
    }

    private func loadPrices() async {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--claude-pricing-demo") || args.contains("--claude-pricing-editor-demo") {
            payload = args.contains("--claude-pricing-many-proof") ? Self.manyProofPayload : Self.debugSamplePayload
            if args.contains("--claude-pricing-editor-demo"), editorTarget == nil, let first = Self.debugSamplePayload.unpriced.first {
                editorTarget = PriceEditorDraft(
                    provider: first.provider,
                    model: first.model,
                    currency: "USD",
                    input: "",
                    output: "",
                    cacheRead: "",
                    cacheWrite: "",
                    isNew: true,
                    canDelete: false
                )
            }
            return
        }
        #endif
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        for attempt in 0..<2 {
            do {
                payload = try await ModelPricingClient.shared.fetchPrices()
                return
            } catch is CancellationError {
                // 视图重建会取消在途请求，不能当失败弹给用户；换一轮重取，已卸载就直接退出
                if Task.isCancelled || attempt == 1 { return }
            } catch {
                if payload == nil, dashboardStore.snapshot?.isDemo == true {
                    #if DEBUG
                    payload = Self.debugSamplePayload
                    #endif
                    errorMessage = nil
                } else {
                    errorMessage = error.localizedDescription
                }
                return
            }
        }
    }

    #if DEBUG
    private static let debugSamplePayload = ModelPricesPayload(
        fxUsdCny: 7.05,
        official: [
            ModelPriceEntry(provider: "antigravity", model: "claude-opus-5-5", currency: "USD", input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25),
            ModelPriceEntry(provider: "antigravity", model: "claude-sonnet-5-5", currency: "USD", input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75),
            ModelPriceEntry(provider: "codex", model: "gpt-5.3-codex", currency: "USD", input: 1.75, output: 14, cacheRead: 0.175, cacheWrite: 0)
        ],
        remote: [
            ModelPriceEntry(provider: "grok", model: "grok-4.7", currency: "USD", input: 2, output: 6, cacheRead: 0.5, cacheWrite: 0, source: "litellm"),
            ModelPriceEntry(provider: "grok", model: "grok-4.7-latest", currency: "USD", input: 2, output: 6, cacheRead: 0.5, cacheWrite: 0, source: "litellm"),
            ModelPriceEntry(provider: "antigravity", model: "gemini-4-hydrogen", currency: "USD", input: 3, output: 15, cacheRead: 0.3, cacheWrite: 0, source: "litellm")
        ],
        custom: [
            ModelPriceEntry(provider: "workbuddy", model: "deepseek-v4.1-flash", currency: "CNY", input: 1.2, output: 2.4, cacheRead: 0.2, cacheWrite: 0)
        ],
        unpriced: [
            UnpricedModelItem(provider: "antigravity", model: "gemini-pro-orchestrator-neon", source: "Antigravity", tokenCount: 1_840_000, requestCount: 42)
        ],
        providers: ["antigravity", "codex", "deepseek", "devin", "grok", "workbuddy"],
        fxUpdatedAt: "2026-11-28T09:00:00Z",
        fxSource: "open.er-api.com",
        remoteSyncedAt: "2026-11-25T02:00:00Z",
        remoteSource: "litellm",
        remoteModelCount: 1850
    )

    /// 长列表样本：只用于在模拟器里验证「最后一屏不被 dock 遮住」。
    private static var manyProofPayload: ModelPricesPayload {
        var rows: [ModelPriceEntry] = []
        for index in 1...40 {
            rows.append(ModelPriceEntry(
                provider: index.isMultiple(of: 2) ? "codex" : "antigravity",
                model: "proof-model-\(index)",
                currency: "USD",
                input: Double(index),
                output: Double(index) * 3,
                cacheRead: Double(index) / 10,
                cacheWrite: 0
            ))
        }
        let base = debugSamplePayload
        return ModelPricesPayload(
            fxUsdCny: base.fxUsdCny,
            official: base.official + rows,
            remote: base.remote,
            custom: base.custom,
            unpriced: base.unpriced,
            providers: base.providers,
            fxUpdatedAt: base.fxUpdatedAt,
            fxSource: base.fxSource,
            remoteSyncedAt: base.remoteSyncedAt,
            remoteSource: base.remoteSource,
            remoteModelCount: base.remoteModelCount
        )
    }
    #endif

    private func syncRemotePrices() async {
        guard !isSyncingRemote else { return }
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--claude-pricing-demo") || args.contains("--claude-pricing-editor-demo") {
            return
        }
        #endif
        isSyncingRemote = true
        errorMessage = nil
        defer { isSyncingRemote = false }
        do {
            payload = try await ModelPricingClient.shared.syncRemotePrices()
            await dashboardStore.reloadNow()
        } catch is CancellationError {
            // 页面卸载导致的取消，保留原价格表
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteCustom(_ entry: ModelPriceEntry) async {
        do {
            payload = try await ModelPricingClient.shared.deletePrice(provider: entry.provider, model: entry.model)
            await dashboardStore.reloadNow()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func formatNumber(_ value: Double) -> String {
        Self.numberText(value)
    }
}

private struct ModelPriceEditorSheet: View {
    @State var draft: ModelPricingView.PriceEditorDraft
    let library: [ModelPriceEntry]
    let providers: [String]
    let onSaved: (ModelPricesPayload) -> Void
    let onDeleted: (ModelPricesPayload) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var usesCustomProvider = false
    @State private var showsModelPicker = false
    @State private var pickedEntry: ModelPriceEntry?

    init(
        draft: ModelPricingView.PriceEditorDraft,
        library: [ModelPriceEntry],
        providers: [String],
        onSaved: @escaping (ModelPricesPayload) -> Void,
        onDeleted: @escaping (ModelPricesPayload) -> Void
    ) {
        _draft = State(initialValue: draft)
        self.library = library
        self.providers = providers
        self.onSaved = onSaved
        self.onDeleted = onDeleted
        let isKnown = providers.contains { $0.caseInsensitiveCompare(draft.provider) == .orderedSame }
        _usesCustomProvider = State(initialValue: !isKnown && !draft.provider.isEmpty)
    }

    private var canSave: Bool {
        !draft.provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draft.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && parsedRate(draft.input) != nil
            && parsedRate(draft.output) != nil
            && parsedRate(draft.cacheRead, defaultZero: true) != nil
            && parsedRate(draft.cacheWrite, defaultZero: true) != nil
            && !isSaving
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let errorMessage {
                        Text(errorMessage)
                            .font(BoardFont.sans(13))
                            .foregroundStyle(ClaudePalette.destructive)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                ClaudePalette.destructive.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                            )
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        fieldLabel("来源 Provider")
                        if providers.isEmpty || usesCustomProvider {
                            TextField("provider", text: $draft.provider)
                                .font(BoardFont.mono(14))
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .padding(.horizontal, 15)
                                .frame(height: 46)
                                .background(ClaudePalette.surface, in: Capsule())
                                .overlay { Capsule().strokeBorder(ClaudePalette.border, lineWidth: 1) }
                            if !providers.isEmpty {
                                Button {
                                    usesCustomProvider = false
                                } label: {
                                    Text("从常见来源中选择")
                                        .font(BoardFont.sans(12, weight: .semibold))
                                        .foregroundStyle(BoardTheme.accent)
                                }
                                .buttonStyle(.plain)
                                .padding(.leading, 8)
                            }
                        } else {
                            Menu {
                                ForEach(providers, id: \.self) { id in
                                    Button {
                                        draft.provider = id
                                    } label: {
                                        if id.caseInsensitiveCompare(draft.provider) == .orderedSame {
                                            Label(ModelPricingView.providerTitle(id), systemImage: "checkmark")
                                        } else {
                                            Text(ModelPricingView.providerTitle(id))
                                        }
                                    }
                                }
                                Divider()
                                Button("手动输入…") { usesCustomProvider = true }
                            } label: {
                                HStack(spacing: 10) {
                                    ProviderIcon(id: draft.provider, symbol: "circle", size: 24)
                                    Text(ModelPricingView.providerTitle(draft.provider))
                                        .font(BoardFont.sans(15, weight: .medium))
                                        .foregroundStyle(ClaudePalette.ink)
                                    Spacer(minLength: 8)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(ClaudePalette.tertiaryInk)
                                }
                                .padding(.horizontal, 15)
                                .frame(height: 46)
                                .background(ClaudePalette.surface, in: Capsule())
                                .overlay { Capsule().strokeBorder(ClaudePalette.border, lineWidth: 1) }
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            fieldLabel("模型名 Model")
                            Spacer(minLength: 8)
                            if !library.isEmpty {
                                Button {
                                    ClaudeHaptics.impact()
                                    showsModelPicker = true
                                } label: {
                                    Text("从价格库选择")
                                        .font(BoardFont.sans(12, weight: .semibold))
                                        .foregroundStyle(BoardTheme.accent)
                                }
                                .buttonStyle(.plain)
                                .padding(.trailing, 8)
                            }
                        }
                        TextField("如 claude-opus-5-5", text: $draft.model)
                            .font(BoardFont.mono(14))
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .padding(.horizontal, 15)
                            .frame(height: 46)
                            .background(ClaudePalette.surface, in: Capsule())
                            .overlay { Capsule().strokeBorder(ClaudePalette.border, lineWidth: 1) }
                        if let pickedEntry {
                            Text("已按价格库填入 \(pickedEntry.provider) · \(pickedEntry.model)，可修改后保存")
                                .font(BoardFont.sans(11))
                                .foregroundStyle(ClaudePalette.tertiaryInk)
                                .padding(.leading, 8)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        fieldLabel("计价币种（每 1M Tokens）")
                        HStack(spacing: 8) {
                            ForEach(["USD", "CNY"], id: \.self) { cur in
                                let selected = draft.currency.uppercased() == cur
                                Button {
                                    ClaudeHaptics.impact()
                                    draft.currency = cur
                                } label: {
                                    Text(cur == "USD" ? "美元 (USD)" : "人民币 (CNY)")
                                        .font(BoardFont.sans(14, weight: selected ? .semibold : .regular))
                                        .foregroundStyle(selected ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                                        .frame(maxWidth: .infinity, minHeight: 42)
                                        .background(
                                            selected ? ClaudePalette.warmSand : ClaudePalette.surface,
                                            in: Capsule()
                                        )
                                        .overlay {
                                            Capsule().strokeBorder(
                                                selected ? ClaudePalette.ink.opacity(0.24) : ClaudePalette.border,
                                                lineWidth: 1
                                            )
                                        }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        fieldLabel("费率明细（每百万 Token）")
                        HStack(spacing: 10) {
                            rateField(title: "输入 Input", text: $draft.input, placeholder: "如 5.0")
                            rateField(title: "输出 Output", text: $draft.output, placeholder: "如 25.0")
                        }
                        HStack(spacing: 10) {
                            rateField(title: "缓存读取 Cache Read", text: $draft.cacheRead, placeholder: "可选 0")
                            rateField(title: "缓存写入 Cache Write", text: $draft.cacheWrite, placeholder: "可选 0")
                        }
                    }

                    if draft.canDelete {
                        Button(role: .destructive) {
                            ClaudeHaptics.impact()
                            Task { await deleteEntry() }
                        } label: {
                            Text("删除此自定义价格并恢复官方值")
                                .font(BoardFont.sans(14, weight: .medium))
                                .foregroundStyle(ClaudePalette.destructive)
                                .frame(maxWidth: .infinity, minHeight: 46)
                                .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(isSaving)
                        .padding(.top, 4)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 20)
            }
            .scrollDismissesKeyboard(.interactively)
            .foregroundStyle(ClaudePalette.ink)
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .navigationTitle(draft.isNew ? "设置模型价格" : "编辑自定义价格")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    ClaudeToolbarCloseButton(accessibilityLabel: "取消编辑") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    ClaudeToolbarSaveButton(accessibilityLabel: "保存模型价格", canSave: canSave, saving: isSaving) {
                        Task { await saveEntry() }
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .presentationBackground(ClaudePalette.canvas)
        .onAppear {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--claude-pricing-picker-demo") {
                showsModelPicker = true
            }
            #endif
        }
        .sheet(isPresented: $showsModelPicker) {
            ModelLibraryPickerSheet(entries: library, preferProvider: draft.provider) { entry in
                applyPick(entry)
            }
            .presentationDetents([.medium, .large])
            .presentationCornerRadius(36)
            .presentationBackground(ClaudePalette.canvas)
        }
    }

    private func applyPick(_ entry: ModelPriceEntry) {
        draft.provider = entry.provider
        draft.model = entry.model
        draft.currency = entry.currency.uppercased()
        draft.input = ModelPricingView.numberText(entry.input)
        draft.output = ModelPricingView.numberText(entry.output)
        draft.cacheRead = ModelPricingView.numberText(entry.cacheRead)
        draft.cacheWrite = ModelPricingView.numberText(entry.cacheWrite)
        pickedEntry = entry
        usesCustomProvider = false
        ClaudeHaptics.impact()
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title)
            .font(BoardFont.sans(13, weight: .semibold))
            .foregroundStyle(ClaudePalette.secondaryInk)
            .padding(.leading, 8)
    }

    private func rateField(title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(BoardFont.sans(12))
                .foregroundStyle(ClaudePalette.tertiaryInk)
                .padding(.leading, 6)
            TextField(placeholder, text: text)
                .font(BoardFont.mono(14))
                .keyboardType(.decimalPad)
                .padding(.horizontal, 14)
                .frame(height: 44)
                .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(ClaudePalette.border, lineWidth: 1)
                }
        }
        .frame(maxWidth: .infinity)
    }

    private func parsedRate(_ raw: String, defaultZero: Bool = false) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return defaultZero ? 0 : nil }
        guard let value = Double(trimmed), value.isFinite, value >= 0 else { return nil }
        return value
    }

    private func saveEntry() async {
        guard let inp = parsedRate(draft.input),
              let out = parsedRate(draft.output),
              let cr = parsedRate(draft.cacheRead, defaultZero: true),
              let cw = parsedRate(draft.cacheWrite, defaultZero: true) else {
            errorMessage = "请填写有效的非负数字价格"
            return
        }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        do {
            let updated = try await ModelPricingClient.shared.upsertPrice(
                provider: draft.provider.trimmingCharacters(in: .whitespacesAndNewlines),
                model: draft.model.trimmingCharacters(in: .whitespacesAndNewlines),
                currency: draft.currency.uppercased(),
                input: inp,
                output: out,
                cacheRead: cr,
                cacheWrite: cw
            )
            ClaudeHaptics.impact()
            onSaved(updated)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteEntry() async {
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        do {
            let updated = try await ModelPricingClient.shared.deletePrice(
                provider: draft.originalProvider,
                model: draft.originalModel
            )
            ClaudeHaptics.impact()
            onDeleted(updated)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct ModelLibraryPickerSheet: View {
    let entries: [ModelPriceEntry]
    let preferProvider: String
    let onPick: (ModelPriceEntry) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filtered: [ModelPriceEntry] {
        let base = entries.sorted { lhs, rhs in
            let lhsPreferred = lhs.provider.caseInsensitiveCompare(preferProvider) == .orderedSame
            let rhsPreferred = rhs.provider.caseInsensitiveCompare(preferProvider) == .orderedSame
            if lhsPreferred != rhsPreferred { return lhsPreferred }
            if lhs.provider != rhs.provider { return lhs.provider < rhs.provider }
            return lhs.model < rhs.model
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.model.lowercased().contains(q) || $0.provider.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    ClaudeGlyph.search.sized(15)
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                    TextField("搜索模型名（如 grok-4.7）", text: $query)
                        .font(BoardFont.sans(14))
                        .foregroundStyle(ClaudePalette.ink)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(ClaudePalette.tertiaryInk)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 40)
                .background(ClaudePalette.surface, in: Capsule())
                .overlay { Capsule().strokeBorder(ClaudePalette.border, lineWidth: 1) }
                .padding(.horizontal, 18)
                .padding(.top, 8)

                if filtered.isEmpty {
                    Text("价格库里没有匹配的模型")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(filtered.enumerated()), id: \.element.id) { index, entry in
                                Button {
                                    onPick(entry)
                                    dismiss()
                                } label: {
                                    HStack(spacing: 12) {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(entry.model)
                                                .font(BoardFont.sans(15, weight: .medium))
                                                .foregroundStyle(ClaudePalette.ink)
                                                .lineLimit(1)
                                            Text("\(ModelPricingView.providerTitle(entry.provider)) · 入 \(entry.currencySymbol)\(ModelPricingView.numberText(entry.input)) / 出 \(entry.currencySymbol)\(ModelPricingView.numberText(entry.output))")
                                                .font(BoardFont.mono(12))
                                                .foregroundStyle(ClaudePalette.secondaryInk)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 8)
                                        Image(systemName: "plus.circle")
                                            .font(.system(size: 16))
                                            .foregroundStyle(BoardTheme.accent)
                                    }
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 12)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if index + 1 < filtered.count {
                                    ClaudeDivider(leading: 18, trailing: 18)
                                }
                            }
                        }
                        .padding(.bottom, 20)
                    }
                }
            }
            .background(ClaudePalette.canvas)
            .navigationTitle("从价格库选择")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    ClaudeToolbarCloseButton(accessibilityLabel: "关闭价格库") {
                        dismiss()
                    }
                }
            }
        }
        .presentationBackground(ClaudePalette.canvas)
    }
}
