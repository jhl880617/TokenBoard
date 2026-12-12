import SwiftUI

struct CodeNewSessionSheet: View {
    @Bindable var store: CodeStore
    var initialEngine: String? = nil
    var initialCwd: String? = nil
    let onCreated: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedCwd = ""
    @State private var selectedEngine = ""
    @State private var title = ""
    @State private var thinking: CodeThinkingLevel? = nil
    @State private var modelID: String?
    @State private var showsModelPicker = false
    @State private var requestError: String?
    @State private var creating = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ClaudeSectionHeader(title: "引擎", leading: 4, top: 6, bottom: 8)
                    engineCard

                    ClaudeSectionHeader(title: "最近工作区", leading: 4, top: 20, bottom: 8)
                    recentWorkspacesCard

                    ClaudeSectionHeader(title: "浏览 Mac 目录", leading: 4, top: 20, bottom: 8)
                    browseDirectoriesCard

                    ClaudeSectionHeader(title: "会话设置", leading: 4, top: 20, bottom: 8)
                    optionsCard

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
            CodeModelSelectionSheet(store: store, modelID: modelID, thinking: thinking, allowsDefaultModel: true, engine: selectedEngine.isEmpty ? nil : selectedEngine) { id, resolvedLevel in
                modelID = id
                thinking = CodeThinkingLevel.optionalFromServer(resolvedLevel)
            }
        }
        .task {
            let ready = store.hostStatus?.engines.filter(\.ready) ?? []
            if let initialEngine, ready.contains(where: { $0.engine == initialEngine }) {
                selectedEngine = initialEngine
            } else if let first = ready.first {
                selectedEngine = first.engine
            }
            await store.loadDefaultWorkspaces()
            if selectedCwd.isEmpty {
                let preferred = initialCwd?.trimmingCharacters(in: .whitespacesAndNewlines)
                selectedCwd = (preferred?.isEmpty == false ? preferred : nil)
                    ?? store.workspaces?.recent.first?.cwd
                    ?? store.workspaces?.browse.path
                    ?? ""
            }
        }
    }

    private var engineReady: Bool {
        store.hostStatus?.engines.contains { $0.engine == selectedEngine && $0.ready } ?? false
    }

    private var engineCard: some View {
        let engines = store.hostStatus?.engines ?? []
        return VStack(spacing: 0) {
            if engines.isEmpty {
                HStack {
                    Text(store.isRefreshing ? "正在读取 T3 引擎…" : "T3 没有可用引擎")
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
                    HStack(spacing: 10) {
                        CodeHarnessIcon(engine: eng.engine, driver: eng.driver)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(eng.label)
                                .font(BoardFont.sans(15.5, weight: eng.ready ? .semibold : .regular))
                                .foregroundStyle(eng.ready ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                            Text(eng.note)
                                .font(BoardFont.sans(12))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                        Spacer()
                        if eng.engine == selectedEngine {
                            ClaudeGlyph.check.sized(ClaudeGlyph.Size.text)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(BoardTheme.accent)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!eng.ready || creating)
                    .accessibilityAddTraits(eng.engine == selectedEngine ? .isSelected : [])
                    if index + 1 < engines.count {
                        ClaudeDivider(leading: 16, trailing: 16)
                    }
                }
            }
        }
        .claudeCard()
    }

    private var recentWorkspacesCard: some View {
        let recents = store.workspaces?.recent ?? []
        return VStack(spacing: 0) {
            if recents.isEmpty {
                Text(store.isWorkspacesLoading ? "正在读取工作区…" : "暂无历史工作区，请从下方选择目录")
                    .font(BoardFont.sans(14))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(Array(recents.prefix(6).enumerated()), id: \.element.id) { index, ws in
                    workspaceRow(title: ws.name, subtitle: ws.cwd, branch: ws.gitBranch) {
                        selectedCwd = ws.cwd
                    }
                    if index + 1 < min(6, recents.count) {
                        ClaudeDivider(leading: 16, trailing: 16)
                    }
                }
            }
        }
        .claudeCard()
    }

    private var browseDirectoriesCard: some View {
        let browse = store.workspaces?.browse
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let parent = browse?.parentPath {
                    Button {
                        ClaudeHaptics.impact()
                        Task { await store.loadWorkspaces(browse: parent) }
                    } label: {
                        Label("上级", image: "ClaudeIconBack")
                            .font(BoardFont.sans(13, weight: .medium))
                            .foregroundStyle(BoardTheme.accent)
                    }
                    .buttonStyle(.plain)
                }
                Text(browse?.path ?? "~")
                    .font(BoardFont.mono(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer()
                if let cur = browse?.path {
                    Button("选当前目录") {
                        ClaudeHaptics.impact()
                        selectedCwd = cur
                    }
                    .font(BoardFont.sans(12.5, weight: .medium))
                    .foregroundStyle(BoardTheme.accent)
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            ClaudeDivider(leading: 16, trailing: 16)

            LazyVStack(spacing: 0) {
                ForEach(Array((browse?.directories ?? []).enumerated()), id: \.element.id) { index, dir in
                    HStack(spacing: 10) {
                        Button {
                            ClaudeHaptics.impact()
                            selectedCwd = dir.path
                        } label: {
                            HStack(spacing: 10) {
                                ClaudeGlyph.folder.sized(15)
                                    .foregroundStyle(selectedCwd == dir.path ? BoardTheme.accent : ClaudePalette.mutedInk)
                                Text(dir.name)
                                    .font(BoardFont.sans(15))
                                    .foregroundStyle(ClaudePalette.ink)
                                    .lineLimit(1)
                                Spacer()
                                if selectedCwd == dir.path {
                                    ClaudeGlyph.check.sized(ClaudeGlyph.Size.text)
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(BoardTheme.accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            ClaudeHaptics.impact()
                            Task { await store.loadWorkspaces(browse: dir.path) }
                        } label: {
                            ClaudeGlyph.chevron.sized(13)
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("进入\(dir.name)")
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 46)
                    if index + 1 < (browse?.directories ?? []).count {
                        ClaudeDivider(leading: 42, trailing: 16)
                    }
                }
            }
        }
        .claudeCard()
    }

    private var optionsCard: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("目标目录")
                    .font(BoardFont.sans(15))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                Spacer()
                Text(selectedCwd.isEmpty ? "未选择" : selectedCwd)
                    .font(BoardFont.mono(12))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 48)

            ClaudeDivider(leading: 16, trailing: 16)

            HStack(spacing: 12) {
                Text("会话标题")
                    .font(BoardFont.sans(15))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                TextField("可选，不填则由首条指令生成", text: $title)
                    .font(BoardFont.sans(15))
                    .foregroundStyle(ClaudePalette.ink)
                    .multilineTextAlignment(.trailing)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 48)

            ClaudeDivider(leading: 16, trailing: 16)

            Button {
                showsModelPicker = true
            } label: {
                let selectedOption = store.availableModels.first {
                    $0.fullId == modelID || (modelID?.contains("/") == false && $0.id == modelID)
                }
                let supported = CodeThinkingLevel.supportedCases(for: selectedOption)
                HStack {
                    Text("模型与思考").foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                    Text(selectedOption?.displayName ?? "默认模型")
                        .lineLimit(1)
                    if let level = thinking, !supported.isEmpty, supported.contains(level) {
                        Text(level.title).foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    ClaudeGlyph.forward.sized(11)
                }
                .font(BoardFont.sans(15))
                .foregroundStyle(ClaudePalette.ink)
                .padding(.horizontal, 16)
                .frame(minHeight: 50)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(creating)
        }
        .claudeCard()
    }

    private func workspaceRow(title: String, subtitle: String, branch: String?, action: @escaping () -> Void) -> some View {
        let isSelected = selectedCwd == subtitle
        return Button {
            ClaudeHaptics.impact()
            action()
        } label: {
            HStack(spacing: 12) {
                ClaudeGlyph.folder.sized(17)
                    .foregroundStyle(isSelected ? BoardTheme.accent : ClaudePalette.mutedInk)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(BoardFont.sans(15.5, weight: .medium))
                            .foregroundStyle(ClaudePalette.ink)
                        if let branch, !branch.isEmpty {
                            Text(branch)
                                .font(BoardFont.mono(11))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(ClaudePalette.composerPlusFill, in: Capsule())
                        }
                    }
                    Text(subtitle)
                        .font(BoardFont.mono(11.5))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer()
                if isSelected {
                    ClaudeGlyph.check.sized(ClaudeGlyph.Size.text)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(BoardTheme.accent)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
                thinkingLevel: thinking?.resolvedForModel(model), title: title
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
    let onSave: (String?, String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var modelID: String?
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
        onSave: @escaping (String?, String?) -> Void
    ) {
        self.store = store
        self.requiresImages = requiresImages
        self.allowsDefaultModel = allowsDefaultModel
        self.engine = engine
        self.onSave = onSave
        _modelID = State(initialValue: modelID)
        _thinking = State(initialValue: thinking)
    }

    private var selectedModel: CodeModelOption? {
        store.availableModels.first {
            $0.fullId == modelID || (modelID?.contains("/") == false && $0.id == modelID)
        }
    }

    private var levels: [CodeThinkingLevel] { CodeThinkingLevel.supportedCases(for: selectedModel) }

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

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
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

                Text(selectedModel?.summaryDescription ?? "使用 T3 当前的默认模型")
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineLimit(2)
                    .padding(.horizontal, 14)
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .appTitledHeader("模型与思考", leadingLabel: "取消选择模型") {
                AppHeaderSaveButton(label: "确认模型", canSave: !choices.isEmpty) {
                    let resolved = levels.isEmpty ? nil : displayedThinking?.resolvedForModel(selectedModel)
                    onSave(selectedModel?.fullId, resolved)
                    dismiss()
                }
            }
        }
        .task { await store.loadModels(engine: engine) }
        .presentationDetents([.height(316)])
        .presentationContentInteraction(.scrolls)
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(38)
        .presentationBackground(ClaudePalette.canvas)
    }

    @ViewBuilder
    private var modelWheel: some View {
        if choices.isEmpty {
            Button(store.isModelsLoading ? "正在载入模型…" : "重新载入模型") {
                Task { await store.loadModels(force: true, engine: engine) }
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
                .task(id: rows.map(\.id)) {
                    modelWheelReady = false
                    alignSelection()
                    await Task.yield()
                    guard !Task.isCancelled, let modelID else { return }
                    proxy.scrollTo(modelID, anchor: .center)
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
