import QuickLook
import SwiftUI
import UIKit

struct CodeSessionView: View {
    @Bindable var store: CodeStore
    let sessionID: String
    let goBack: () -> Void
    var onOpenSession: ((String) -> Void)? = nil
    /// 页面容器忽略了顶部安全区（与聊天页一致），内容要自己让出状态栏与顶栏。
    var topInset: CGFloat = 0

    @AppStorage(ClaudeFeaturePreference.autoScrollKey) private var autoScrollEnabled = true
    @FocusState private var isComposerFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsDiff = false
    @State private var showsNewSession = false
    @State private var createdSessionID: String?
    @State private var showsRenameAlert = false
    @State private var renameDraft = ""
    @State private var activityID: String?
    @State private var showsModelPicker = false
    @State private var modelPickerRequiresImages = false
    @State private var footerTop: CGFloat = 0
    @State private var expandedAutomationIDs: Set<String> = []
    @State private var showsScheduledTasks = false
    @State private var followsLatest = true
    @State private var isReadingWithGesture = false
    @State private var awayFromBottom = false
    @State private var transcriptLanded = false
    @State private var visibleGroupLimit = 6
    @State private var hasUserExpandedHistory = false
    @State private var lastStreamScrollAt: Date = .distantPast
    @State private var copiedItemID: String?
    @State private var selectingText: IdentifiableCodeText?
    @State private var sharingText: IdentifiableCodeText?
    @State private var isUpdatingConfig = false
    @State private var previewImage: UIImage?
    @State private var previewFileURL: URL?
    @State private var previewPath: String?

    private var session: CodeSessionSummary? {
        if let active = store.activeSession, active.id == sessionID { return active }
        return store.sessions.first(where: { $0.id == sessionID })
    }

