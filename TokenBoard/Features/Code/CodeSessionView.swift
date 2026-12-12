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
    @State private var showsHeaderBlur = false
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
                isReadingWithGesture: $isReadingWithGesture,
                followsLatest: $followsLatest
            )
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .defaultScrollAnchor(.top, for: .alignment)
        .onAppear {
            followsLatest = !debugScrollToTop
            awayFromBottom = false
            isReadingWithGesture = false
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
        // 只用一个开关：滚动时不再每次位置变化都写状态，避免整页 body 跟着重算。
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > 2
        } action: { _, scrolledUnder in
            guard scrolledUnder != showsHeaderBlur else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.28)) {
                showsHeaderBlur = scrolledUnder
            }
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
        .onChange(of: store.timeline.count) { _, _ in
            guard autoScrollEnabled, followsLatest, !isReadingWithGesture, !debugScrollToTop, !store.isLoadingOlderHistory else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
            }
        }
        .onChange(of: store.timeline.last?.text) { _, _ in
            guard autoScrollEnabled, followsLatest, !isReadingWithGesture, !debugScrollToTop, !store.isLoadingOlderHistory else { return }
            proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
        }
        .onChange(of: sessionID) { _, _ in
            followsLatest = !debugScrollToTop
            awayFromBottom = false
            isReadingWithGesture = false
        }
        .onChange(of: store.isSessionLoading) { _, loading in
            guard !loading, !debugScrollToTop else { return }
            Task { await pinToBottom(proxy) }
        }
        .overlay(alignment: .top) {
            topHeaderBackdrop
        }
        .padding(.top, -topInset)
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
        .coordinateSpace(name: "claude-chat")
        .overlay {
            if awayFromBottom && footerTop > 31 {
                GeometryReader { geometry in
                    jumpToLatestButton(proxy).position(x: geometry.size.width / 2, y: footerTop - 31)
                }
            }
        }
        .task(id: sessionID) {
            // 进会话先无条件贴底：历史消息是异步分页灌进来的，靠 initialOffset 会停在半空。
            followsLatest = true
            isReadingWithGesture = false
            await store.openSession(sessionID)
            await pinToBottom(proxy)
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
            #endif
        }
        }
    }

    /// 连续贴底几次：LazyVStack 的行是边滚边量的，单次 scrollTo 常停在半空。
    private func pinToBottom(_ proxy: ScrollViewProxy) async {
        guard !debugScrollToTop else { return }
        for attempt in 0..<5 {
            proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
            if attempt < 4 {
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }
        followsLatest = true
        awayFromBottom = false
        isReadingWithGesture = false
    }

    private var topHeaderBackdrop: some View {
        // 羽化段拉长到 46pt，并用多段渐出代替两段直落，边缘才不会出现一条硬线。
        let solidBottom = max(1, topInset + 34)
        let feather: CGFloat = 46
        let totalHeight = solidBottom + feather
        let solidStop = Double(solidBottom / totalHeight)
        func stop(_ offset: CGFloat) -> Double {
            Double(min(totalHeight, solidBottom + feather * offset) / totalHeight)
        }
        let headerAlpha = 0.97
        return ZStack {
            Rectangle()
                .fill(.thinMaterial)
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: solidStop),
                            .init(color: .black.opacity(0.62), location: stop(0.34)),
                            .init(color: .black.opacity(0.26), location: stop(0.68)),
                            .init(color: .clear, location: 1)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .opacity(showsHeaderBlur ? 1 : 0)

            LinearGradient(
                stops: [
                    .init(color: ClaudePalette.canvas.opacity(headerAlpha), location: 0),
                    .init(color: ClaudePalette.canvas.opacity(headerAlpha - 0.04), location: solidStop),
                    .init(color: ClaudePalette.canvas.opacity(0.84), location: stop(0.34)),
                    .init(color: ClaudePalette.canvas.opacity(0.58), location: stop(0.62)),
                    .init(color: ClaudePalette.canvas.opacity(0.26), location: stop(0.85)),
                    .init(color: ClaudePalette.canvas.opacity(0), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .frame(height: totalHeight)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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
            .presentationDragIndicator(.visible)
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
            .presentationDragIndicator(.visible)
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
                        ClaudeGlyph.compose.image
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
                        ClaudeGlyph.more.image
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
        if let s = session, (s.gitAdded + s.gitRemoved) > 0 {
            return "工作区 Diff 变更 (+\(s.gitAdded) −\(s.gitRemoved))"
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
        .optionalFromServer(session?.thinkingLevel)
    }

    private var composerThinkingLabel: String {
        if let model = currentModel {
            let supported = CodeThinkingLevel.supportedCases(for: model)
            guard !supported.isEmpty else { return "" }
            if let level = optionalThinkingLevel, supported.contains(level) {
                return level.title
            }
            return ""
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
            ClaudeGlyph.down.sized(25).foregroundStyle(ClaudePalette.iconInk)
        }
    }
}
