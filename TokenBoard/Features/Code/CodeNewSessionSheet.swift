import SwiftUI

struct CodeNewSessionSheet: View {
    @Bindable var store: CodeStore
    var initialEngine: String? = nil
    var initialCwd: String? = nil
    var initialProjectID: String? = nil
    let onCreated: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedCwd = ""
    @State private var selectedEngine = ""
    @State private var followsDefault = true
    @State private var thinking: CodeThinkingLevel? = nil
    @State private var modelID: String?
    @State private var showsModelPicker = false
    @State private var requestError: String?
    @State private var creating = false

    private struct ProjectChoice: Identifiable {
        let id: String
        let title: String
        let cwd: String
        let project: CodeProject?
        let isNoProject: Bool
    }

    private var selectedProjectID: String? {
        store.projects.first { $0.workspaceRoot == selectedCwd }?.id
    }

    private func selectDefaultEngine() {
        let engines = visibleEngines.map(\.engine)
        let preferred = store.defaultEngine(project: selectedProjectID)
        selectedEngine = [preferred, initialEngine].compactMap { $0 }.first(where: engines.contains) ?? engines.first ?? ""
        modelID = nil
        thinking = nil
    }

    private var visibleEngines: [CodeEngineStatus] {
        store.readyEngines(project: selectedProjectID)
    }

    /// 仅展示当前已就绪 CLI 的 T3 收藏模型，一键同时选定 CLI 与模型。
    private var quickFavorites: [CodeFavoriteModel] {
        store.activeFavoriteModels(project: selectedProjectID)
    }

    /// 仅展示项目列表（包含 T3 的「无项目」），不再列出 Mac 目录浏览器。
    private var projectChoices: [ProjectChoice] {
        var choices: [ProjectChoice] = []
        var seenCwds = Set<String>()

        for project in store.projects {
            let cwd = project.workspaceRoot.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cwd.isEmpty, seenCwds.insert(cwd).inserted else { continue }
            choices.append(ProjectChoice(
                id: project.id,
                title: project.displayTitle,
                cwd: cwd,
                project: project,
                isNoProject: project.isNoProject
            ))
        }

        if !choices.contains(where: \.isNoProject) {
            let fallbackNoProjectCwd = store.sessions.first(where: {
                $0.projectId == nil || $0.projectName == "No project" || $0.projectName == "无项目"
            })?.cwd ?? (NSHomeDirectory() + "/.t3/scratch")
            choices.insert(ProjectChoice(
                id: CodeProject.noProjectFilterID,
                title: "无项目",
                cwd: fallbackNoProjectCwd,
                project: nil,
                isNoProject: true
            ), at: 0)
        } else if let idx = choices.firstIndex(where: \.isNoProject), idx != 0 {
            let item = choices.remove(at: idx)
            choices.insert(item, at: 0)
        }
        return choices
    }