    /// 验收用：从顶部开始看，方便检查用户消息气泡是否重复。
    private var debugScrollToTop: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--code-scroll-top")
        #else
        false
        #endif
    }

    @ViewBuilder
    private var chatCanvas: some View {
        ScrollViewReader { proxy in
        ScrollView {
            CodeSessionTranscriptContent(
                store: store,
                sessionID: sessionID,
                isRunning: session?.running == true,
                engineDisplayName: session?.engineDisplayName ?? "Code",
                fileRoot: session?.cwd,
                expandedAutomationIDs: $expandedAutomationIDs,
                copiedItemID: $copiedItemID,
                activityID: $activityID,
                previewImage: $previewImage,
                previewFileURL: $previewFileURL,
                selectingText: $selectingText,
                sharingText: $sharingText,
                showsScheduledTasks: $showsScheduledTasks,
                visibleGroupLimit: visibleGroupLimit,
                onLoadOlderHistory: { anchorGroupID, hasHiddenLocalGroups in
                    hasUserExpandedHistory = true
                    isReadingWithGesture = false
                    followsLatest = false
                    if hasHiddenLocalGroups {
                        visibleGroupLimit += 8
                        if let anchorGroupID {
                            Task {
                                await Task.yield()
                                proxy.scrollTo(anchorGroupID, anchor: .top)
                            }
                        }
                    } else {
                        visibleGroupLimit += 12
                        Task {
                            await store.loadOlderHistory()
                            if let anchorGroupID, !Task.isCancelled {
                                await Task.yield()
                                proxy.scrollTo(anchorGroupID, anchor: .top)
                            }
                        }
                    }
                }
            )
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 12)
            // 落地前先不画：否则会先看到半空内容再被拉到最底。
            .opacity(transcriptLanded ? 1 : 0)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .defaultScrollAnchor(debugScrollToTop ? .top : .bottom, for: .initialOffset)
        .defaultScrollAnchor(.top, for: .alignment)
        .onAppear {
            followsLatest = !debugScrollToTop
            awayFromBottom = false
            isReadingWithGesture = false
            if store.activeSession?.id == sessionID && !store.timelineGroups.isEmpty {
                if !hasUserExpandedHistory {
                    visibleGroupLimit = CodeSessionTranscriptContent.initialVisibleGroupCount(for: store.timelineGroups)
                }
                transcriptLanded = true
            }
        }
        .contentMargins(.top, topInset + 48, for: .scrollContent)
        .scrollDismissesKeyboard(.interactively)
        .onTapGesture {
            isComposerFocused = false
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            let bottom = geometry.contentSize.height + geometry.contentInsets.bottom
            return bottom - geometry.visibleRect.maxY > 40
        } action: { _, away in
            awayFromBottom = away
            if isReadingWithGesture { followsLatest = !away }
        }
        .onScrollPhaseChange { _, phase in
            switch phase {
            case .interacting, .decelerating:
                isReadingWithGesture = true
                followsLatest = false
            case .idle:
                if isReadingWithGesture { followsLatest = !awayFromBottom }
                isReadingWithGesture = false
            default: break
            }
        }
        .onChange(of: isComposerFocused) { _, focused in
            // 键盘弹出时视口变矮，不补一次贴底就会停在半空（甚至整页空）。
            guard focused, !debugScrollToTop else { return }
            followsLatest = true
            Task { await pinToBottom(proxy) }
        }
        .onChange(of: store.timelineGroups.isEmpty) { wasEmpty, isEmpty in
            if wasEmpty && !isEmpty {
                if !hasUserExpandedHistory {
                    visibleGroupLimit = CodeSessionTranscriptContent.initialVisibleGroupCount(for: store.timelineGroups)
                }
                if !debugScrollToTop && followsLatest && !isReadingWithGesture {
                    proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
                }
                transcriptLanded = true
            }
        }
        .onChange(of: store.timelineGroups.first?.id) { oldID, newID in
            // 顶部补拉历史或缓存升级为完整时间线时，若用户仍在底部，立即无动画锁底，避免视口被顶飞到最旧消息。
            guard oldID != nil, newID != nil, oldID != newID else { return }
            guard followsLatest, !isReadingWithGesture, !debugScrollToTop, !store.isLoadingOlderHistory else { return }
            proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
        }
        .onChange(of: store.timelineGroups.last?.id) { oldID, newID in
            guard newID != nil, oldID != newID else { return }
            guard autoScrollEnabled, followsLatest, !isReadingWithGesture, !debugScrollToTop, !store.isLoadingOlderHistory else { return }
            if transcriptLanded && oldID != nil {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                    proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
            }
        }
        .onChange(of: store.streamScrollTick) { _, _ in
            guard autoScrollEnabled, followsLatest, !isReadingWithGesture, !debugScrollToTop, !store.isLoadingOlderHistory else { return }
            let now = Date()
            guard now.timeIntervalSince(lastStreamScrollAt) >= 0.09 else { return }
            lastStreamScrollAt = now
            proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
        }
        .onChange(of: sessionID) { _, _ in
            hasUserExpandedHistory = false
            visibleGroupLimit = CodeSessionTranscriptContent.initialVisibleGroupCount(for: store.timelineGroups)
            transcriptLanded = debugScrollToTop
            followsLatest = !debugScrollToTop
            awayFromBottom = false
            isReadingWithGesture = false
        }
        .padding(.top, -topInset)
        // 顺序很重要：先上移，再挂背景，否则背景会被一起推出屏幕。
        .overlay(alignment: .top) {
            ClaudeTopHeaderBackdrop(topInset: topInset)
        }
        .overlay(alignment: .top) {
            topHeaderBar
        }
        .background(ClaudePalette.canvas.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            CodeSessionComposerHost(
                store: store,
                sessionID: sessionID,
                session: session,
                currentModel: currentModel,
                thinkingLabel: composerThinkingLabel,
                isUpdatingConfig: isUpdatingConfig,
                isComposerFocused: $isComposerFocused,
                onOpenModelPicker: { requiresImages in
                    modelPickerRequiresImages = requiresImages
                    showsModelPicker = true
                },
                onSubmitted: {
                    isReadingWithGesture = false
                    followsLatest = true
                }
            )
            .onGeometryChange(for: CGFloat.self) { composerProxy in
                composerProxy.frame(in: .named("claude-chat")).minY
            } action: { y in
                if abs(y - footerTop) > 0.5 { footerTop = y }
            }
        }
        .task(id: sessionID) {
            // 1.2s 还没落地就直接显示，不能因为一次异常永久白屏。
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if !transcriptLanded { transcriptLanded = true }
        }
        .coordinateSpace(name: "claude-chat")
        .overlay {
            if awayFromBottom && footerTop > 31 {
                GeometryReader { geometry in
                    jumpToLatestButton(proxy).position(x: geometry.size.width / 2, y: footerTop - 31)
                }
            }
        }
        .task(id: sessionID) {
            hasUserExpandedHistory = false
            let hasCache = store.prepareSessionCache(sessionID)
            visibleGroupLimit = CodeSessionTranscriptContent.initialVisibleGroupCount(for: store.timelineGroups)
            transcriptLanded = debugScrollToTop || hasCache
            followsLatest = !debugScrollToTop
            awayFromBottom = false
            isReadingWithGesture = false
            if hasCache && !debugScrollToTop {
                proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
            }
            await store.openSession(sessionID)
            if !hasUserExpandedHistory {
                visibleGroupLimit = CodeSessionTranscriptContent.initialVisibleGroupCount(for: store.timelineGroups)
            }
            if !debugScrollToTop && followsLatest && !isReadingWithGesture {
                proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
                try? await Task.sleep(nanoseconds: 36_000_000)
                if !Task.isCancelled && followsLatest && !isReadingWithGesture {
                    proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
                }
            }
            transcriptLanded = true
            if store.timeline.contains(where: { $0.scheduledTaskId != nil }) && store.scheduledTasks.isEmpty {
                await store.loadScheduledTasks()
            }
            #if DEBUG
            if store.presentDiffSheetForDebug {
                store.presentDiffSheetForDebug = false
                showsDiff = true
            }
            if ProcessInfo.processInfo.arguments.contains("--code-focus-composer") {
                isComposerFocused = true
            }
            if ProcessInfo.processInfo.arguments.contains("--code-open-model-picker") {
                showsModelPicker = true
            }
            #endif
        }
        }
    }

    /// 快速贴底（首帧即滚动，仅补 1 次 35ms 校验，避免多次重排卡顿）。
    private func pinToBottom(_ proxy: ScrollViewProxy) async {
        guard !debugScrollToTop else { return }
        proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
        try? await Task.sleep(nanoseconds: 35_000_000)
        guard !Task.isCancelled else { return }
        proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
        followsLatest = true
        awayFromBottom = false
        isReadingWithGesture = false
    }



    var body: some View {
        chatWithPreviews
    }

    /// 半屏/全屏 sheet 与导入器。
    private var chatWithSheets: some View {
        chatCanvas
        .sheet(isPresented: Binding(
            get: { activityID != nil },
            set: { if !$0 { activityID = nil } }
        )) {
            ClaudeActivitySheet(title: "思考过程") {
                if let group = activeActivity(in: store.timelineGroups) {
                    let isRunningGroup = session?.running == true && store.timelineGroups.last?.id == group.id
                    let visibleIDs = isRunningGroup
                        ? CodeTimelineItem.visibleResponseItemIDs(in: group.items, isRunning: true)
                        : group.visibleCompletedIDs
                    ForEach(group.items) { item in
                        if !item.thinking.isEmpty {
                            if item.isTodoListItem {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("任务清单")
                                        .font(BoardFont.sans(12, weight: .semibold))
                                        .foregroundStyle(ClaudePalette.secondaryInk)
                                    ClaudeMarkdownView(text: item.thinking, fileRoot: session?.cwd).equatable()
                                }
                            } else {
                                ClaudeMarkdownView(text: item.thinking, fileRoot: session?.cwd).equatable()
                            }
                        }
                        if item.role == "assistant",
                           !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           !visibleIDs.contains(item.id) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("过程播报")
                                    .font(BoardFont.sans(12, weight: .semibold))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                                ClaudeMarkdownView(text: item.text, fileRoot: session?.cwd).equatable()
                            }
                        }
                        if let tool = item.toolCall { CodeToolCardView(tool: tool) }
                    }
                } else {
                    Text("正在处理…")
                        .font(BoardFont.sans(16))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
            }
            .presentationDetents(ClaudeResponseDetailsKind.thinking.detents)
            .presentationDragIndicator(.hidden)
            .presentationCornerRadius(38)
            .presentationBackground(ClaudePalette.canvas)
        }
        .sheet(isPresented: $showsModelPicker) {
            CodeModelSelectionSheet(
                store: store,
                modelID: session?.model,
                thinking: optionalThinkingLevel,
                requiresImages: modelPickerRequiresImages,
                engine: session?.engine
            ) { modelID, level in
                updateSessionConfig(model: modelID, thinking: level ?? "")
            }
        }
        .sheet(isPresented: $showsNewSession, onDismiss: {
            guard let id = createdSessionID else { return }
            createdSessionID = nil
            if let onOpenSession {
                onOpenSession(id)
            } else {
                Task { await store.openSession(id) }
            }
        }) {
            CodeNewSessionSheet(
                store: store,
                initialEngine: session?.engine,
                initialCwd: session?.cwd
            ) { createdSessionID = $0 }
            .presentationDetents([.large])
            .presentationCornerRadius(32)
            .presentationDragIndicator(.hidden)
            .presentationBackground(ClaudePalette.canvas)
        }
        .sheet(isPresented: $showsDiff) {
            CodeDiffSheet(store: store)
        }
        .sheet(isPresented: $showsScheduledTasks) {
            CodeScheduledTasksSheet(store: store)
        }
    }

    /// 提示与预览层。
    private var chatWithPreviews: some View {
        chatWithSheets
        .alert("重命名编程会话", isPresented: $showsRenameAlert) {
            TextField("会话名称", text: $renameDraft)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let clean = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { return }
                updateSessionConfig(title: clean)
            }
        }
        .quickLookPreview($previewFileURL)
        .sheet(item: $sharingText) { target in
            ClaudeMessageShare(text: target.text)
        }
        .sheet(item: $selectingText) { target in
            NavigationStack {
                ClaudeSelectableMessage(text: target.text)
                    .background(ClaudePalette.canvas)
                    .navigationTitle("选择文本")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { selectingText = nil }
                        }
                    }
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            if let path = ClaudePathLinker.path(from: url) {
                previewPath = path
                return .handled
            }
            return .systemAction
        })
        .sheet(isPresented: Binding(
            get: { previewPath != nil },
            set: { if !$0 { previewPath = nil } }
        )) {
            MacFilePreviewSheet(path: previewPath ?? NSHomeDirectory())
        }
        .fullScreenCover(isPresented: Binding(
            get: { previewImage != nil },
            set: { if !$0 { previewImage = nil } }
        )) {
            if let image = previewImage {
                ZStack {
                    Color.black.ignoresSafeArea()
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .onTapGesture { previewImage = nil }
                }
            }
        }
    }

    private var topHeaderBar: some View {
        ClaudeFloatingHeaderBar(
            leading: .back {
                isComposerFocused = false
                goBack()
            },
            alignsTitleLeading: true,
            center: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(BoardFont.mixedSans(session?.title ?? "Code 会话", size: 15.5, weight: .semibold))
                        .font(BoardFont.sans(15.5, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        // 与 T3 一致：副标题是「项目 · 分支」，模型放进模型菜单。
                        Text(session?.projectName ?? session?.engineDisplayName ?? "T3")
                        if let branch = session?.gitBranch, !branch.isEmpty {
                            Text("· \(branch)")
                        }
                    }
                    .font(BoardFont.mono(10.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineLimit(1)
                }
            },
            trailing: {
                ClaudeJoinedCapsule {
                    Button {
                        ClaudeHaptics.impact()
                        isComposerFocused = false
                        showsNewSession = true
                    } label: {
                        ClaudeGlyph.compose.sized(ClaudeGlyph.Size.control)
                            .foregroundStyle(ClaudePalette.composeInk)
                            .offset(x: 1)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("新建会话")
                } trailing: {
                    Menu {
                        sessionMenu
                    } label: {
                        ClaudeGlyph.more.sized(ClaudeGlyph.Size.control)
                            .foregroundStyle(ClaudePalette.moreInk)
                            .offset(x: 2.0 / 3)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .menuOrder(.fixed)
                    .tint(ClaudePalette.ink)
                    .accessibilityLabel("会话设置")
                }
            }
        )

    }

    private var diffMenuTitle: String {
        if let s = session {
            let stats = store.workingTreeStats[s.cwd]
            let added = stats?.added ?? s.gitAdded
            let removed = stats?.removed ?? s.gitRemoved
            if (added + removed) > 0 {
                return "工作区 Diff 变更 (+\(added) −\(removed))"
            }
        }
        return "工作区 Diff 变更"
    }

    @ViewBuilder
    private var sessionMenu: some View {
        Button {
            renameDraft = session?.title ?? ""
            showsRenameAlert = true
        } label: {
            Label("重命名会话", image: "ClaudeIconRename")
        }

        if session?.readOnly != true {
            Button {
                ClaudeHaptics.impact()
                Task { await store.regenerateCurrentSessionTitle() }
            } label: {
                Label("重新生成标题", image: "ClaudeIconRegenerate")
            }
            .disabled(!canSubmit || session?.running == true)

            Button {
                ClaudeHaptics.impact()
                Task { await store.toggleCurrentSessionSettled() }
            } label: {
                Label(
                    session?.settled == true ? "取消已处理" : "标记已处理",
                    image: "ClaudeIconCheck"
                )
            }
        }

        Button {
            showsModelPicker = true
        } label: {
            Label("模型与思考", image: "ClaudeIconSliders")
        }
        .disabled(!canSubmit || session?.running == true)

        if session?.readOnly != true, !store.availableRuntimeModes.isEmpty {
            Menu {
                ForEach(store.availableRuntimeModes, id: \.self) { mode in
                    Button {
                        Task { await store.updateRuntimeMode(mode) }
                    } label: {
                        if session?.runtimeMode == mode {
                            Label(Self.runtimeModeLabel(mode), image: "ClaudeIconCheck")
                        } else {
                            Text(Self.runtimeModeLabel(mode))
                        }
                    }
                }
            } label: {
                Label(runtimeModeMenuTitle, image: "CodeMenuShield")
            }
        }

        if session?.readOnly != true, !store.availableInteractionModes.isEmpty {
            Menu {
                ForEach(store.availableInteractionModes, id: \.self) { mode in
                    Button {
                        Task { await store.updateInteractionMode(mode) }
                    } label: {
                        if session?.interactionMode == mode {
                            Label(Self.interactionModeLabel(mode), image: "ClaudeIconCheck")
                        } else {
                            Text(Self.interactionModeLabel(mode))
                        }
                    }
                }
            } label: {
                Label(interactionModeMenuTitle, image: "ClaudeIconNote")
            }
        }

        Button {
            showsDiff = true
        } label: {
            Label(diffMenuTitle, image: "ClaudeIconCodeBlock")
        }

        Button {
            Task { await store.forkCurrentSession() }
        } label: {
            Label("从此处分叉成新会话", image: "CodeMenuFork")
        }
        .disabled(!canSubmit || session?.running == true)

        if store.forkParentId != nil {
            Button {
                Task { await store.mergeBackCurrentSession() }
            } label: {
                Label("合并回原会话", image: "CodeMenuMerge")
            }
            .disabled(session?.running == true)
        }

        if session?.running == true {
            Button(role: .destructive) {
                Task { await store.abortActiveTurn() }
            } label: {
                Label("中断当前生成", image: "CodeMenuStop")
            }
            Button(role: .destructive) {
                Task { await store.forceStopActiveTurn() }
            } label: {
                Label("强制停止进程", image: "CodeMenuStop")
            }
        }
    }

    private var currentModel: CodeModelOption? {
        guard let id = session?.model else { return nil }
        return store.availableModels.first {
            $0.fullId == id || (!id.contains("/") && $0.id == id)
        }
    }

    private var runtimeModeMenuTitle: String {
        guard let mode = session?.runtimeMode else { return "运行模式" }
        return "运行模式 · \(Self.runtimeModeLabel(mode))"
    }

    private var interactionModeMenuTitle: String {
        guard let mode = session?.interactionMode else { return "交互模式" }
        return "交互模式 · \(Self.interactionModeLabel(mode))"
    }

    private static func runtimeModeLabel(_ mode: String) -> String {
        switch mode {
        case "approval-required": return "每步都问我"
        case "auto-accept-edits": return "改文件不用问"
        case "auto": return "自动处理"
        case "full-access": return "完全放行"
        default: return mode
        }
    }

    private static func interactionModeLabel(_ mode: String) -> String {
        switch mode {
        case "default": return "正常"
        case "plan": return "先出计划"
        default: return mode
        }
    }

    private var optionalThinkingLevel: CodeThinkingLevel? {
        .optionalFromServer(session?.thinkingLevel ?? currentModel?.defaultThinking)
    }

    private var composerThinkingLabel: String {
        if let model = currentModel {
            let supported = CodeThinkingLevel.supportedCases(for: model)
            guard !supported.isEmpty else { return optionalThinkingLevel?.title ?? "" }
            if let level = optionalThinkingLevel, supported.contains(level) {
                return level.title
            }
            return "默认"
        }
        return optionalThinkingLevel?.title ?? ""
    }

    private func updateSessionConfig(model: String? = nil, thinking: String? = nil, title: String? = nil) {
        guard !isUpdatingConfig, store.activeSession?.id == sessionID else { return }
        isUpdatingConfig = true
        Task {
            defer { isUpdatingConfig = false }
            await store.updateConfig(model: model, thinkingLevel: thinking, title: title)
        }
    }


    /// 思考过程 sheet 用的分组定位。
    private func activeActivity(in groups: [CodeTimelineGroup]) -> CodeTimelineGroup? {
        guard let activityID else { return nil }
        if let index = groups.firstIndex(where: { $0.id == activityID }) {
            if groups[index].isResponse { return groups[index] }
            let after = groups.index(after: index)
            if groups.indices.contains(after), groups[after].isResponse { return groups[after] }
            return nil
        }
        if activityID == sessionID, let last = groups.last, last.isResponse { return last }
        return nil
    }

    private var canSubmit: Bool {
        session?.readOnly != true && !store.isSessionLoading && !isUpdatingConfig
            && store.activeSession?.id == sessionID
    }

    private func jumpToLatestButton(_ proxy: ScrollViewProxy) -> some View {
        ClaudeCircleIconButton(accessibilityLabel: "回到底部", size: 38, hitSize: 48) {
            ClaudeHaptics.impact()
            isReadingWithGesture = false
            followsLatest = true
            Task { await pinToBottom(proxy) }
        } label: {
            ClaudeGlyph.down.sized(ClaudeGlyph.Size.control).foregroundStyle(ClaudePalette.iconInk)
        }
    }
}
