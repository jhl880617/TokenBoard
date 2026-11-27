import SwiftUI

struct CodeNewSessionSheet: View {
    @Bindable var store: CodeStore
    var initialHarness: CodeHarness = .all
    let onCreated: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedCwd = ""
    @State private var selectedHarness: CodeHarness = .pi
    @State private var title = ""
    @State private var thinking: CodeThinkingLevel = .low
    @State private var modelID: String?
    @State private var showsModelPicker = false
    @State private var requestError: String?
    @State private var creating = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ClaudeSectionHeader(title: "CLI 引擎", leading: 4, top: 6, bottom: 8)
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
            .navigationTitle("新建编程会话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ClaudeToolbarCloseButton(accessibilityLabel: "关闭") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    ClaudeToolbarSaveButton(
                        accessibilityLabel: "创建会话",
                        canSave: !selectedCwd.isEmpty && harnessReady && !creating,
                        saving: creating
                    ) {
                        create()
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .presentationBackground(ClaudePalette.canvas)
        .interactiveDismissDisabled(creating)
        .sheet(isPresented: $showsModelPicker) {
            CodeModelSelectionSheet(store: store, modelID: modelID, thinking: thinking, allowsDefaultModel: true, engine: selectedHarness.rawValue) { id, resolvedLevel in
                modelID = id
                thinking = .fromServer(resolvedLevel)
            }
        }
        .task {
            let ready = store.hostStatus?.engines.filter(\.ready) ?? []
            if ready.contains(where: { $0.engine == initialHarness.rawValue }) {
                selectedHarness = initialHarness
            } else if let first = ready.first, let harness = CodeHarness(rawValue: first.engine) {
                selectedHarness = harness
            }
            await store.loadDefaultWorkspaces()
            if selectedCwd.isEmpty {
                selectedCwd = store.workspaces?.recent.first?.cwd ?? store.workspaces?.browse.path ?? ""
            }
        }
    }

    private var harnessReady: Bool {
        store.hostStatus?.engines.contains { $0.engine == selectedHarness.rawValue && $0.ready }
            ?? (selectedHarness == .pi)
    }

