import SwiftUI

/// 新建编程会话弹窗：项目选择 + 复用统一模型与选项选择器（收藏模型横滑 + Thinking + 全部模型）。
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
    @State private var thinking: String? = nil
    @State private var modelID: String?
    @State private var modelOptions: [String: CodeJSONValue] = [:]
    @State private var interactionMode: String? = "default"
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

    private var visibleEngines: [CodeEngineStatus] {
        store.readyEngines(project: selectedProjectID)
    }

    private func selectDefaultEngine() {
        let engines = visibleEngines.map(\.engine)
        let preferred = store.defaultEngine(project: selectedProjectID)
        selectedEngine = [preferred, initialEngine].compactMap { $0 }.first(where: engines.contains) ?? engines.first ?? ""
        let resolvedModel = store.defaultModel(for: selectedEngine, project: selectedProjectID)
        modelID = resolvedModel?.fullId
        thinking = store.defaultThinking(for: selectedEngine, project: selectedProjectID)
            ?? resolvedModel?.defaultThinking
        modelOptions = store.defaultModelOptions(for: selectedEngine, project: selectedProjectID)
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

    private var engineReady: Bool {
        visibleEngines.contains { $0.engine == selectedEngine } && !store.allModelsHidden(for: selectedEngine)
    }

    private var engineBinding: Binding<String?> {
        Binding(
            get: { selectedEngine.isEmpty ? nil : selectedEngine },
            set: { newValue in
                if let newValue, !newValue.isEmpty {
                    followsDefault = false
                    selectedEngine = newValue
                }
            }
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    CodeModelPickerContent(
                        store: store,
                        projectID: selectedProjectID,
                        originalModelID: nil,
                        originalEngine: nil,
                        requiresImages: false,
                        allowsDefaultModel: false,
                        availableRuntimeModes: [],
                        availableInteractionModes: ["default", "plan"],
                        isDisabled: creating,
                        activeEngine: engineBinding,
                        modelID: $modelID,
                        thinking: $thinking,
                        modelOptions: $modelOptions,
                        selectedRuntimeMode: .constant(nil),
                        selectedInteractionMode: $interactionMode,
                        onUserModifiedSelection: { followsDefault = false },
                        topAccessory: {
                            ClaudeSectionHeader(title: "项目", leading: 4, top: 20, bottom: 8)
                            projectsCard
                        }
                    )

                    if let requestError {
                        Text(requestError)
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(ClaudePalette.destructive)
                            .padding(.top, 12)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .background(ClaudePalette.groupedBackground.ignoresSafeArea())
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
        .presentationBackground(ClaudePalette.groupedBackground)
        .interactiveDismissDisabled(creating)
        .onChange(of: store.defaultEngine(project: selectedProjectID)) { _, _ in
            if followsDefault { selectDefaultEngine() }
        }
        .onChange(of: visibleEngines.map(\.engine)) { _, engines in
            guard !engines.isEmpty, followsDefault || !engines.contains(selectedEngine) else { return }
            selectDefaultEngine()
        }
        .onChange(of: store.models(for: selectedEngine).map(\.fullId)) { _, visible in
            if followsDefault || modelID == nil || (modelID != nil && !visible.contains(modelID!)) {
                let resolved = store.defaultModel(for: selectedEngine, project: selectedProjectID)
                self.modelID = resolved?.fullId
                self.thinking = store.defaultThinking(for: selectedEngine, project: selectedProjectID)
                    ?? resolved?.defaultThinking
                self.modelOptions = store.defaultModelOptions(for: selectedEngine, project: selectedProjectID)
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
            store.favoriteSyncError = nil
            await store.loadModels()
            await store.loadFavoriteModels()
            if selectedEngine.isEmpty || followsDefault || modelID == nil {
                selectDefaultEngine()
            }
        }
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

    private func create() {
        guard !selectedCwd.isEmpty, engineReady, !creating else { return }
        creating = true
        requestError = nil
        Task {
            let model = store.model(modelID, engine: selectedEngine)
            let choices = model?.reasoningChoices ?? []
            let resolvedThinking = choices.isEmpty ? nil : (model?.resolvedReasoningOptionID(thinking) ?? thinking)
            let extraOptions = modelOptions.isEmpty ? nil : modelOptions
            let resolvedInteraction = interactionMode == "plan" ? "plan" : nil
            if let sid = await store.createSession(
                cwd: selectedCwd, engine: selectedEngine, model: modelID,
                thinkingLevel: resolvedThinking, title: nil,
                modelOptions: extraOptions, interactionMode: resolvedInteraction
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

/// 对话内模型与思考弹窗：直接复用 `CodeModelPickerContent`（收藏模型横滑 + 选项 + 全部模型），无固定底栏和搜索框。
struct CodeModelSelectionSheet: View {
    @Bindable var store: CodeStore
    let projectID: String?
    let originalModelID: String?
    let requiresImages: Bool
    let allowsDefaultModel: Bool
    let engine: String?
    let originalRuntimeMode: String?
    let availableRuntimeModes: [String]
    let originalInteractionMode: String?
    let availableInteractionModes: [String]
    let originalModelOptions: [String: CodeJSONValue]
    let onSelectEngine: ((String) -> Void)?
    let onSelectRuntimeMode: ((String) -> Void)?
    let onSelectInteractionMode: ((String) -> Void)?
    let onSave: (String?, String?, [String: CodeJSONValue]?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var activeEngine: String?
    @State private var modelID: String?
    @State private var thinking: String?
    @State private var modelOptions: [String: CodeJSONValue]
    @State private var selectedRuntimeMode: String?
    @State private var selectedInteractionMode: String?

    init(
        store: CodeStore,
        modelID: String?,
        thinking: String?,
        modelOptions: [String: CodeJSONValue] = [:],
        requiresImages: Bool = false,
        allowsDefaultModel: Bool = false,
        projectID: String? = nil,
        engine: String? = nil,
        runtimeMode: String? = nil,
        availableRuntimeModes: [String] = [],
        interactionMode: String? = nil,
        availableInteractionModes: [String] = [],
        onSelectEngine: ((String) -> Void)? = nil,
        onSelectRuntimeMode: ((String) -> Void)? = nil,
        onSelectInteractionMode: ((String) -> Void)? = nil,
        onSave: @escaping (String?, String?, [String: CodeJSONValue]?) -> Void
    ) {
        self.store = store
        self.projectID = projectID
        self.originalModelID = modelID
        self.requiresImages = requiresImages
        self.allowsDefaultModel = allowsDefaultModel
        self.engine = engine
        self.originalRuntimeMode = runtimeMode
        self.availableRuntimeModes = availableRuntimeModes
        self.originalInteractionMode = interactionMode
        self.availableInteractionModes = availableInteractionModes
        self.originalModelOptions = modelOptions
        self.onSelectEngine = onSelectEngine
        self.onSelectRuntimeMode = onSelectRuntimeMode
        self.onSelectInteractionMode = onSelectInteractionMode
        self.onSave = onSave
        _activeEngine = State(initialValue: engine)
        _modelID = State(initialValue: modelID)
        _thinking = State(initialValue: thinking)
        _modelOptions = State(initialValue: modelOptions)
        _selectedRuntimeMode = State(initialValue: runtimeMode)
        _selectedInteractionMode = State(initialValue: interactionMode)
    }

    private var readyEngines: [CodeEngineStatus] {
        store.readyEngines(project: projectID)
    }

    private var selectedModel: CodeModelOption? {
        guard let activeEngine, readyEngines.contains(where: { $0.engine == activeEngine }) else { return nil }
        let retained = !allowsDefaultModel && activeEngine == engine ? originalModelID : nil
        let all = store.models(for: activeEngine, retaining: retained).filter { !requiresImages || $0.supportsImages != false }
        guard let modelID else { return nil }
        return all.first { $0.matchesModelID(modelID) }
    }

    private var reasoningChoices: [CodeModelOptionChoice] {
        selectedModel?.reasoningChoices ?? []
    }

    private var displayedThinkingID: String? {
        if let resolved = selectedModel?.resolvedReasoningOptionID(thinking) { return resolved }
        if let resolved = selectedModel?.resolvedReasoningOptionID(selectedModel?.defaultThinking) { return resolved }
        if let def = reasoningChoices.first(where: { $0.isDefault == true }) { return def.id }
        return reasoningChoices.first(where: { $0.id == "medium" })?.id
            ?? reasoningChoices.first(where: { $0.id == "low" })?.id
            ?? reasoningChoices.first?.id
    }

    private var canConfirm: Bool {
        guard readyEngines.contains(where: { $0.engine == activeEngine }) else { return false }
        return selectedModel != nil || (allowsDefaultModel && modelID == nil)
    }

    private func confirmSelection() {
        if let activeEngine, !activeEngine.isEmpty {
            onSelectEngine?(activeEngine)
        }
        if let mode = selectedRuntimeMode, mode != originalRuntimeMode {
            onSelectRuntimeMode?(mode)
        }
        if let mode = selectedInteractionMode, mode != originalInteractionMode {
            onSelectInteractionMode?(mode)
        }
        let resolvedModelID: String? = if let selectedModel {
            selectedModel.fullId
        } else if let raw = modelID, !raw.isEmpty {
            raw
        } else {
            nil
        }
        let resolvedThinking = reasoningChoices.isEmpty ? nil : displayedThinkingID
        let validOptionIDs = Set((selectedModel?.extraOptionDescriptors ?? []).map(\.id))
        let filteredOptions = modelOptions.filter { validOptionIDs.contains($0.key) }
        let optionsToSend: [String: CodeJSONValue]? = (filteredOptions != originalModelOptions || resolvedModelID != originalModelID)
            ? (filteredOptions.isEmpty ? nil : filteredOptions)
            : nil
        onSave(resolvedModelID, resolvedThinking, optionsToSend)
        dismiss()
    }

    static func runtimeModeLabel(_ mode: String) -> String {
        switch mode {
        case "approval-required": return "每步都问我"
        case "auto-accept-edits": return "改文件不用问"
        case "auto": return "自动处理"
        case "full-access": return "完全访问"
        default: return mode
        }
    }

    static func interactionModeLabel(_ mode: String) -> String {
        switch mode {
        case "default": return "默认"
        case "plan": return "规划 (Plan)"
        default: return mode
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                CodeModelPickerContent(
                    store: store,
                    projectID: projectID,
                    originalModelID: originalModelID,
                    originalEngine: engine,
                    requiresImages: requiresImages,
                    allowsDefaultModel: allowsDefaultModel,
                    availableRuntimeModes: availableRuntimeModes,
                    availableInteractionModes: availableInteractionModes,
                    isDisabled: false,
                    activeEngine: $activeEngine,
                    modelID: $modelID,
                    thinking: $thinking,
                    modelOptions: $modelOptions,
                    selectedRuntimeMode: $selectedRuntimeMode,
                    selectedInteractionMode: $selectedInteractionMode
                )
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .background(ClaudePalette.groupedBackground.ignoresSafeArea())
            .appTitledHeader("模型与思考", leadingLabel: "取消选择模型") {
                AppHeaderSaveButton(label: "确认模型", canSave: canConfirm) {
                    confirmSelection()
                }
            }
        }
        .task {
            store.favoriteSyncError = nil
            await store.loadModels()
            await store.loadFavoriteModels()
        }
        .onChange(of: readyEngines.map(\.engine), initial: true) { _, ids in
            guard let first = ids.first, !ids.contains(activeEngine ?? "") else { return }
            activeEngine = first
            modelID = nil
            thinking = nil
            modelOptions = [:]
        }
        .onChange(of: selectedModel?.fullId) { _, _ in
            if !reasoningChoices.isEmpty, selectedModel?.resolvedReasoningOptionID(thinking) == nil {
                self.thinking = displayedThinkingID
            }
            let validIDs = Set((selectedModel?.extraOptionDescriptors ?? []).map(\.id))
            modelOptions = modelOptions.filter { validIDs.contains($0.key) }
        }
        .presentationDetents([.medium, .large])
        .presentationCornerRadius(ClaudeRadius.sheet)
        .presentationContentInteraction(.scrolls)
        .presentationDragIndicator(.visible)
        .presentationBackground(ClaudePalette.groupedBackground)
    }
}

/// 统一可复用的模型与选项选择器内容：
/// 1. 顶部横滑「收藏模型」快切胶囊；
/// 2. 可选插入区块（如新建会话的「项目」列表）；
/// 3. 「选项」（Thinking + 运行环境）；
/// 4. 「全部模型」（CLI 横滑切换 + 模型列表卡片，支持行内星标同步到 T3）。
struct CodeModelPickerContent<TopAccessory: View>: View {
    @Bindable var store: CodeStore
    let projectID: String?
    let originalModelID: String?
    let originalEngine: String?
    let requiresImages: Bool
    let allowsDefaultModel: Bool
    let availableRuntimeModes: [String]
    let availableInteractionModes: [String]
    let isDisabled: Bool
    @Binding var activeEngine: String?
    @Binding var modelID: String?
    @Binding var thinking: String?
    @Binding var modelOptions: [String: CodeJSONValue]
    @Binding var selectedRuntimeMode: String?
    @Binding var selectedInteractionMode: String?
    var onUserModifiedSelection: (() -> Void)? = nil
    @ViewBuilder var topAccessory: () -> TopAccessory

    init(
        store: CodeStore,
        projectID: String?,
        originalModelID: String?,
        originalEngine: String?,
        requiresImages: Bool,
        allowsDefaultModel: Bool,
        availableRuntimeModes: [String],
        availableInteractionModes: [String] = [],
        isDisabled: Bool,
        activeEngine: Binding<String?>,
        modelID: Binding<String?>,
        thinking: Binding<String?>,
        modelOptions: Binding<[String: CodeJSONValue]> = .constant([:]),
        selectedRuntimeMode: Binding<String?>,
        selectedInteractionMode: Binding<String?> = .constant(nil),
        onUserModifiedSelection: (() -> Void)? = nil,
        @ViewBuilder topAccessory: @escaping () -> TopAccessory
    ) {
        self.store = store
        self.projectID = projectID
        self.originalModelID = originalModelID
        self.originalEngine = originalEngine
        self.requiresImages = requiresImages
        self.allowsDefaultModel = allowsDefaultModel
        self.availableRuntimeModes = availableRuntimeModes
        self.availableInteractionModes = availableInteractionModes
        self.isDisabled = isDisabled
        self._activeEngine = activeEngine
        self._modelID = modelID
        self._thinking = thinking
        self._modelOptions = modelOptions
        self._selectedRuntimeMode = selectedRuntimeMode
        self._selectedInteractionMode = selectedInteractionMode
        self.onUserModifiedSelection = onUserModifiedSelection
        self.topAccessory = topAccessory
    }

    private var readyEngines: [CodeEngineStatus] {
        store.readyEngines(project: projectID)
    }

    private var favorites: [CodeFavoriteModel] {
        store.activeFavoriteModels(project: projectID)
    }

    private var visibleModels: [CodeModelOption] {
        guard let activeEngine, readyEngines.contains(where: { $0.engine == activeEngine }) else { return [] }
        let retained = !allowsDefaultModel && activeEngine == originalEngine ? originalModelID : nil
        let filtered = store.models(for: activeEngine, retaining: retained).filter { !requiresImages || $0.supportsImages != false }
        var starred: [CodeModelOption] = []
        var others: [CodeModelOption] = []
        for model in filtered {
            if store.isFavoriteModel(engine: activeEngine, model: model) {
                starred.append(model)
            } else {
                others.append(model)
            }
        }
        return starred + others
    }

    private var selectedModel: CodeModelOption? {
        guard let modelID else { return nil }
        return visibleModels.first { $0.matchesModelID(modelID) }
    }

    private var reasoningChoices: [CodeModelOptionChoice] {
        selectedModel?.reasoningChoices ?? []
    }

    private var extraDescriptors: [CodeModelOptionDescriptor] {
        selectedModel?.extraOptionDescriptors ?? []
    }

    private var hasAnyOptions: Bool {
        !reasoningChoices.isEmpty || !extraDescriptors.isEmpty || !availableRuntimeModes.isEmpty || !availableInteractionModes.isEmpty
    }

    private var displayedThinkingID: String? {
        if let resolved = selectedModel?.resolvedReasoningOptionID(thinking) { return resolved }
        if let resolved = selectedModel?.resolvedReasoningOptionID(selectedModel?.defaultThinking) { return resolved }
        if let def = reasoningChoices.first(where: { $0.isDefault == true }) { return def.id }
        return reasoningChoices.first(where: { $0.id == "medium" })?.id
            ?? reasoningChoices.first(where: { $0.id == "low" })?.id
            ?? reasoningChoices.first?.id
    }

    private var displayedThinkingLabel: String {
        if let id = displayedThinkingID,
           let choice = reasoningChoices.first(where: { $0.id == id }) {
            return CodeThinkingDisplay.label(id: choice.id, serverLabel: choice.label)
        }
        if let raw = thinking, !raw.isEmpty {
            return CodeThinkingDisplay.label(id: raw)
        }
        return "默认"
    }

    private static func descriptorTitle(_ descriptor: CodeModelOptionDescriptor) -> String {
        switch descriptor.id.lowercased() {
        case "servicetier": return "服务层级"
        case "cyberaccessprogram": return "安全访问"
        case "contextwindow": return "上下文窗口"
        case "ultracode": return "Ultracode"
        default: return descriptor.label
        }
    }

    private static func optionChoiceLabel(_ choice: CodeModelOptionChoice) -> String {
        switch choice.id.lowercased() {
        case "default", "standard": return choice.label == "Standard" ? "标准" : choice.label
        default: return choice.label
        }
    }

    private func isFavoriteSelected(_ favorite: CodeFavoriteModel) -> Bool {
        if let current = activeEngine, !current.isEmpty, current != favorite.engine { return false }
        return modelID == favorite.fullId || modelID == favorite.modelId
    }

    private func isModelSelected(_ model: CodeModelOption) -> Bool {
        modelID == model.fullId || (modelID?.contains("/") == false && modelID == model.id)
    }

    var body: some View {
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
                favoritesQuickStrip
            }

            topAccessory()

            if hasAnyOptions {
                ClaudeSectionHeader(title: "选项", leading: 4, top: favorites.isEmpty && TopAccessory.self == EmptyView.self ? 4 : 20, bottom: 8)
                optionsCard
            }

            ClaudeSectionHeader(
                title: readyEngines.count > 1 ? "全部模型" : "模型",
                leading: 4,
                top: (favorites.isEmpty && TopAccessory.self == EmptyView.self && !hasAnyOptions) ? 4 : 20,
                bottom: 8
            )

            if readyEngines.count > 1 {
                providerSwitcher
                    .padding(.bottom, 10)
            }

            modelsCard
        }
    }

    private var favoritesQuickStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(favorites) { fav in
                    let isSelected = isFavoriteSelected(fav)
                    Button {
                        ClaudeHaptics.impact()
                        onUserModifiedSelection?()
                        activeEngine = fav.engine
                        modelID = fav.fullId
                        thinking = nil
                        modelOptions = [:]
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
                    .disabled(isDisabled)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private var optionsCard: some View {
        let hasThinking = !reasoningChoices.isEmpty
        let extras = extraDescriptors
        let hasRuntimeMode = !availableRuntimeModes.isEmpty
        let hasInteractionMode = !availableInteractionModes.isEmpty
        return VStack(spacing: 0) {
            if hasThinking {
                HStack(spacing: 10) {
                    Text("Thinking")
                        .font(BoardFont.sans(15))
                        .foregroundStyle(ClaudePalette.ink)
                    Spacer(minLength: 8)
                    Menu {
                        ForEach(reasoningChoices) { choice in
                            let label = CodeThinkingDisplay.label(id: choice.id, serverLabel: choice.label)
                            Button {
                                ClaudeHaptics.impact()
                                thinking = choice.id
                            } label: {
                                if displayedThinkingID == choice.id {
                                    Label(label, image: "ClaudeIconCheck")
                                } else {
                                    Text(label)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(displayedThinkingLabel)
                                .font(BoardFont.sans(14.5, weight: .medium))
                            ClaudeGlyph.upDown.sized(ClaudeGlyph.Size.inline)
                        }
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .contentShape(Rectangle())
                    }
                    .disabled(isDisabled)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }

            ForEach(Array(extras.enumerated()), id: \.element.id) { index, descriptor in
                if hasThinking || index > 0 {
                    ClaudeDivider(leading: 14, trailing: 14)
                }
                extraOptionRow(descriptor)
            }

            if (hasThinking || !extras.isEmpty) && hasRuntimeMode {
                ClaudeDivider(leading: 14, trailing: 14)
            }

            if hasRuntimeMode {
                let activeMode = selectedRuntimeMode ?? availableRuntimeModes.first ?? ""
                HStack(spacing: 10) {
                    Text("运行环境")
                        .font(BoardFont.sans(15))
                        .foregroundStyle(ClaudePalette.ink)
                    Spacer(minLength: 8)
                    Menu {
                        ForEach(availableRuntimeModes, id: \.self) { mode in
                            Button {
                                ClaudeHaptics.impact()
                                selectedRuntimeMode = mode
                            } label: {
                                if activeMode == mode {
                                    Label(CodeModelSelectionSheet.runtimeModeLabel(mode), image: "ClaudeIconCheck")
                                } else {
                                    Text(CodeModelSelectionSheet.runtimeModeLabel(mode))
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(CodeModelSelectionSheet.runtimeModeLabel(activeMode))
                                .font(BoardFont.sans(14.5, weight: .medium))
                            ClaudeGlyph.upDown.sized(ClaudeGlyph.Size.inline)
                        }
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .contentShape(Rectangle())
                    }
                    .disabled(isDisabled)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }

            if (hasThinking || !extras.isEmpty || hasRuntimeMode) && hasInteractionMode {
                ClaudeDivider(leading: 14, trailing: 14)
            }

            if hasInteractionMode {
                let activeInteraction = selectedInteractionMode ?? availableInteractionModes.first ?? "default"
                HStack(spacing: 10) {
                    Text("交互模式")
                        .font(BoardFont.sans(15))
                        .foregroundStyle(ClaudePalette.ink)
                    Spacer(minLength: 8)
                    Menu {
                        ForEach(availableInteractionModes, id: \.self) { mode in
                            Button {
                                ClaudeHaptics.impact()
                                selectedInteractionMode = mode
                            } label: {
                                if activeInteraction == mode {
                                    Label(CodeModelSelectionSheet.interactionModeLabel(mode), image: "ClaudeIconCheck")
                                } else {
                                    Text(CodeModelSelectionSheet.interactionModeLabel(mode))
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(CodeModelSelectionSheet.interactionModeLabel(activeInteraction))
                                .font(BoardFont.sans(14.5, weight: .medium))
                            ClaudeGlyph.upDown.sized(ClaudeGlyph.Size.inline)
                        }
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .contentShape(Rectangle())
                    }
                    .disabled(isDisabled)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
        }
        .claudeCard()
    }

    @ViewBuilder
    private func extraOptionRow(_ descriptor: CodeModelOptionDescriptor) -> some View {
        if descriptor.type == "boolean" {
            let binding = Binding<Bool>(
                get: { modelOptions[descriptor.id]?.boolValue ?? descriptor.currentValue?.boolValue ?? false },
                set: { newValue in
                    ClaudeHaptics.impact()
                    onUserModifiedSelection?()
                    modelOptions[descriptor.id] = .bool(newValue)
                }
            )
            HStack(spacing: 10) {
                Text(Self.descriptorTitle(descriptor))
                    .font(BoardFont.sans(15))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer(minLength: 8)
                Toggle("", isOn: binding)
                    .labelsHidden()
                    .tint(BoardTheme.accent)
                    .disabled(isDisabled)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        } else if let choices = descriptor.options, !choices.isEmpty {
            let currentID = modelOptions[descriptor.id]?.stringValue
                ?? descriptor.currentValue?.stringValue
                ?? choices.first(where: { $0.isDefault == true })?.id
                ?? choices.first?.id
                ?? ""
            let currentChoice = choices.first(where: { $0.id == currentID })
            HStack(spacing: 10) {
                Text(Self.descriptorTitle(descriptor))
                    .font(BoardFont.sans(15))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer(minLength: 8)
                Menu {
                    ForEach(choices) { choice in
                        let label = Self.optionChoiceLabel(choice)
                        Button {
                            ClaudeHaptics.impact()
                            onUserModifiedSelection?()
                            modelOptions[descriptor.id] = .string(choice.id)
                        } label: {
                            if currentID == choice.id {
                                Label(label, image: "ClaudeIconCheck")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(currentChoice.map(Self.optionChoiceLabel) ?? currentID)
                            .font(BoardFont.sans(14.5, weight: .medium))
                        ClaudeGlyph.upDown.sized(ClaudeGlyph.Size.inline)
                    }
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .contentShape(Rectangle())
                }
                .disabled(isDisabled)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
    }

    private var providerSwitcher: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(readyEngines) { eng in
                    let selected = activeEngine == eng.engine
                    Button {
                        guard activeEngine != eng.engine else { return }
                        ClaudeHaptics.impact()
                        onUserModifiedSelection?()
                        activeEngine = eng.engine
                        if allowsDefaultModel {
                            modelID = nil
                            thinking = nil
                            modelOptions = [:]
                        } else {
                            let resolved = store.defaultModel(for: eng.engine, project: projectID)
                            modelID = resolved?.fullId
                            thinking = store.defaultThinking(for: eng.engine, project: projectID)
                                ?? resolved?.defaultThinking
                            modelOptions = store.defaultModelOptions(for: eng.engine, project: projectID)
                        }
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
                    .disabled(isDisabled)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private var modelsCard: some View {
        let models = visibleModels
        return VStack(spacing: 0) {
            if allowsDefaultModel {
                let isDefaultSelected = (modelID?.isEmpty ?? true)
                Button {
                    ClaudeHaptics.impact()
                    onUserModifiedSelection?()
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
                .disabled(isDisabled)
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
                            onUserModifiedSelection?()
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
                        .disabled(isDisabled)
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
                        .disabled(isDisabled)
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
}

extension CodeModelPickerContent where TopAccessory == EmptyView {
    init(
        store: CodeStore,
        projectID: String?,
        originalModelID: String?,
        originalEngine: String?,
        requiresImages: Bool,
        allowsDefaultModel: Bool,
        availableRuntimeModes: [String],
        availableInteractionModes: [String] = [],
        isDisabled: Bool,
        activeEngine: Binding<String?>,
        modelID: Binding<String?>,
        thinking: Binding<String?>,
        modelOptions: Binding<[String: CodeJSONValue]> = .constant([:]),
        selectedRuntimeMode: Binding<String?>,
        selectedInteractionMode: Binding<String?> = .constant(nil),
        onUserModifiedSelection: (() -> Void)? = nil
    ) {
        self.init(
            store: store,
            projectID: projectID,
            originalModelID: originalModelID,
            originalEngine: originalEngine,
            requiresImages: requiresImages,
            allowsDefaultModel: allowsDefaultModel,
            availableRuntimeModes: availableRuntimeModes,
            availableInteractionModes: availableInteractionModes,
            isDisabled: isDisabled,
            activeEngine: activeEngine,
            modelID: modelID,
            thinking: thinking,
            modelOptions: modelOptions,
            selectedRuntimeMode: selectedRuntimeMode,
            selectedInteractionMode: selectedInteractionMode,
            onUserModifiedSelection: onUserModifiedSelection,
            topAccessory: { EmptyView() }
        )
    }
}