    private var selectedModelDisplayName: String {
        store.model(modelID, engine: selectedEngine)?.displayName ?? "默认模型"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !quickFavorites.isEmpty {
                        ClaudeSectionHeader(title: "收藏模型", leading: 4, top: 6, bottom: 8)
                        favoritesQuickStrip
                    }

                    ClaudeSectionHeader(title: "CLI", leading: 4, top: quickFavorites.isEmpty ? 6 : 20, bottom: 8)
                    engineCard

                    ClaudeSectionHeader(title: "项目", leading: 4, top: 20, bottom: 8)
                    projectsCard

                    ClaudeSectionHeader(title: "模型", leading: 4, top: 20, bottom: 8)
                    modelCard

                    if let requestError {
                        Text(requestError)
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(ClaudePalette.destructive)
                            .padding(.top, 10)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 32)
            }
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .appTitledHeader("新建编程会话") {
                AppHeaderSaveButton(
                    label: "创建会话",
                    canSave: !selectedCwd.isEmpty && engineReady && !creating,
                    saving: creating
                ) {
                    create()
                }
            }
        }
        .presentationBackground(ClaudePalette.canvas)
        .interactiveDismissDisabled(creating)
        .onChange(of: store.defaultEngine(project: selectedProjectID)) { _, _ in
            if followsDefault { selectDefaultEngine() }
        }
        .onChange(of: visibleEngines.map(\.engine)) { _, engines in
            guard !engines.isEmpty, followsDefault || !engines.contains(selectedEngine) else { return }
            selectDefaultEngine()
        }
        .onChange(of: store.models(for: selectedEngine).map(\.fullId)) { _, visible in
            if let modelID, !visible.contains(modelID) {
                self.modelID = nil
                thinking = nil
            }
        }
        .sheet(isPresented: $showsModelPicker) {
            CodeModelSelectionSheet(
                store: store,
                modelID: modelID,
                thinking: thinking,
                allowsDefaultModel: true,
                projectID: selectedProjectID,
                engine: selectedEngine.isEmpty ? nil : selectedEngine,
                onSelectEngine: { newEngine in
                    if !newEngine.isEmpty { selectedEngine = newEngine }
                }
            ) { id, resolvedLevel in
                followsDefault = false
                modelID = id
                thinking = CodeThinkingLevel.optionalFromServer(resolvedLevel)
            }
        }
        .task {
            if selectedCwd.isEmpty {
                if let initialProjectID, !initialProjectID.isEmpty,
                   let matched = projectChoices.first(where: {
                       $0.id == initialProjectID || (initialProjectID == CodeProject.noProjectFilterID && $0.isNoProject)
                   }) {
                    selectedCwd = matched.cwd
                } else {
                    let preferred = initialCwd?.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let preferred, !preferred.isEmpty, projectChoices.contains(where: { $0.cwd == preferred }) {
                        selectedCwd = preferred
                    } else {
                        selectedCwd = projectChoices.first?.cwd ?? ""
                    }
                }
            }
            await store.loadFavoriteModels()
            if selectedEngine.isEmpty { selectDefaultEngine() }
        }
    }

    private var favoritesQuickStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(quickFavorites) { fav in
                    let isSelected = selectedEngine == fav.engine
                        && (modelID == fav.fullId || modelID == fav.modelId)
                    Button {
                        ClaudeHaptics.impact()
                        followsDefault = false
                        selectedEngine = fav.engine
                        modelID = fav.fullId
                        thinking = nil
                    } label: {
                        HStack(spacing: 6) {
                            CodeHarnessIcon(engine: fav.engine, driver: fav.driver, size: 14)
                            Text(fav.displayName)
                                .font(BoardFont.sans(13.5, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize()
                            if isSelected {
                                ClaudeGlyph.check.sized(11)
                                    .foregroundStyle(BoardTheme.accent)
                            }
                        }
                        .foregroundStyle(isSelected ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(
                            isSelected ? ClaudePalette.composerPlusFill : ClaudePalette.surface,
                            in: Capsule()
                        )
                        .overlay {
                            Capsule().strokeBorder(
                                isSelected ? BoardTheme.accent.opacity(0.65) : ClaudePalette.border.opacity(0.75),
                                lineWidth: 0.75
                            )
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(creating)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private var engineReady: Bool {
        visibleEngines.contains { $0.engine == selectedEngine } && !store.allModelsHidden(for: selectedEngine)
    }

    private var engineCard: some View {
        let engines = visibleEngines
        return VStack(spacing: 0) {
            if engines.isEmpty {
                HStack {
                    Text(store.isRefreshing ? "正在读取可用 CLI…" : "暂无可用 CLI")
                        .font(BoardFont.sans(15))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 50)
            } else {
                ForEach(Array(engines.enumerated()), id: \.element.id) { index, eng in
                    Button {
                        guard eng.engine != selectedEngine else { return }
                        ClaudeHaptics.impact()
                        followsDefault = false
                        selectedEngine = eng.engine
                        modelID = nil
                        thinking = nil
                    } label: {
                        HStack(spacing: 12) {
                            CodeHarnessIcon(engine: eng.engine, driver: eng.driver)
                            Text(eng.label)
                                .font(BoardFont.sans(15.5, weight: eng.engine == selectedEngine ? .semibold : .regular))
                                .foregroundStyle(ClaudePalette.ink)
                            Spacer()
                            if eng.engine == selectedEngine {
                                ClaudeGlyph.check.sized(ClaudeGlyph.Size.text)
                                    .foregroundStyle(BoardTheme.accent)
                            }
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 50)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(creating)
                    .accessibilityAddTraits(eng.engine == selectedEngine ? .isSelected : [])
                    if index + 1 < engines.count {
                        ClaudeDivider(leading: 16, trailing: 16)
                    }
                }
            }
        }
        .claudeCard()
    }

    private var projectsCard: some View {
        let choices = projectChoices
        return VStack(spacing: 0) {
            ForEach(Array(choices.enumerated()), id: \.element.id) { index, item in
                let isSelected = selectedCwd == item.cwd
                Button {
                    guard !isSelected else { return }
                    ClaudeHaptics.impact()
                    guard selectedCwd != item.cwd else { return }
                    followsDefault = true
                    selectedCwd = item.cwd
                    selectDefaultEngine()
                } label: {
                    HStack(spacing: 12) {
                        CodeProjectIconView(
                            project: item.project,
                            fallbackName: item.title,
                            size: 18
                        )
                        Text(item.title)
                            .font(BoardFont.sans(15.5, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(ClaudePalette.ink)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if isSelected {
                            ClaudeGlyph.check.sized(ClaudeGlyph.Size.text)
                                .foregroundStyle(BoardTheme.accent)
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 50)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(creating)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                if index + 1 < choices.count {
                    ClaudeDivider(leading: 16, trailing: 16)
                }
            }
        }
        .claudeCard()
    }

    private var modelCard: some View {
        VStack(spacing: 0) {
            Button {
                ClaudeHaptics.impact()
                showsModelPicker = true
            } label: {
                let selectedOption = store.model(modelID, engine: selectedEngine)
                let supported = CodeThinkingLevel.supportedCases(for: selectedOption)
                HStack(spacing: 6) {
                    Text("模型与思考")
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer(minLength: 8)
                    Text(store.allModelsHidden(for: selectedEngine) ? "模型已全部隐藏" : selectedModelDisplayName)
                        .lineLimit(1)
                    if let level = thinking, !supported.isEmpty, supported.contains(level) {
                        Text(level.title).foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    ClaudeGlyph.upDown.sized(13)
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                }
                .font(BoardFont.sans(15))
                .foregroundStyle(ClaudePalette.ink)
                .padding(.horizontal, 16)
                .frame(minHeight: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(creating)
        }
        .claudeCard()
    }

    private func create() {
        guard !selectedCwd.isEmpty, engineReady, !creating else { return }
        creating = true
        requestError = nil
        Task {
            let model = store.model(modelID, engine: selectedEngine)
            if let sid = await store.createSession(
                cwd: selectedCwd, engine: selectedEngine, model: modelID,
                thinkingLevel: thinking?.resolvedForModel(model), title: nil
            ) {
                onCreated(sid)
                dismiss()
            } else {
                creating = false
                requestError = store.sessionError ?? "创建失败"
            }
        }
    }
}

/// T3 风格模型选择器：置顶跨 CLI「收藏模型」快切列表 + 每行行内星标（与 T3 `settings.favorites` 双向同步）+ 底部思考强度档位条。
struct CodeModelSelectionSheet: View {
    @Bindable var store: CodeStore
    let projectID: String?
    let originalModelID: String?
    let requiresImages: Bool
    let allowsDefaultModel: Bool
    let engine: String?
    let onSelectEngine: ((String) -> Void)?
    let onSave: (String?, String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var activeEngine: String?
    @State private var modelID: String?
    @State private var thinking: CodeThinkingLevel?

    init(
        store: CodeStore,
        modelID: String?,
        thinking: CodeThinkingLevel?,
        requiresImages: Bool = false,
        allowsDefaultModel: Bool = false,
        projectID: String? = nil,
        engine: String? = nil,
        onSelectEngine: ((String) -> Void)? = nil,
        onSave: @escaping (String?, String?) -> Void
    ) {
        self.store = store
        self.projectID = projectID
        self.originalModelID = modelID
        self.requiresImages = requiresImages
        self.allowsDefaultModel = allowsDefaultModel
        self.engine = engine
        self.onSelectEngine = onSelectEngine
        self.onSave = onSave
        _activeEngine = State(initialValue: engine)
        _modelID = State(initialValue: modelID)
        _thinking = State(initialValue: thinking)
    }

    private var selectedModel: CodeModelOption? {
        filteredModels.first { $0.fullId == modelID || $0.id == modelID }
    }

    private var levels: [CodeThinkingLevel] { CodeThinkingLevel.supportedCases(for: selectedModel) }

    private var readyEngines: [CodeEngineStatus] {
        store.readyEngines(project: projectID)
    }

    private var visibleFavorites: [CodeFavoriteModel] {
        store.activeFavoriteModels(project: projectID)
    }

    private var filteredModels: [CodeModelOption] {
        guard let activeEngine, readyEngines.contains(where: { $0.engine == activeEngine }) else { return [] }
        let retained = !allowsDefaultModel && activeEngine == engine ? originalModelID : nil
        return store.models(for: activeEngine, retaining: retained).filter { !requiresImages || $0.supportsImages != false }
    }

    private var displayedThinking: CodeThinkingLevel? {
        if let thinking, levels.contains(thinking) { return thinking }
        if let level = CodeThinkingLevel.optionalFromServer(selectedModel?.defaultThinking), levels.contains(level) { return level }
        return levels.first(where: { $0 == .medium })
            ?? levels.first(where: { $0 == .low })
            ?? levels.first
    }

    private var canConfirm: Bool {
        guard readyEngines.contains(where: { $0.engine == activeEngine }) else { return false }
        return selectedModel != nil || (allowsDefaultModel && modelID == nil)
    }

    private func engineLabel(for instanceId: String) -> String {
        if let status = store.hostStatus?.engines.first(where: { $0.engine == instanceId }) {
            return status.label
        }
        return CodeHarnessIconAsset.displayName(engine: instanceId)
    }

    private func isFavoriteSelected(_ favorite: CodeFavoriteModel) -> Bool {
        if let current = activeEngine, !current.isEmpty, current != favorite.engine { return false }
        return modelID == favorite.fullId || modelID == favorite.modelId
    }

    private func isModelSelected(_ model: CodeModelOption) -> Bool {
        modelID == model.fullId || (modelID?.contains("/") == false && modelID == model.id)
    }

    private func selectFavorite(_ favorite: CodeFavoriteModel) {
        ClaudeHaptics.impact()
        activeEngine = favorite.engine
        modelID = favorite.fullId
    }

    private func confirmSelection() {
        if let activeEngine, !activeEngine.isEmpty {
            onSelectEngine?(activeEngine)
        }
        let resolvedModelID: String? = if let selectedModel {
            selectedModel.fullId
        } else if let raw = modelID, !raw.isEmpty {
            raw
        } else {
            nil
        }
        let resolvedThinking = levels.isEmpty ? nil : displayedThinking?.resolvedForModel(selectedModel)
        onSave(resolvedModelID, resolvedThinking)
        dismiss()
    }

    var body: some View {
        let favorites = visibleFavorites
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let syncError = store.favoriteSyncError, !syncError.isEmpty {
                        Text(syncError)
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(ClaudePalette.destructive)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(ClaudePalette.destructive.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .padding(.bottom, 12)
                    }

                    if !favorites.isEmpty {
                        ClaudeSectionHeader(title: "收藏模型", leading: 4, top: 4, bottom: 8)
                        favoritesCard(favorites)
                    }

                    ClaudeSectionHeader(
                        title: readyEngines.count > 1 ? "全部模型" : "模型",
                        leading: 4,
                        top: favorites.isEmpty ? 4 : 20,
                        bottom: 8
                    )

                    if readyEngines.count > 1 {
                        providerSwitcher
                            .padding(.bottom, 10)
                    }

                    modelsCard
                }
                .padding(.horizontal, 20)
                .padding(.top, 6)
                .padding(.bottom, 28)
            }
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !levels.isEmpty {
                    thinkingBar
                }
            }
            .appTitledHeader("模型与思考", leadingLabel: "取消选择模型") {
                AppHeaderSaveButton(label: "确认模型", canSave: canConfirm) {
                    confirmSelection()
                }
            }
        }
        .task {
            store.favoriteSyncError = nil
            await store.loadModels()
        }
        .onChange(of: readyEngines.map(\.engine), initial: true) { _, ids in
            guard let first = ids.first, !ids.contains(activeEngine ?? "") else { return }
            activeEngine = first
            modelID = nil
            thinking = nil
        }
        .onChange(of: selectedModel?.fullId) { _, _ in
            if !levels.isEmpty, let thinking, !levels.contains(thinking) {
                self.thinking = displayedThinking
            }
        }
        .presentationDetents([.medium, .large])
        .presentationContentInteraction(.scrolls)
        .presentationDragIndicator(.visible)
        .presentationBackground(ClaudePalette.canvas)
    }

    private func favoritesCard(_ favorites: [CodeFavoriteModel]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(favorites.enumerated()), id: \.element.id) { index, fav in
                let selected = isFavoriteSelected(fav)
                HStack(spacing: 10) {
                    Button {
                        selectFavorite(fav)
                    } label: {
                        HStack(spacing: 10) {
                            CodeHarnessIcon(engine: fav.engine, driver: fav.driver, size: 16)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(fav.displayName)
                                    .font(BoardFont.sans(15, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(ClaudePalette.ink)
                                    .lineLimit(1)
                                Text(engineLabel(for: fav.engine))
                                    .font(BoardFont.sans(11.5))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            if selected {
                                ClaudeGlyph.check.sized(13)
                                    .foregroundStyle(BoardTheme.accent)
                            }
                        }
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])

                    Button {
                        ClaudeHaptics.impact()
                        store.toggleFavoriteModel(fav)
                    } label: {
                        ClaudeGlyph.starFilled.sized(15)
                            .foregroundStyle(BoardTheme.accent)
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消收藏 \(fav.displayName)")
                }
                .padding(.leading, 14)
                .padding(.trailing, 8)
                if index + 1 < favorites.count {
                    ClaudeDivider(leading: 40, trailing: 14)
                }
            }
        }
        .claudeCard()
    }

    private var providerSwitcher: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(readyEngines) { eng in
                    let selected = activeEngine == eng.engine
                    Button {
                        guard activeEngine != eng.engine else { return }
                        ClaudeHaptics.impact()
                        activeEngine = eng.engine
                        modelID = nil
                        thinking = nil
                    } label: {
                        HStack(spacing: 5) {
                            CodeHarnessIcon(engine: eng.engine, driver: eng.driver, size: 13)
                            Text(eng.label)
                                .font(BoardFont.sans(12.5, weight: selected ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .foregroundStyle(selected ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                        .padding(.horizontal, 11)
                        .frame(height: 32)
                        .background(
                            selected ? ClaudePalette.composerPlusFill : ClaudePalette.surface,
                            in: Capsule()
                        )
                        .overlay {
                            Capsule().strokeBorder(
                                selected ? BoardTheme.accent.opacity(0.65) : ClaudePalette.border.opacity(0.75),
                                lineWidth: 0.75
                            )
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private var modelsCard: some View {
        let models = filteredModels
        return VStack(spacing: 0) {
            if allowsDefaultModel {
                let isDefaultSelected = (modelID?.isEmpty ?? true)
                Button {
                    ClaudeHaptics.impact()
                    modelID = nil
                    thinking = nil
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("默认模型")
                                .font(BoardFont.sans(15, weight: isDefaultSelected ? .semibold : .regular))
                                .foregroundStyle(ClaudePalette.ink)
                            Text("跟随 T3 当前 CLI 的默认设置")
                                .font(BoardFont.sans(12))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                        Spacer(minLength: 8)
                        if isDefaultSelected {
                            ClaudeGlyph.check.sized(13)
                                .foregroundStyle(BoardTheme.accent)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isDefaultSelected ? .isSelected : [])

                if !models.isEmpty {
                    ClaudeDivider(leading: 14, trailing: 14)
                }
            }

            if models.isEmpty {
                HStack {
                    if store.isModelsLoading {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在读取 T3 模型列表…")
                            .font(BoardFont.sans(14.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    } else {
                        Button("重新载入模型") {
                            Task { await store.loadModels() }
                        }
                        .font(BoardFont.sans(14.5, weight: .medium))
                        .foregroundStyle(BoardTheme.accent)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 50)
            } else {
                ForEach(Array(models.enumerated()), id: \.element.fullId) { index, model in
                    let selected = isModelSelected(model)
                    let starred = store.isFavoriteModel(engine: activeEngine, model: model)
                    HStack(spacing: 8) {
                        Button {
                            ClaudeHaptics.impact()
                            if let provider = model.provider, !provider.isEmpty {
                                activeEngine = provider
                            }
                            modelID = model.fullId
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(model.displayName)
                                        .font(BoardFont.sans(15, weight: selected ? .semibold : .regular))
                                        .foregroundStyle(ClaudePalette.ink)
                                        .lineLimit(1)
                                    Text(model.summaryDescription)
                                        .font(BoardFont.sans(11.5))
                                        .foregroundStyle(ClaudePalette.secondaryInk)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 6)
                                if selected {
                                    ClaudeGlyph.check.sized(13)
                                        .foregroundStyle(BoardTheme.accent)
                                }
                            }
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])

                        Button {
                            ClaudeHaptics.impact()
                            store.toggleFavoriteModel(engine: activeEngine, model: model)
                        } label: {
                            (starred ? ClaudeGlyph.starFilled : ClaudeGlyph.star).sized(15)
                                .foregroundStyle(starred ? BoardTheme.accent : ClaudePalette.tertiaryInk)
                                .frame(width: 34, height: 34)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(starred ? "取消收藏 \(model.displayName)" : "收藏 \(model.displayName)")
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 8)

                    if index + 1 < models.count {
                        ClaudeDivider(leading: 14, trailing: 14)
                    }
                }
            }
        }
        .claudeCard()
    }

    private var thinkingBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            ClaudeDivider(leading: 0, trailing: 0)
            HStack(spacing: 10) {
                Text("思考强度")
                    .font(BoardFont.sans(12.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    ForEach(levels) { level in
                        let selected = displayedThinking == level
                        Button {
                            ClaudeHaptics.impact()
                            thinking = level
                        } label: {
                            Text(level.title)
                                .font(BoardFont.sans(13, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                                .padding(.horizontal, 11)
                                .frame(height: 30)
                                .background(
                                    selected ? ClaudePalette.composerPlusFill : ClaudePalette.surface,
                                    in: Capsule()
                                )
                                .overlay {
                                    Capsule().strokeBorder(
                                        selected ? BoardTheme.accent.opacity(0.65) : ClaudePalette.border.opacity(0.75),
                                        lineWidth: 0.75
                                    )
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 2)
            .padding(.bottom, 12)
        }
        .background(ClaudePalette.canvas)
    }
}