    private var engineCard: some View {
        let engines = store.hostStatus?.engines ?? []
        return VStack(spacing: 0) {
            if engines.isEmpty {
                HStack {
                    Text("Pi CLI")
                        .font(BoardFont.sans(16, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                    Spacer()
                    Text("已就绪")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.statusGreen)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 50)
            } else {
                ForEach(Array(engines.enumerated()), id: \.element.id) { index, eng in
                    Button {
                        guard let harness = CodeHarness(rawValue: eng.engine), harness != selectedHarness else { return }
                        ClaudeHaptics.impact()
                        selectedHarness = harness
                        modelID = nil
                        thinking = .low
                    } label: {
                    HStack(spacing: 10) {
                        CodeHarnessIcon(engine: eng.engine)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(eng.label)
                                .font(BoardFont.sans(15.5, weight: eng.ready ? .semibold : .regular))
                                .foregroundStyle(eng.ready ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                            Text(eng.note)
                                .font(BoardFont.sans(12))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                        Spacer()
                        if eng.engine == selectedHarness.rawValue {
                            Image(systemName: "checkmark")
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
                    .accessibilityAddTraits(eng.engine == selectedHarness.rawValue ? .isSelected : [])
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
                        Label("上级", systemImage: "chevron.left")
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
                                ClaudeGlyph.folder.sized(16)
                                    .foregroundStyle(selectedCwd == dir.path ? BoardTheme.accent : ClaudePalette.mutedInk)
                                Text(dir.name)
                                    .font(BoardFont.sans(15))
                                    .foregroundStyle(ClaudePalette.ink)
                                    .lineLimit(1)
                                Spacer()
                                if selectedCwd == dir.path {
                                    Image(systemName: "checkmark")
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
                HStack {
                    Text("模型与思考").foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                    Text(store.availableModels.first(where: { $0.fullId == modelID })?.displayName ?? "默认模型")
                        .lineLimit(1)
                    Text(thinking.title).foregroundStyle(ClaudePalette.secondaryInk)
                    ClaudeGlyph.forward.sized(12)
                }
                .font(BoardFont.sans(15))
                .foregroundStyle(ClaudePalette.ink)
                .padding(.horizontal, 16)
                .frame(minHeight: 50)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(creating || selectedHarness == .antigravity || selectedHarness == .grok)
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
                    Image(systemName: "checkmark")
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
        guard !selectedCwd.isEmpty, harnessReady, !creating else { return }
        creating = true
        requestError = nil
        Task {
            let model = store.availableModels.first(where: { $0.fullId == modelID })
            if let sid = await store.createSession(
                cwd: selectedCwd, engine: selectedHarness.rawValue, model: modelID,
                thinkingLevel: modelID == nil && selectedHarness != .pi ? nil : thinking.resolvedForModel(model), title: title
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
    let onSave: (String?, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var modelID: String?
    @State private var wheelReady = false
    @State private var thinking: CodeThinkingLevel

    init(
        store: CodeStore,
        modelID: String?,
        thinking: CodeThinkingLevel,
        requiresImages: Bool = false,
        allowsDefaultModel: Bool = false,
        engine: String? = nil,
        onSave: @escaping (String?, String) -> Void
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

    private let rowHeight: CGFloat = 54
    private var usesCompactLayout: Bool { choices.lazy.filter { $0.model != nil }.count <= 1 }
    private var sheetDetents: Set<PresentationDetent> {
        usesCompactLayout ? [.height(choices.count > 1 ? 212 : 158), .large] : [.fraction(0.62), .large]
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                if !usesCompactLayout { Spacer(minLength: 4) }
                if choices.isEmpty {
                    Button(store.isModelsLoading ? "正在载入模型…" : "重新载入模型") {
                        Task { await store.loadModels(force: true, engine: engine) }
                    }
                    .disabled(store.isModelsLoading)
                    .frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: rowHeight)
                } else if usesCompactLayout {
                    VStack(spacing: 0) {
                        ForEach(choices) { choice in
                            wheelRow(choice) { modelID = choice.id }
                        }
                    }
                    .onAppear { alignSelection() }
                    .onChange(of: choices.map(\.id)) { alignSelection() }
                } else {
                    ScrollViewReader { proxy in
                        let rows = choices
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(rows) { choice in
                                    wheelRow(choice) {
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
                        .mask {
                            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .white, location: 0.32),
                                                   .init(color: .white, location: 0.68), .init(color: .clear, location: 1)],
                                           startPoint: .top, endPoint: .bottom)
                        }
                        .onScrollGeometryChange(for: Int.self) { geometry in
                            Int(((geometry.contentOffset.y + geometry.contentInsets.top) / rowHeight).rounded())
                        } action: { _, index in
                            if wheelReady, rows.indices.contains(index) { modelID = rows[index].id }
                        }
                        .task(id: rows.map(\.id)) {
                            wheelReady = false
                            alignSelection()
                            await Task.yield()
                            guard !Task.isCancelled, let modelID else { return }
                            proxy.scrollTo(modelID, anchor: .center)
                            // 首次布局可能先回报第一个可见项，等滚轮定位后再跟随手势。
                            try? await Task.sleep(for: .milliseconds(100))
                            guard !Task.isCancelled else { return }
                            wheelReady = true
                        }
                    }
                }
                Text(selectedModel?.summaryDescription ?? "使用网关当前的默认模型")
                    .font(BoardFont.sans(14))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(.horizontal, 14)
                if !usesCompactLayout { Spacer(minLength: 12) }
            }
            .padding(.horizontal, 20)
            .padding(.top, usesCompactLayout ? 4 : 0)
            .frame(maxHeight: .infinity, alignment: usesCompactLayout ? .top : .center)
            .navigationTitle("模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    ClaudeToolbarCloseButton(accessibilityLabel: "取消选择模型") { dismiss() }
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    ClaudeToolbarSaveButton(accessibilityLabel: "确认模型", canSave: !choices.isEmpty) {
                        onSave(selectedModel?.fullId, displayedThinking.resolvedForModel(selectedModel))
                        dismiss()
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .task { await store.loadModels(engine: engine) }
        .presentationDetents(sheetDetents)
        .presentationContentInteraction(.scrolls)
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(38)
        .presentationBackground(ClaudePalette.canvas)
    }

    private var displayedThinking: CodeThinkingLevel {
        levels.contains(thinking) ? thinking : levels[0]
    }

    private func alignSelection() {
        let target = selectedModel?.fullId ?? (allowsDefaultModel && (modelID == nil || modelID == "") ? "" : choices.first?.id)
        if modelID != target { modelID = target }
    }

    private func wheelRow(_ choice: Choice, select: @escaping () -> Void) -> some View {
        let selected = modelID == choice.id
        return HStack(spacing: 8) {
            Button(action: select) {
                Text(choice.title)
                    .font(BoardFont.sans(16, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            if selected {
                Menu {
                    Picker("思考强度", selection: Binding(get: { displayedThinking }, set: { thinking = $0 })) {
                        ForEach(levels) { level in Text(level.title).tag(level) }
                    }
                } label: {
                    HStack(spacing: 7) {
                        Text(displayedThinking.title)
                        ClaudeGlyph.forward.sized(10)
                    }
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("思考强度，\(displayedThinking.title)")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: rowHeight)
        .background(selected ? ClaudePalette.composerPlusFill : .clear, in: .capsule)
        .id(choice.id)
    }
}
