import SwiftUI

struct CodeNewSessionSheet: View {
    @Bindable var store: CodeStore
    var initialEngine: String? = nil
    var initialCwd: String? = nil
    let onCreated: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedCwd = ""
    @State private var selectedEngine = ""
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

    /// 隐藏未使用或未就绪的 CLI：有历史会话时仅保留用过的就绪 CLI，否则显示所有就绪 CLI。
    private var visibleEngines: [CodeEngineStatus] {
        let ready = store.hostStatus?.engines.filter(\.ready) ?? []
        guard !ready.isEmpty else { return [] }
        var used = Set(store.sessions.map(\.engine))
        if let initialEngine, !initialEngine.isEmpty { used.insert(initialEngine) }
        guard !used.isEmpty else { return ready }
        let filtered = ready.filter { used.contains($0.engine) }
        return filtered.isEmpty ? ready : filtered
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

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ClaudeSectionHeader(title: "CLI", leading: 4, top: 6, bottom: 8)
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
        .sheet(isPresented: $showsModelPicker) {
            CodeModelSelectionSheet(
                store: store,
                modelID: modelID,
                thinking: thinking,
                allowsDefaultModel: true,
                engine: selectedEngine.isEmpty ? nil : selectedEngine,
                onSelectEngine: { newEngine in
                    if !newEngine.isEmpty { selectedEngine = newEngine }
                }
            ) { id, resolvedLevel in
                modelID = id
                thinking = CodeThinkingLevel.optionalFromServer(resolvedLevel)
            }
        }
        .task {
            let engines = visibleEngines
            if let initialEngine, engines.contains(where: { $0.engine == initialEngine }) {
                selectedEngine = initialEngine
            } else if let first = engines.first {
                selectedEngine = first.engine
            }
            if selectedCwd.isEmpty {
                let preferred = initialCwd?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let preferred, !preferred.isEmpty, projectChoices.contains(where: { $0.cwd == preferred }) {
                    selectedCwd = preferred
                } else {
                    selectedCwd = projectChoices.first?.cwd ?? ""
                }
            }
        }
    }

