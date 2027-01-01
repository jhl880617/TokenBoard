import SwiftUI

struct ModelPricingView: View {
    enum PageTab: String, CaseIterable, Identifiable {
        case prices
        case sources

        var id: String { rawValue }
        var title: String {
            switch self {
            case .prices: return "模型价格"
            case .sources: return "余额与订阅"
            }
        }
    }

    let dashboardStore: DashboardStore
    var initialTab: PageTab = .prices

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.boardBottomBarHeight) private var bottomBarHeight

    @State private var activeTab: PageTab = .prices
    @State private var sourcesAddTrigger = 0
    @State private var sourcesRefreshAction: (() async -> Void)?
    @State private var pricing: T3UsagePricingSettings?
    @State private var isLoading = false
    @State private var errorMessage: String?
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
        enum Mode: String, CaseIterable, Identifiable {
            case price
            case alias

            var id: String { rawValue }
            var title: String { self == .price ? "设置价格" : "映射模型" }
        }

        let id = UUID()
        let originalModel: String?
        var model: String
        var mode: Mode
        var input: String
        var output: String
        var cacheRead: String
        var cacheWrite: String
        var aliasTarget: String

        var isNew: Bool { originalModel == nil }

        init(
            originalModel: String? = nil,
            model: String = "",
            mode: Mode = .price,
            input: String = "",
            output: String = "",
            cacheRead: String = "",
            cacheWrite: String = "",
            aliasTarget: String = ""
        ) {
            self.originalModel = originalModel
            self.model = model
            self.mode = mode
            self.input = input
            self.output = output
            self.cacheRead = cacheRead
            self.cacheWrite = cacheWrite
            self.aliasTarget = aliasTarget
        }
    }

    static func numberText(_ value: Double) -> String {
        if value == 0 { return "0" }
        var text = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), value)
        while text.last == "0" { text.removeLast() }
        if text.last == "." { text.removeLast() }
        return text
    }

    private var isDemo: Bool {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        return args.contains("--claude-pricing-demo") || args.contains("--claude-pricing-editor-demo")
        #else
        return false
        #endif
    }

    private var unpricedList: [T3UnpricedModel] {
        #if DEBUG
        if isDemo { return Self.demoUnpriced }
        #endif
        return T3UsageStore.shared.unpricedModels
    }

    private var pricingInfo: T3UsagePricingInfo? {
        #if DEBUG
        if isDemo { return Self.demoPricingInfo }
        #endif
        return T3UsageStore.shared.pricingInfo
    }

    private var canEdit: Bool { pricing?.canEdit ?? false }
    private var customModels: [String] { pricing?.customModels ?? [] }

    private var pricingMetadataText: String? {
        guard let info = pricingInfo else { return nil }
        var parts: [String] = []
        if let source = info.source, !source.isEmpty {
            if source.lowercased().contains("litellm") {
                parts.append("LiteLLM 自动价表")
            } else if let host = URL(string: source)?.host {
                parts.append(host)
            } else {
                parts.append(source)
            }
        }
        if let raw = info.fetchedAt,
           let date = Self.isoFractionalFormatter.date(from: raw) ?? Self.isoFormatter.date(from: raw) {
            parts.append("更新于 " + date.formatted(.relative(presentation: .named)))
        }
        if let known = info.knownModels, known > 0 {
            parts.append("已加载 \(known) 个模型")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Picker("", selection: $activeTab) {
                    ForEach(PageTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.bottom, 16)

                if activeTab == .prices {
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

                    if pricing == nil && dashboardStore.snapshot?.isDemo == true && !isDemo {
                        demoUnavailableCard
                    } else {
                        summaryBanner
                            .padding(.bottom, 12)

                        if !unpricedList.isEmpty {
                            ClaudeSectionHeader(title: "待填写价格", leading: 4, top: 14, bottom: 8)
                            unpricedCard
                        }

                        ClaudeSectionHeader(title: "自定义价格与映射", leading: 4, top: 22, bottom: 8)
                        customCard
                    }
                } else {
                    BalanceSourcesSheet(
                        dashboardStore: dashboardStore,
                        embedded: true,
                        addTrigger: sourcesAddTrigger,
                        onRegisterRefresh: { action in
                            sourcesRefreshAction = action
                        }
                    )
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 36)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // 底部 dock 叠在页面之上，导航栈级别的安全区传不进这层 ScrollView，
            // 推入的价格页只能自己让出高度，否则底部内容会被盖住。
            if bottomBarHeight > 0 {
                Color.clear.frame(height: bottomBarHeight)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            ClaudeFloatingHeaderBar(title: "价格与来源", leading: .back { dismiss() }, showsBlurBackdrop: true) {
                ClaudeCircleIconButton(accessibilityLabel: activeTab == .prices ? "新增自定义价格" : "新增余额或订阅来源") {
                    ClaudeHaptics.impact()
                    if activeTab == .prices {
                        editorTarget = PriceEditorDraft()
                    } else {
                        sourcesAddTrigger += 1
                    }
                } label: {
                    ClaudeGlyph.plus.sized(20)
                        .foregroundStyle(ClaudePalette.iconInk)
                }
            }
        }
        .boardBackground()
        .background(ClaudeInteractivePopEnabler(enabled: true))
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            activeTab = initialTab
        }
        .task { await loadPricing() }
        .refreshable {
            if activeTab == .prices {
                await loadPricing(forceUsage: true)
            } else if let refreshSources = sourcesRefreshAction {
                await refreshSources()
            } else {
                _ = await VpnTrafficStore.shared.refreshAll(force: true)
                await dashboardStore.reloadNow()
            }
        }
        .sheet(item: $editorTarget) { target in
            ModelPriceEditorSheet(
                draft: target,
                aliases: pricing?.aliases ?? [:],
                existingOverrides: Set((pricing?.overrides ?? [:]).keys),
                onSaved: { updated in
                    pricing = updated
                    Task { await dashboardStore.reloadNow() }
                },
                onDeleted: { updated in
                    pricing = updated
                    Task { await dashboardStore.reloadNow() }
                }
            )
            .environment(\.colorScheme, colorScheme)
            .presentationDetents([.medium, .large])
            .presentationCornerRadius(ClaudeRadius.sheet)
            .presentationDragIndicator(.hidden)
            .presentationBackground(ClaudePalette.groupedBackground)
        }
    }

    private var summaryBanner: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("计价单位：每百万 Token（USD）")
                    .font(BoardFont.sans(13, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                Text("内置价格由 T3 维护；自定义价格与映射会应用到过去与未来的全部用量")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.tertiaryInk)
                if let metadata = pricingMetadataText {
                    Text(metadata)
                        .font(BoardFont.sans(11))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                }
                if let pricing, !pricing.canEdit {
                    Text("当前令牌为只读权限，无法修改模型价格")
                        .font(BoardFont.sans(11))
                        .foregroundStyle(ClaudePalette.destructive)
                }
            }
            Spacer(minLength: 8)
            if isLoading {
                ProgressView()
                    .controlSize(.small)
            }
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
                    editorTarget = PriceEditorDraft(model: item.model, mode: .price)
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.model)
                                .font(BoardFont.sans(15, weight: .medium))
                                .foregroundStyle(ClaudePalette.ink)
                                .lineLimit(1)
                            Text("\(item.provider ?? "T3 用量") · 已统计 \(UsageFormat.tokens(item.tokenCount)) Tokens · \(item.requestCount) 次请求")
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
                .disabled(!canEdit && pricing != nil)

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
            if customModels.isEmpty {
                HStack(spacing: 10) {
                    Text("还没有自定义价格或映射。添加一行即可设置。")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
            } else {
                ForEach(Array(customModels.enumerated()), id: \.element) { index, model in
                    customRow(model: model)
                    if index + 1 < customModels.count {
                        ClaudeDivider(leading: 18, trailing: 18)
                    }
                }
            }
        }
        .claudeCard()
    }

    private func customRow(model: String) -> some View {
        let override = pricing?.overrides[model]
        let alias = pricing?.aliases[model]
        return HStack(spacing: 12) {
            if canEdit {
                Button {
                    openEditor(model: model)
                } label: {
                    customRowMain(model: model, override: override, alias: alias)
                }
                .buttonStyle(.plain)
            } else {
                customRowMain(model: model, override: override, alias: alias)
            }
            if canEdit {
                Button {
                    ClaudeHaptics.impact()
                    Task { await deleteCustom(model) }
                } label: {
                    ClaudeGlyph.trash.sized(15)
                        .foregroundStyle(ClaudePalette.destructive.opacity(0.85))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("删除自定义价格 \(model)")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func customRowMain(model: String, override: T3UsagePriceOverride?, alias: String?) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model)
                    .font(BoardFont.sans(15, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(1)
                if let alias {
                    Text("映射到 \(alias)")
                        .font(BoardFont.mono(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineLimit(1)
                } else if let override {
                    Text(overrideSummary(override))
                        .font(BoardFont.mono(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if canEdit {
                ClaudeGlyph.chevron.sized(11)
                    .foregroundStyle(ClaudePalette.tertiaryInk)
            }
        }
        .contentShape(Rectangle())
    }

    private func overrideSummary(_ override: T3UsagePriceOverride) -> String {
        var parts = ["入 $\(Self.numberText(override.input))", "出 $\(Self.numberText(override.output))"]
        if let cacheRead = override.cacheRead { parts.append("缓存读 $\(Self.numberText(cacheRead))") }
        if let cacheWrite = override.cacheWrite { parts.append("缓存写 $\(Self.numberText(cacheWrite))") }
        return parts.joined(separator: " · ")
    }

    private var demoUnavailableCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("当前处于演示模式")
                .font(BoardFont.sans(15, weight: .medium))
                .foregroundStyle(ClaudePalette.ink)
            Text("连接 T3 后即可查看待填写模型、自定义价格与模型映射。")
                .font(BoardFont.sans(13))
                .foregroundStyle(ClaudePalette.secondaryInk)
        }
        .padding(18)
        .claudeCard()
        .padding(.top, 8)
    }

    private func openEditor(model: String) {
        ClaudeHaptics.impact()
        let override = pricing?.overrides[model]
        let alias = pricing?.aliases[model]
        editorTarget = PriceEditorDraft(
            originalModel: model,
            model: model,
            mode: alias != nil ? .alias : .price,
            input: override.map { Self.numberText($0.input) } ?? "",
            output: override.map { Self.numberText($0.output) } ?? "",
            cacheRead: rateText(override?.cacheRead),
            cacheWrite: rateText(override?.cacheWrite),
            aliasTarget: alias ?? ""
        )
    }

    private func rateText(_ value: Double?) -> String {
        guard let value else { return "" }
        return Self.numberText(value)
    }

    private func loadPricing(forceUsage: Bool = false) async {
        #if DEBUG
        if isDemo {
            pricing = Self.demoPricing
            errorMessage = nil
            if ProcessInfo.processInfo.arguments.contains("--claude-pricing-editor-demo"),
               editorTarget == nil, let first = Self.demoUnpriced.first {
                editorTarget = PriceEditorDraft(model: first.model, mode: .price)
            }
            return
        }
        #endif
        if dashboardStore.snapshot?.isDemo == true && !T3Settings.isConfigured { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            await T3UsageStore.shared.refresh(force: forceUsage)
            pricing = try await T3CodeBackend.shared.usagePricingSettings()
        } catch is CancellationError {
            // 视图卸载导致的取消，保留已展示内容
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteCustom(_ model: String) async {
        errorMessage = nil
        do {
            let updated = try await T3CodeBackend.shared.updateUsagePricing(
                priceChanges: [model: nil],
                aliasChanges: [model: nil]
            )
            pricing = updated
            ClaudeHaptics.impact()
            await dashboardStore.reloadNow()
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    #if DEBUG
    private static let demoPricing = T3UsagePricingSettings(
        overrides: [
            "workbuddy/deepseek-v4.1-flash": T3UsagePriceOverride(input: 0.3, output: 0.48, cacheRead: 0.006, cacheWrite: 0),
            "gemini-3.8-flash-n": T3UsagePriceOverride(input: 0.75, output: 3.75, cacheRead: 0.075, cacheWrite: 0)
        ],
        aliases: ["gemini-4-hydrogen-tiered-high": "gemini-4-hydrogen"],
        canEdit: true
    )

    private static let demoUnpriced: [T3UnpricedModel] = [
        T3UnpricedModel(model: "gemini-4-helium", provider: "Antigravity", tokenCount: 5_716_190, requestCount: 79)
    ]

    private static let demoPricingInfo = T3UsagePricingInfo(
        status: "fresh",
        source: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json",
        fetchedAt: "2026-12-20T14:36:27.994Z",
        knownModels: 6671
    )
    #endif
}

private struct ModelPriceEditorSheet: View {
    @State var draft: ModelPricingView.PriceEditorDraft
    let aliases: [String: String]
    let existingOverrides: Set<String>
    let onSaved: (T3UsagePricingSettings) -> Void
    let onDeleted: (T3UsagePricingSettings) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(
        draft: ModelPricingView.PriceEditorDraft,
        aliases: [String: String],
        existingOverrides: Set<String>,
        onSaved: @escaping (T3UsagePricingSettings) -> Void,
        onDeleted: @escaping (T3UsagePricingSettings) -> Void
    ) {
        _draft = State(initialValue: draft)
        self.aliases = aliases
        self.existingOverrides = existingOverrides
        self.onSaved = onSaved
        self.onDeleted = onDeleted
    }

    private var trimmedModel: String {
        draft.model.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedTarget: String {
        draft.aliasTarget.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var createsCycle: Bool {
        guard draft.mode == .alias, !trimmedTarget.isEmpty, !trimmedModel.isEmpty else { return false }
        var seen = Set<String>()
        var cursor = trimmedTarget
        while seen.insert(cursor).inserted {
            if cursor == trimmedModel { return true }
            guard let next = aliases[cursor] else { return false }
            cursor = next
        }
        return true
    }

    private var canSave: Bool {
        guard !isSaving, !trimmedModel.isEmpty else { return false }
        switch draft.mode {
        case .price:
            return parsedRequired(draft.input) != nil
                && parsedRequired(draft.output) != nil
                && validOptional(draft.cacheRead)
                && validOptional(draft.cacheWrite)
        case .alias:
            return !trimmedTarget.isEmpty && trimmedTarget != trimmedModel && !createsCycle
        }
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
                        fieldLabel("模型 ID")
                        TextField("如 gemini-4-helium", text: $draft.model)
                            .font(BoardFont.mono(14))
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .disabled(!draft.isNew)
                            .opacity(draft.isNew ? 1 : 0.65)
                            .padding(.horizontal, 15)
                            .frame(height: 46)
                            .background(ClaudePalette.surface, in: Capsule())
                            .overlay { Capsule().strokeBorder(ClaudePalette.border, lineWidth: 1) }
                        if draft.isNew {
                            Text("填写 T3 用量中显示的完整模型名")
                                .font(BoardFont.sans(11))
                                .foregroundStyle(ClaudePalette.tertiaryInk)
                                .padding(.leading, 8)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        fieldLabel("设置方式")
                        Picker("", selection: $draft.mode) {
                            ForEach(ModelPricingView.PriceEditorDraft.Mode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    if draft.mode == .price {
                        VStack(alignment: .leading, spacing: 10) {
                            fieldLabel("费率明细（USD / 百万 Token）")
                            HStack(spacing: 10) {
                                rateField(title: "输入 Input", text: $draft.input, placeholder: "如 1.5")
                                rateField(title: "输出 Output", text: $draft.output, placeholder: "如 7.5")
                            }
                            HStack(spacing: 10) {
                                rateField(title: "缓存读取 Cache Read", text: $draft.cacheRead, placeholder: "可选")
                                rateField(title: "缓存写入 Cache Write", text: $draft.cacheWrite, placeholder: "可选")
                            }
                            Text("缓存项留空表示不单独计价；保存后 T3 会按新价格重算历史与未来用量。")
                                .font(BoardFont.sans(11))
                                .foregroundStyle(ClaudePalette.tertiaryInk)
                                .padding(.leading, 8)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            fieldLabel("映射到模型")
                            TextField("目标模型 ID", text: $draft.aliasTarget)
                                .font(BoardFont.mono(14))
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .padding(.horizontal, 15)
                                .frame(height: 46)
                                .background(ClaudePalette.surface, in: Capsule())
                                .overlay { Capsule().strokeBorder(ClaudePalette.border, lineWidth: 1) }
                            if !trimmedModel.isEmpty && trimmedTarget == trimmedModel {
                                Text("不能映射到自身")
                                    .font(BoardFont.sans(11))
                                    .foregroundStyle(ClaudePalette.destructive)
                                    .padding(.leading, 8)
                            } else if createsCycle {
                                Text("映射不能形成循环")
                                    .font(BoardFont.sans(11))
                                    .foregroundStyle(ClaudePalette.destructive)
                                    .padding(.leading, 8)
                            } else {
                                Text("保存后，该模型的全部用量会按目标模型的自动价格计价。")
                                    .font(BoardFont.sans(11))
                                    .foregroundStyle(ClaudePalette.tertiaryInk)
                                    .padding(.leading, 8)
                            }
                        }
                    }

                    if draft.originalModel != nil {
                        Button(role: .destructive) {
                            ClaudeHaptics.impact()
                            Task { await deleteEntry() }
                        } label: {
                            Text("删除此自定义规则并恢复自动价格")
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
            .background(ClaudePalette.groupedBackground.ignoresSafeArea())
            .navigationTitle(draft.isNew ? "设置模型价格" : "编辑模型价格")
            .navigationBarTitleDisplayMode(.inline)
            .appSheetNavigationInset()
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
        .presentationBackground(ClaudePalette.groupedBackground)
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

    private func parsedRequired(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite, value >= 0 else { return nil }
        return value
    }

    private func validOptional(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        guard let value = Double(trimmed) else { return false }
        return value.isFinite && value >= 0
    }

    private func optionalRate(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite, value >= 0 else { return nil }
        return value
    }

    private func saveEntry() async {
        guard !isSaving else { return }
        let model = trimmedModel
        guard !model.isEmpty else {
            errorMessage = "请填写模型 ID"
            return
        }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        do {
            let updated: T3UsagePricingSettings
            switch draft.mode {
            case .price:
                guard let input = parsedRequired(draft.input), let output = parsedRequired(draft.output) else {
                    errorMessage = "请填写有效的非负输入与输出价格"
                    return
                }
                let override = T3UsagePriceOverride(
                    input: input,
                    output: output,
                    cacheRead: optionalRate(draft.cacheRead),
                    cacheWrite: optionalRate(draft.cacheWrite)
                )
                var aliasChanges: [String: String?] = [:]
                if aliases[model] != nil { aliasChanges[model] = nil }
                updated = try await T3CodeBackend.shared.updateUsagePricing(
                    priceChanges: [model: override],
                    aliasChanges: aliasChanges
                )
            case .alias:
                let target = trimmedTarget
                guard !target.isEmpty else {
                    errorMessage = "请填写目标模型"
                    return
                }
                guard target != model else {
                    errorMessage = "不能映射到自身"
                    return
                }
                guard !createsCycle else {
                    errorMessage = "映射不能形成循环"
                    return
                }
                var priceChanges: [String: T3UsagePriceOverride?] = [:]
                if existingOverrides.contains(model) { priceChanges[model] = nil }
                updated = try await T3CodeBackend.shared.updateUsagePricing(
                    priceChanges: priceChanges,
                    aliasChanges: [model: target]
                )
            }
            ClaudeHaptics.impact()
            onSaved(updated)
            dismiss()
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteEntry() async {
        guard let original = draft.originalModel else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        do {
            let updated = try await T3CodeBackend.shared.updateUsagePricing(
                priceChanges: [original: nil],
                aliasChanges: [original: nil]
            )
            ClaudeHaptics.impact()
            onDeleted(updated)
            dismiss()
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