    private var engineReady: Bool {
        store.hostStatus?.engines.contains { $0.engine == selectedEngine && $0.ready } ?? false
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
                    selectedCwd = item.cwd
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
                let selectedOption = store.availableModels.first {
                    $0.fullId == modelID || (modelID?.contains("/") == false && $0.id == modelID)
                }
                let supported = CodeThinkingLevel.supportedCases(for: selectedOption)
                HStack(spacing: 6) {
                    Text("模型与思考")
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer(minLength: 8)
                    Text(selectedOption?.displayName ?? "默认模型")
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
            let model = store.availableModels.first {
                $0.fullId == modelID || (modelID?.contains("/") == false && $0.id == modelID)
            }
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


struct CodeModelSelectionSheet: View {
    @Bindable var store: CodeStore
    let requiresImages: Bool
    let allowsDefaultModel: Bool
    let engine: String?
    let onSelectEngine: ((String) -> Void)?
    let onSave: (String?, String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var activeEngine: String?
    @State private var modelID: String?
    @State private var pendingScrollTarget: String?
    @State private var modelWheelReady = false
    @State private var thinkingWheelReady = false
    @State private var thinking: CodeThinkingLevel?

    init(
        store: CodeStore,
        modelID: String?,
        thinking: CodeThinkingLevel?,
        requiresImages: Bool = false,
        allowsDefaultModel: Bool = false,
        engine: String? = nil,
        onSelectEngine: ((String) -> Void)? = nil,
        onSave: @escaping (String?, String?) -> Void
    ) {
        self.store = store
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
        store.availableModels.first {
            $0.fullId == modelID || (modelID?.contains("/") == false && $0.id == modelID)
        }
    }

    private var levels: [CodeThinkingLevel] { CodeThinkingLevel.supportedCases(for: selectedModel) }

    private var visibleFavorites: [CodeFavoriteModel] {
        let all = store.favoriteModels
        guard let current = activeEngine, !current.isEmpty else { return all }
        let same = all.filter { $0.engine == current }
        let others = all.filter { $0.engine != current }
        return same + others
    }

    private struct Choice: Identifiable {
        let id: String
        let model: CodeModelOption?
        var title: String { model?.displayName ?? "默认模型" }
    }

    private var choices: [Choice] {
        let models = store.availableModels.filter { !requiresImages || $0.supportsImages != false }
        return (allowsDefaultModel ? [Choice(id: "", model: nil)] : [])
            + models.map { Choice(id: $0.fullId, model: $0) }
    }

    private let rowHeight: CGFloat = 46
    private let thinkingColumnWidth: CGFloat = 104

    private func isFavoriteSelected(_ favorite: CodeFavoriteModel) -> Bool {
        if let current = activeEngine, !current.isEmpty, current != favorite.engine { return false }
        return modelID == favorite.fullId || modelID == favorite.modelId
    }

    private func selectFavorite(_ favorite: CodeFavoriteModel) {
        ClaudeHaptics.impact()
        if favorite.engine != activeEngine {
            activeEngine = favorite.engine
            modelID = favorite.fullId
            pendingScrollTarget = favorite.fullId
            Task { await store.loadModels(engine: favorite.engine) }
        } else {
            modelID = favorite.fullId
            pendingScrollTarget = favorite.fullId
        }
    }

    var body: some View {
        let favorites = visibleFavorites
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                if !favorites.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("收藏")
                            .font(BoardFont.sans(12, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .padding(.leading, 14)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(favorites) { fav in
                                    let selected = isFavoriteSelected(fav)
                                    Button {
                                        selectFavorite(fav)
                                    } label: {
                                        HStack(spacing: 5) {
                                            CodeHarnessIcon(engine: fav.engine, driver: fav.driver, size: 13)
                                            Text(fav.displayName)
                                                .font(BoardFont.sans(12.5, weight: selected ? .semibold : .medium))
                                                .lineLimit(1)
                                                .fixedSize()
                                        }
                                        .foregroundStyle(selected ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                                        .padding(.horizontal, 10)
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
                }

                HStack(spacing: 0) {
                    Text("模型")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 14)
                    Text("思考强度")
                        .frame(width: thinkingColumnWidth, alignment: .center)
                }
                .font(BoardFont.sans(12, weight: .medium))
                .foregroundStyle(ClaudePalette.secondaryInk)

                ZStack {
                    Capsule(style: .continuous)
                        .fill(ClaudePalette.composerPlusFill)
                        .frame(height: rowHeight)
                        .overlay {
                            HStack(spacing: 0) {
                                Spacer(minLength: 0)
                                Rectangle()
                                    .fill(ClaudePalette.separator)
                                    .frame(width: 0.5, height: 22)
                                Color.clear.frame(width: thinkingColumnWidth)
                            }
                        }

                    HStack(spacing: 0) {
                        modelWheel
                            .frame(maxWidth: .infinity)
                        thinkingWheel
                            .frame(width: thinkingColumnWidth)
                    }
                    .frame(height: rowHeight * 3)
                }
                .frame(height: rowHeight * 3)

                HStack(alignment: .center, spacing: 10) {
                    Text(selectedModel?.summaryDescription ?? "使用 T3 当前的默认模型")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    if let currentModel = selectedModel {
                        let starred = store.isFavoriteModel(engine: activeEngine, modelID: currentModel.fullId)
                        Button {
                            ClaudeHaptics.impact()
                            store.toggleFavoriteModel(engine: activeEngine, model: currentModel)
                        } label: {
                            HStack(spacing: 4) {
                                (starred ? ClaudeGlyph.starFilled : ClaudeGlyph.star).sized(13)
                                Text(starred ? "已收藏" : "收藏")
                                    .font(BoardFont.sans(12.5, weight: .medium))
                            }
                            .foregroundStyle(starred ? BoardTheme.accent : ClaudePalette.secondaryInk)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(
                                (starred ? BoardTheme.accent.opacity(0.12) : ClaudePalette.composerPlusFill),
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(starred ? "取消收藏此模型" : "收藏此模型")
                    }
                }
                .padding(.horizontal, 14)
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .appTitledHeader("模型与思考", leadingLabel: "取消选择模型") {
                AppHeaderSaveButton(label: "确认模型", canSave: !choices.isEmpty) {
                    if let activeEngine, !activeEngine.isEmpty {
                        onSelectEngine?(activeEngine)
                    }
                    let resolved = levels.isEmpty ? nil : displayedThinking?.resolvedForModel(selectedModel)
                    onSave(selectedModel?.fullId, resolved)
                    dismiss()
                }
            }
        }
        .task { await store.loadModels(engine: activeEngine) }
        .presentationDetents([.height(favorites.isEmpty ? 320 : 386)])
        .presentationContentInteraction(.scrolls)
        .presentationDragIndicator(.hidden)
        .presentationBackground(ClaudePalette.canvas)
    }

    @ViewBuilder
    private var modelWheel: some View {
        if choices.isEmpty {
            Button(store.isModelsLoading ? "正在载入模型…" : "重新载入模型") {
                Task { await store.loadModels(force: true, engine: activeEngine) }
            }
            .font(BoardFont.sans(15, weight: .medium))
            .foregroundStyle(BoardTheme.accent)
            .disabled(store.isModelsLoading)
            .frame(height: rowHeight * 3)
            .frame(maxWidth: .infinity)
        } else if choices.count == 1, let only = choices.first {
            modelWheelRow(only) {}
                .frame(height: rowHeight * 3)
                .onAppear { alignSelection() }
        } else {
            ScrollViewReader { proxy in
                let rows = choices
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { choice in
                            modelWheelRow(choice) {
                                guard modelID != choice.id else { return }
                                ClaudeHaptics.impact()
                                modelID = choice.id
                                withAnimation(.snappy(duration: 0.25)) {
                                    proxy.scrollTo(choice.id, anchor: .center)
                                }
                            }
                        }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.vertical, rowHeight, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .scrollIndicators(.hidden)
                .frame(height: rowHeight * 3)
                .mask { wheelMask }
                .onScrollGeometryChange(for: Int.self) { geometry in
                    Int(((geometry.contentOffset.y + geometry.contentInsets.top) / rowHeight).rounded())
                } action: { _, index in
                    if modelWheelReady, rows.indices.contains(index), modelID != rows[index].id {
                        ClaudeHaptics.impact()
                        modelID = rows[index].id
                    }
                }
                .onChange(of: pendingScrollTarget) { _, target in
                    guard let target, rows.contains(where: { $0.id == target }) else { return }
                    withAnimation(.snappy(duration: 0.25)) {
                        proxy.scrollTo(target, anchor: .center)
                    }
                    pendingScrollTarget = nil
                }
                .task(id: rows.map(\.id)) {
                    modelWheelReady = false
                    alignSelection()
                    await Task.yield()
                    guard !Task.isCancelled, let modelID else { return }
                    proxy.scrollTo(modelID, anchor: .center)
                    pendingScrollTarget = nil
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled else { return }
                    modelWheelReady = true
                }
            }
        }
    }

    @ViewBuilder
    private var thinkingWheel: some View {
        if levels.isEmpty {
            Text(selectedModel == nil ? "跟随默认" : "不支持")
                .font(BoardFont.sans(14.5))
                .foregroundStyle(ClaudePalette.tertiaryInk)
                .frame(height: rowHeight * 3)
                .frame(maxWidth: .infinity)
        } else if levels.count == 1, let only = levels.first {
            thinkingWheelRow(only) {}
                .frame(height: rowHeight * 3)
                .onAppear { thinking = only }
        } else {
            ScrollViewReader { proxy in
                let currentLevels = levels
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(currentLevels) { level in
                            thinkingWheelRow(level) {
                                guard thinking != level else { return }
                                ClaudeHaptics.impact()
                                thinking = level
                                withAnimation(.snappy(duration: 0.25)) {
                                    proxy.scrollTo(level.id, anchor: .center)
                                }
                            }
                        }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.vertical, rowHeight, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .scrollIndicators(.hidden)
                .frame(height: rowHeight * 3)
                .mask { wheelMask }
                .onScrollGeometryChange(for: Int.self) { geometry in
                    Int(((geometry.contentOffset.y + geometry.contentInsets.top) / rowHeight).rounded())
                } action: { _, index in
                    if thinkingWheelReady, currentLevels.indices.contains(index), thinking != currentLevels[index] {
                        ClaudeHaptics.impact()
                        thinking = currentLevels[index]
                    }
                }
                .task(id: currentLevels.map(\.id)) {
                    thinkingWheelReady = false
                    alignThinkingSelection()
                    await Task.yield()
                    guard !Task.isCancelled, let target = displayedThinking else { return }
                    proxy.scrollTo(target.id, anchor: .center)
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled else { return }
                    thinkingWheelReady = true
                }
            }
        }
    }

    private var wheelMask: some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .white, location: 0.28),
                .init(color: .white, location: 0.72),
                .init(color: .clear, location: 1)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var displayedThinking: CodeThinkingLevel? {
        if let thinking, levels.contains(thinking) { return thinking }
        return levels.first
    }

    private func alignSelection() {
        let target = selectedModel?.fullId ?? (allowsDefaultModel && (modelID == nil || modelID == "") ? "" : choices.first?.id)
        if modelID != target { modelID = target }
    }

    private func alignThinkingSelection() {
        guard !levels.isEmpty else { return }
        if let thinking, levels.contains(thinking) { return }
        guard let fallback = levels.first(where: { $0 == .medium }) ?? levels.first(where: { $0 == .low }) ?? levels.first else {
            return
        }
        thinking = fallback
    }

    private func modelWheelRow(_ choice: Choice, select: @escaping () -> Void) -> some View {
        let selected = modelID == choice.id
        return Button(action: select) {
            Text(choice.title)
                .font(BoardFont.sans(15.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .frame(height: rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .id(choice.id)
    }

    private func thinkingWheelRow(_ level: CodeThinkingLevel, select: @escaping () -> Void) -> some View {
        let selected = displayedThinking == level
        return Button(action: select) {
            Text(level.title)
                .font(BoardFont.sans(15, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .center)
                .frame(height: rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("思考强度，\(level.title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .id(level.id)
    }
}
