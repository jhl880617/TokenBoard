import AVFoundation
import PhotosUI
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct CodeSessionView: View {
    @Bindable var store: CodeStore
    let sessionID: String
    let goBack: () -> Void
    /// 页面容器忽略了顶部安全区（与聊天页一致），内容要自己让出状态栏与顶栏。
    var topInset: CGFloat = 0

    @AppStorage(ClaudeFeaturePreference.autoScrollKey) private var autoScrollEnabled = true
    @FocusState private var isComposerFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft = ""
    @State private var showsDiff = false
    @State private var showsRenameAlert = false
    @State private var renameDraft = ""
    @State private var activityID: String?
    @State private var showsModelPicker = false

    private struct TimelineGroup: Identifiable {
        var items: [CodeTimelineItem]
        var id: String { items[0].id }
        var isResponse: Bool { items[0].role == "assistant" || items[0].role == "tool" }
    }

    private var timelineGroups: [TimelineGroup] {
        var groups: [TimelineGroup] = []
        for item in store.timeline {
            if (item.role == "assistant" || item.role == "tool"), groups.last?.isResponse == true {
                groups[groups.count - 1].items.append(item)
            } else {
                groups.append(TimelineGroup(items: [item]))
            }
        }
        return groups
    }
    @State private var userScrolledUp = false
    @State private var isNearBottom = true
    @State private var scrollProxy: ScrollViewProxy?
    @State private var isSending = false
    @State private var isUpdatingConfig = false
    @State private var showsQueuedEditAlert = false
    @State private var previewImage: UIImage?
    @State private var previewFileURL: URL?
    @State private var queuedEditRun: CodeQueuedRun?
    @State private var queuedEditDraft = ""
    @State private var showsCamera = false
    @State private var showsPhotoPicker = false
    @State private var showsFileImporter = false
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var pendingAttachments: [CodeAttachmentUpload] = []
    @State private var attachmentError: String?
    @State private var showsCameraPermissionAlert = false
    @State private var isImportingPhotos = false

    private static let attachmentLimit = 8 * 1024 * 1024
    private static let attachmentCountLimit = 5

    private var session: CodeSessionSummary? {
        if let active = store.activeSession, active.id == sessionID { return active }
        return store.sessions.first(where: { $0.id == sessionID })
    }

    private var slashSuggestions: [CodeSlashCommand] {
        guard draft.hasPrefix("/") else { return [] }
        let command = draft.dropFirst()
        guard !command.contains(where: \.isWhitespace) else { return [] }
        let query = command.lowercased()
        let base = store.availableCommands
        if query.isEmpty { return Array(base.prefix(8)) }
        return Array(base.filter {
            $0.name.lowercased().contains(query) || ($0.description?.lowercased().contains(query) ?? false)
        }.prefix(8))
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
        let groups = timelineGroups
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    // 页面容器忽略顶部安全区，顶栏是浮层，这里让出状态栏与顶栏的高度。
                    Color.clear.frame(height: topInset + 58)
                    // 顶栏浮层下留一点呼吸，避免正文贴着标题。
                    Color.clear.frame(height: 10)

                    if let err = store.sessionError {
                        Text(err)
                            .font(BoardFont.sans(13))
                            .foregroundStyle(ClaudePalette.destructive)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(ClaudePalette.destructive.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    let waitingForHistory = store.isSessionLoading && groups.isEmpty
                    if waitingForHistory {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在载入会话时间线…")
                                .font(BoardFont.sans(14))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                        .transition(.opacity)
                    } else if store.timeline.isEmpty {
                        emptyConversationHint.transition(.opacity)
                    } else {
                        conversationList(groups)
                    }

                    Color.clear
                        .frame(height: 8)
                        .id("code-bottom-anchor")
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: store.isSessionLoading)
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 16)
            }
            .defaultScrollAnchor(debugScrollToTop ? .top : .bottom, for: .initialOffset)
            .onAppear { scrollProxy = proxy }
            .scrollDismissesKeyboard(.interactively)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY <= 40
            } action: { _, nearBottom in
                isNearBottom = nearBottom
                if nearBottom { userScrolledUp = false }
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { userScrolledUp = true }
                if phase == .idle && isNearBottom { userScrolledUp = false }
            }
            .onChange(of: store.timeline.count) { _, _ in
                if autoScrollEnabled && !userScrolledUp && !debugScrollToTop {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo("code-bottom-anchor", anchor: .bottom)
                    }
                }
            }
            .onChange(of: store.timeline.last?.text) { _, _ in
                if autoScrollEnabled && !userScrolledUp && !debugScrollToTop {
                    proxy.scrollTo("code-bottom-anchor", anchor: .bottom)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                // 键盘上提后内容区域变短，靠底部时把最新内容和输入框一起顶上来。
                guard autoScrollEnabled, !userScrolledUp else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
                    withAnimation(.easeOut(duration: 0.22)) {
                        proxy.scrollTo("code-bottom-anchor", anchor: .bottom)
                    }
                }
            }
        }
        .background(ClaudePalette.canvas.ignoresSafeArea())
        .overlay(alignment: .top) {
            VStack(spacing: 0) {
                Color.clear.frame(height: topInset)
                topHeaderBar
            }
            .background(ClaudePalette.canvas)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomOverlay
        }
        .coordinateSpace(name: "claude-chat")
        .task(id: sessionID) {
            await store.openSession(sessionID)
            #if DEBUG
            if store.presentDiffSheetForDebug {
                store.presentDiffSheetForDebug = false
                showsDiff = true
            }
            #endif
        }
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
                if let group = activeActivity(in: timelineGroups) {
                    ForEach(group.items) { item in
                        if !item.thinking.isEmpty {
                            ClaudeMarkdownView(text: item.thinking)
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
                thinking: thinkingLevel,
                requiresImages: pendingAttachments.contains { $0.kind == "image" }
            ) { modelID, level in
                updateSessionConfig(model: modelID, thinking: level)
            }
        }
        .sheet(isPresented: $showsDiff) {
            CodeDiffSheet(store: store)
        }
        .sheet(isPresented: $showsCamera) {
            CodeCameraPicker { image in
                importPhoto(image)
            }
            .ignoresSafeArea()
        }
        .photosPicker(
            isPresented: $showsPhotoPicker,
            selection: $selectedPhotos,
            maxSelectionCount: Self.attachmentCountLimit,
            matching: .images
        )
        .onChange(of: selectedPhotos) { _, items in
            guard !items.isEmpty else { return }
            selectedPhotos = []
            isImportingPhotos = true
            Task {
                defer { isImportingPhotos = false }
                for item in items {
                    guard pendingAttachments.count < Self.attachmentCountLimit else {
                        attachmentError = "每条消息最多可附加 5 项。"
                        break
                    }
                    if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                        importPhoto(image)
                    } else {
                        attachmentError = "无法读取所选照片。"
                    }
                }
            }
        }
        .fileImporter(isPresented: $showsFileImporter, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): importFiles(urls)
            case .failure(let error): attachmentError = error.localizedDescription
            }
        }
    }

    /// 提示与预览层。
    private var chatWithPreviews: some View {
        chatWithSheets
        .alert("附件", isPresented: Binding(
            get: { attachmentError != nil },
            set: { if !$0 { attachmentError = nil } }
        )) {
            Button("好", role: .cancel) { attachmentError = nil }
        } message: {
            Text(attachmentError ?? "")
        }
        .alert("需要相机权限", isPresented: $showsCameraPermissionAlert) {
            Button("前往设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("请在系统设置中允许 TokenBoard 访问相机后再拍照上传。")
        }
        .alert("重命名编程会话", isPresented: $showsRenameAlert) {
            TextField("会话名称", text: $renameDraft)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let clean = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { return }
                updateSessionConfig(title: clean)
            }
        }
        .alert("编辑排队消息", isPresented: $showsQueuedEditAlert) {
            TextField("消息内容", text: $queuedEditDraft, axis: .vertical)
            Button("取消", role: .cancel) { queuedEditRun = nil }
            Button("保存") {
                if let run = queuedEditRun {
                    Task { await store.editQueuedRun(run, text: queuedEditDraft) }
                }
                queuedEditRun = nil
            }
        }
        .quickLookPreview($previewFileURL)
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
                        showsDiff = true
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.system(size: 15.5, weight: .medium))
                            if let s = session, (s.gitAdded + s.gitRemoved) > 0 {
                                Circle()
                                    .fill(BoardTheme.accent)
                                    .frame(width: 6.5, height: 6.5)
                                    .offset(x: 4, y: -2)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("查看代码变更")
                } trailing: {
                    Menu {
                        sessionMenu
                    } label: {
                        ClaudeGlyph.more.image
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .menuOrder(.fixed)
                    .accessibilityLabel("会话设置")
                }
                .foregroundStyle(ClaudePalette.iconInk)
            }
        )

    }

    @ViewBuilder
    private var sessionMenu: some View {
        Button {
            renameDraft = session?.title ?? ""
            showsRenameAlert = true
        } label: {
            Label("重命名会话", image: "ClaudeIconRename")
        }

        Button("模型与思考", systemImage: "slider.horizontal.3") { showsModelPicker = true }
            .disabled(!canSubmit || session?.running == true)

        if session?.readOnly != true, !store.availableRuntimeModes.isEmpty {
            Menu {
                ForEach(store.availableRuntimeModes, id: \.self) { mode in
                    Button {
                        Task { await store.updateRuntimeMode(mode) }
                    } label: {
                        if session?.runtimeMode == mode {
                            Label(Self.runtimeModeLabel(mode), systemImage: "checkmark")
                        } else {
                            Text(Self.runtimeModeLabel(mode))
                        }
                    }
                }
            } label: {
                Label(runtimeModeMenuTitle, systemImage: "shield.lefthalf.filled")
            }
        }

        if session?.readOnly != true, !store.availableInteractionModes.isEmpty {
            Menu {
                ForEach(store.availableInteractionModes, id: \.self) { mode in
                    Button {
                        Task { await store.updateInteractionMode(mode) }
                    } label: {
                        if session?.interactionMode == mode {
                            Label(Self.interactionModeLabel(mode), systemImage: "checkmark")
                        } else {
                            Text(Self.interactionModeLabel(mode))
                        }
                    }
                }
            } label: {
                Label(interactionModeMenuTitle, systemImage: "checklist")
            }
        }

        Button {
            showsDiff = true
        } label: {
            Label("工作区 Diff 变更", systemImage: "arrow.left.arrow.right")
        }

        Button {
            Task { await store.forkCurrentSession() }
        } label: {
            Label("从此处分叉成新会话", systemImage: "arrow.triangle.branch")
        }
        .disabled(!canSubmit || session?.running == true)

        if store.forkParentId != nil {
            Button {
                Task { await store.mergeBackCurrentSession() }
            } label: {
                Label("合并回原会话", systemImage: "arrow.merge")
            }
            .disabled(session?.running == true)
        }

        if session?.running == true {
            Button(role: .destructive) {
                Task { await store.abortActiveTurn() }
            } label: {
                Label("中断当前生成", systemImage: "stop.circle")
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

    private var thinkingLevel: CodeThinkingLevel {
        .fromServer(session?.thinkingLevel)
    }

    private func updateSessionConfig(model: String? = nil, thinking: String? = nil, title: String? = nil) {
        guard !isUpdatingConfig, store.activeSession?.id == sessionID else { return }
        isUpdatingConfig = true
        Task {
            defer { isUpdatingConfig = false }
            await store.updateConfig(model: model, thinkingLevel: thinking, title: title)
        }
    }

    private var emptyConversationHint: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(session?.engineDisplayName ?? "Code") 会话已就绪")
                .font(BoardFont.sans(16, weight: .semibold))
                .foregroundStyle(ClaudePalette.ink)
            Text("在这里发送消息，CLI 会在选定的 Mac 工作区运行。")
                .font(BoardFont.sans(13.5))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .lineSpacing(4)
        }
        .padding(16)
        .claudeCard()
        .padding(.top, 24)
    }

    // MARK: - Timeline Items


    @ViewBuilder
    private func userAttachments(_ item: CodeTimelineItem) -> some View {
        if let attachments = item.attachments {
            ForEach(Array(attachments.enumerated()), id: \.offset) { _, attachment in
                if attachment.kind == "image", attachment.id != nil {
                    CodeAttachmentThumbnail(store: store, attachment: attachment) { image in
                        previewImage = image
                    }
                } else {
                    Button {
                        guard let id = attachment.id else { return }
                        Task { previewFileURL = await store.attachmentFileURL(id: id, name: attachment.name) }
                    } label: {
                        Label(attachment.name, systemImage: "paperclip")
                            .font(BoardFont.sans(12))
                            .lineLimit(1)
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    .buttonStyle(.plain)
                    .disabled(attachment.id == nil)
                }
            }
        }
    }

    @ViewBuilder
    private func conversationList(_ groups: [TimelineGroup]) -> some View {
        LazyVStack(alignment: .leading, spacing: 14) {
            ForEach(groups) { group in
                if group.isResponse {
                    responseGroup(group, running: session?.running == true && groups.last?.id == group.id)
                } else if let item = group.items.first {
                    timelineRow(item)
                }
            }
            if session?.running == true, groups.last?.isResponse != true {
                ClaudeActivityRow(title: "正在处理…", isRunning: true) {
                    activityID = groups.last?.id ?? sessionID
                }
            }
        }
        .transition(.opacity)
    }

    @ViewBuilder
    private func timelineRow(_ item: CodeTimelineItem) -> some View {
        switch item.role {
        case "user":
            VStack(alignment: .trailing, spacing: 4) {
                if item.sourceClient == "desktop" {
                    Text("Mac 上的 T3")
                        .font(BoardFont.sans(11, weight: .medium))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .padding(.trailing, 4)
                }
                userAttachments(item)
                if !item.text.isEmpty {
                    HStack {
                        Spacer(minLength: 42)
                        Text(item.text)
                            .font(BoardFont.sans(16))
                            .foregroundStyle(ClaudePalette.ink)
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .background(ClaudePalette.warmSand, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        case "compaction", "notice":
            HStack(spacing: 8) {
                ClaudeDivider()
                Text(item.text)
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                ClaudeDivider()
            }
            .padding(.vertical, 4)
        default:
            EmptyView()
        }
    }

    private func activeActivity(in groups: [TimelineGroup]) -> TimelineGroup? {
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

    private func responseGroup(_ group: TimelineGroup, running: Bool) -> some View {
        let tools = group.items.compactMap(\.toolCall)
        let showsActivity = running || !tools.isEmpty || group.items.contains { !$0.thinking.isEmpty }
        let duration = group.items.last(where: { ($0.durationMs ?? 0) > 0 && $0.role == "assistant" })?.durationMs
        let elapsed = duration.flatMap { $0.isFinite ? ($0 / 1000).formatted(.number.precision(.fractionLength(0...1))) : nil }
        return VStack(alignment: .leading, spacing: 8) {
            if running {
                // 运行中把每个工具按 T3 的样子一行一个摊开；结束后再折成一条。
                ForEach(tools) { tool in
                    toolRow(tool)
                }
                if tools.isEmpty, group.items.contains(where: { !$0.thinking.isEmpty || $0.role == "assistant" }) {
                    ClaudeActivityRow(title: "思考中…", isRunning: true) { activityID = group.id }
                }
            } else if showsActivity {
                ClaudeActivityRow(
                    title: activityTitle(
                        tools: tools,
                        isThinking: group.items.last.map { $0.role == "assistant" && $0.text.isEmpty && !$0.thinking.isEmpty } ?? false,
                        running: false,
                        elapsed: elapsed
                    ),
                    isRunning: false
                ) { activityID = group.id }
            } else if let elapsed {
                Text("耗时 \(elapsed) 秒")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            ForEach(group.items) { item in
                if item.role == "assistant" && !item.text.isEmpty {
                    ClaudeMarkdownView(text: item.text)
                }
            }
        }
    }

    /// 单个工具的一行式展示，文案与 T3 的 work log 行一致：动词 + 目标。
    private func toolRow(_ tool: CodeToolCall) -> some View {
        HStack(spacing: 8) {
            Image(systemName: toolIcon(tool.kind))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tool.isError ? ClaudePalette.destructive : ClaudePalette.placeholderInk)
                .frame(width: 18, alignment: .center)
            Text(toolLine(tool))
                .font(BoardFont.sans(12.5))
                .foregroundStyle(tool.isError ? ClaudePalette.destructive : ClaudePalette.secondaryInk)
                .lineLimit(1)
                .truncationMode(.middle)
            if tool.status == "running" {
                ProgressView().controlSize(.mini)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private func toolIcon(_ kind: String) -> String {
        switch kind {
        case "read": return "doc.text"
        case "edit": return "pencil.line"
        case "write": return "square.and.pencil"
        case "bash": return "terminal"
        case "search": return "magnifyingglass"
        case "mcp": return "puzzlepiece.extension"
        default: return "gearshape"
        }
    }

    private func toolLine(_ tool: CodeToolCall) -> String {
        let verb: String
        switch tool.kind {
        case "read": verb = "读取"
        case "edit": verb = "修改"
        case "write": verb = "写入"
        case "bash": verb = "运行"
        case "search": verb = "检索"
        case "mcp": verb = "调用"
        default: verb = tool.name.isEmpty ? "执行" : tool.name
        }
        let raw = (tool.diff?.path ?? tool.summary).components(separatedBy: .newlines).first ?? ""
        var target = raw.trimmingCharacters(in: .whitespaces)
        if ["read", "edit", "write"].contains(tool.kind) {
            target = target.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? target
        }
        if target.isEmpty || target == tool.name { return verb }
        return verb + " " + String(target.prefix(48))
    }

    private func activityTitle(tools: [CodeToolCall], isThinking: Bool, running: Bool, elapsed: String?) -> String {
        if running {
            if let tool = tools.last(where: { $0.status == "running" }) {
                let action: String
                switch tool.kind {
                case "read": action = "读取"
                case "edit": action = "修改"
                case "write": action = "写入"
                case "bash": action = "运行命令"
                case "search": action = "检索"
                case "mcp": action = "调用 MCP"
                default: action = tool.name.isEmpty ? "执行工具" : tool.name
                }

                let summary = (tool.diff?.path ?? tool.summary).components(separatedBy: .newlines)[0]
                    .trimmingCharacters(in: .whitespaces)
                let target: String
                if ["read", "edit", "write"].contains(tool.kind) {
                    target = summary.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? summary
                } else {
                    target = summary
                }
                let detail = target.isEmpty || target == tool.name ? "" : " " + String(target.prefix(24))
                return "思考过程 · \(action)\(detail)…"
            }
            return isThinking ? "思考过程 · 思考中…" : "正在处理…"
        }

        if let elapsed { return "工作了 \(elapsed) 秒\(tools.isEmpty ? "" : " · \(tools.count) 步")" }
        return tools.isEmpty ? "思考过程" : "\(tools.count) 个步骤"
    }

    // MARK: - Bottom Approval + Slash Commands + Composer

    private var bottomOverlay: some View {
        VStack(spacing: 8) {
            if !isNearBottom, let proxy = scrollProxy {
                HStack {
                    Spacer()
                    Button {
                        ClaudeHaptics.impact()
                        userScrolledUp = false
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                            proxy.scrollTo("code-bottom-anchor", anchor: .bottom)
                        }
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)
                            .frame(width: 32, height: 32)
                            .background(ClaudePalette.surface, in: Circle())
                            .overlay(Circle().stroke(ClaudePalette.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("回到底部")
                }
                .padding(.horizontal, 16)
                .transition(.opacity)
            }
            if let req = store.pendingApprovals.first(where: { $0.sessionId == sessionID }) {
                let supportsTextReply = session?.readOnly != true
                if let questions = req.questions, !questions.isEmpty {
                    CodeQuestionCardView(
                        request: req,
                        isSubmitting: store.isSubmittingApproval,
                        onSubmit: { answers in Task { await store.answerQuestions(req, answers: answers) } },
                        onDismiss: { Task { await store.dismissQuestion(req) } }
                    )
                    .id(req.id)
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    CodeApprovalCardView(
                        request: req,
                        isSubmitting: store.isSubmittingApproval,
                        onConfirm: { ok in Task { await store.resolveApproval(req, confirmed: ok) } },
                        onRejectWithReason: supportsTextReply ? { reason in
                            Task {
                                let subject = req.title.isEmpty ? "操作" : "操作（\(req.title)）"
                                await store.resolveApproval(req, confirmed: false, followUp: "已拒绝\(subject)，原因：\(reason)")
                            }
                        } : nil,
                        allowsSelectionNote: supportsTextReply,
                        onSelect: { choice, note in
                            Task {
                                let selection = choice.map { "已选择「\($0)」。" } ?? ""
                                let followUp = note.isEmpty ? nil : "\(selection)补充说明：\(note)"
                                await store.resolveApproval(req, value: choice, cancelled: choice == nil, followUp: followUp)
                            }
                        },
                        onInput: { val in Task { await store.resolveApproval(req, value: val) } },
                        onCancel: { Task { await store.resolveApproval(req, cancelled: true) } }
                    )
                    .id(req.id)
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }

            if !store.queuedRuns.isEmpty, session?.readOnly != true {
                queuedRunsBar
                    .padding(.horizontal, 12)
                    .transition(.opacity)
            }

            if !slashSuggestions.isEmpty {
                slashSuggestionsBar
                    .padding(.horizontal, 12)
            }

            if session?.readOnly == true {
                Text("T3 历史会话 · 在 T3 中继续对话")
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            } else {
                composerBar
            }
        }
        .background(
            LinearGradient(
                colors: [ClaudePalette.canvas, ClaudePalette.canvas.opacity(0)],
                startPoint: .bottom,
                endPoint: .top
            )
            .ignoresSafeArea(edges: .bottom)
        )
    }

    private var queuedRunsBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "text.line.first.and.arrowtriangle.forward")
                    .font(.system(size: 11, weight: .semibold))
                Text("排队中 \(store.queuedRuns.count) 条")
                    .font(BoardFont.sans(12, weight: .semibold))
                Spacer()
                if session?.running != true {
                    Button("开始发送") {
                        ClaudeHaptics.impact()
                        Task { await store.resumeQueue() }
                    }
                    .font(BoardFont.sans(12, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                }
            }
            .foregroundStyle(ClaudePalette.secondaryInk)

            ForEach(store.queuedRuns) { run in
                HStack(spacing: 8) {
                    Text(run.text.isEmpty ? "（附件消息）" : run.text)
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1)
                    if run.attachmentCount > 0 {
                        Label("\(run.attachmentCount)", systemImage: "paperclip")
                            .font(BoardFont.sans(11))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    Spacer(minLength: 4)
                    queueMenu(for: run)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(ClaudePalette.border, lineWidth: 0.5)
                }
            }
        }
    }

    private func queueMenu(for run: CodeQueuedRun) -> some View {
        Menu {
            Button("立即插话", systemImage: "arrowshape.turn.up.right") {
                Task { await store.promoteQueuedRun(run) }
            }
            .disabled(session?.running != true)
            Button("编辑", systemImage: "pencil") {
                queuedEditRun = run
                queuedEditDraft = run.text
                showsQueuedEditAlert = true
            }
            Button("上移", systemImage: "arrow.up") {
                Task { await store.moveQueuedRun(run, up: true) }
            }
            .disabled(run.id == store.queuedRuns.first?.id)
            Button("下移", systemImage: "arrow.down") {
                Task { await store.moveQueuedRun(run, up: false) }
            }
            .disabled(run.id == store.queuedRuns.last?.id)
            Button("取消这条", systemImage: "trash", role: .destructive) {
                Task { await store.cancelQueuedRun(run) }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 16))
                .foregroundStyle(ClaudePalette.secondaryInk)
        }
    }

    private var slashSuggestionsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(slashSuggestions) { cmd in
                    Button {
                        ClaudeHaptics.impact()
                        draft = "/\(cmd.name) "
                        isComposerFocused = true
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("/\(cmd.name)")
                                .font(BoardFont.mono(12.5, weight: .semibold))
                                .foregroundStyle(ClaudePalette.ink)
                            if let desc = cmd.description, !desc.isEmpty {
                                Text(desc)
                                    .font(BoardFont.sans(11))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(ClaudePalette.border, lineWidth: 0.5)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private var composerBar: some View {
        let isRunning = session?.running == true
        let supportsSteering = session?.readOnly != true
        let clean = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSend = canSubmit && !isImportingPhotos && (!clean.isEmpty || !pendingAttachments.isEmpty)
            && (!isRunning || supportsSteering)

        return VStack(spacing: 0) {
            if !pendingAttachments.isEmpty { attachmentStrip }
            ClaudeComposerView(
                draft: $draft,
                isStreaming: isRunning,
                allowsSending: canSend,
                hasAttachments: !pendingAttachments.isEmpty,
                allowsSteering: supportsSteering,
                inputDisabled: isSending,
                additionalInputActions: AnyView(attachmentActions),
                forceExpanded: !pendingAttachments.isEmpty,
                modelLabel: currentModel?.displayName ?? session?.shortModelLabel ?? "默认模型",
                thinkingLabel: thinkingLevel.title,
                isFocused: $isComposerFocused,
                onSelectThinking: {
                    guard canSubmit, !isRunning else { return }
                    isComposerFocused = false
                    showsModelPicker = true
                },
                onSend: {
                    guard canSend else { return }
                    ClaudeHaptics.impact()
                    submit(draft, attachments: pendingAttachments, mode: isRunning ? "steer" : "prompt", clearsComposer: true)
                },
                onStop: {
                    ClaudeHaptics.impact()
                    Task { await store.abortActiveTurn() }
                },
                onQueueSend: {
                    guard canSend else { return }
                    ClaudeHaptics.impact()
                    submit(draft, attachments: pendingAttachments, mode: "queue", clearsComposer: true)
                }
            )
        }
    }

    private var canSubmit: Bool {
        session?.readOnly != true && !store.isSessionLoading && !isSending && !isUpdatingConfig && store.activeSession?.id == sessionID
    }

    private func submit(_ text: String, attachments: [CodeAttachmentUpload], mode: String, clearsComposer: Bool) {
        guard canSubmit else { return }
        isSending = true
        userScrolledUp = false
        Task {
            defer { isSending = false }
            if await store.sendMessage(text, mode: mode, attachments: attachments), clearsComposer {
                draft = ""
                pendingAttachments.removeAll()
            }
        }
    }

    @ViewBuilder
    private var attachmentActions: some View {
        Button("拍照", systemImage: "camera") {
            isComposerFocused = false
            openCameraIfAuthorized()
        }
        .disabled(!canSubmit || isImportingPhotos || currentModel?.supportsImages == false || !UIImagePickerController.isSourceTypeAvailable(.camera))
        Button("从相册选取", systemImage: "photo.on.rectangle") {
            isComposerFocused = false
            showsPhotoPicker = true
        }
        .disabled(!canSubmit || isImportingPhotos || currentModel?.supportsImages == false)
        Button("选择文件", systemImage: "folder") {
            isComposerFocused = false
            showsFileImporter = true
        }
        .disabled(!canSubmit || isImportingPhotos)
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(pendingAttachments) { item in
                    HStack(spacing: 6) {
                        Label(item.name, systemImage: item.kind == "image" ? "photo" : "paperclip")
                            .lineLimit(1)
                            .frame(maxWidth: 150)
                        Button {
                            pendingAttachments.removeAll { $0.id == item.id }
                        } label: {
                            ClaudeGlyph.close.sized(11)
                                .frame(width: 26, height: 26)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("移除 \(item.name)")
                    }
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.ink)
                    .padding(.leading, 9)
                    .background(ClaudePalette.composerPlusFill, in: Capsule())
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.top, 10)
        .disabled(isSending)
    }

    private func addAttachment(data: Data, name: String, mimeType: String, isImage: Bool) {
        guard pendingAttachments.count < Self.attachmentCountLimit else {
            attachmentError = "每条消息最多可附加 5 项。"
            return
        }
        guard !isImage || currentModel?.supportsImages != false else {
            attachmentError = "当前模型不支持图片。"
            return
        }
        let encoded = data.base64EncodedString()
        let alreadyEncoded = pendingAttachments.reduce(0) { $0 + $1.dataBase64.utf8.count }
        // 8 MiB 原始数据编码为 Base64 后，仍给网关的 12 MiB JSON 请求留有余量。
        guard alreadyEncoded + encoded.utf8.count <= 4 * ((Self.attachmentLimit + 2) / 3) else {
            attachmentError = "每条消息的附件总大小不能超过 8 MB。"
            return
        }
        pendingAttachments.append(CodeAttachmentUpload(
            kind: isImage ? "image" : "file",
            name: name,
            mimeType: mimeType,
            dataBase64: encoded
        ))
    }

    private func openCameraIfAuthorized() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            showsCamera = true
        case .notDetermined:
            Task {
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                await MainActor.run {
                    if granted {
                        showsCamera = true
                    } else {
                        showsCameraPermissionAlert = true
                    }
                }
            }
        case .denied, .restricted:
            showsCameraPermissionAlert = true
        @unknown default:
            showsCameraPermissionAlert = true
        }
    }

    private func importPhoto(_ image: UIImage) {
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return }
        let scale = min(1, 1600 / longest)
        let size = CGSize(width: max(1, image.size.width * scale), height: max(1, image.size.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let preview = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let jpeg = preview.jpegData(compressionQuality: 0.78) else {
            attachmentError = "无法处理所选图片。"
            return
        }
        addAttachment(data: jpeg, name: "图片-\(UUID().uuidString.prefix(8)).jpg", mimeType: "image/jpeg", isImage: true)
    }

    private func importFiles(_ urls: [URL]) {
        for url in urls {
            guard pendingAttachments.count < Self.attachmentCountLimit else {
                attachmentError = "每条消息最多可附加 5 项。"
                break
            }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .contentTypeKey])
                guard info.isRegularFile == true, let count = info.fileSize else {
                    attachmentError = "请选择普通文件。"
                    continue
                }
                guard count <= Self.attachmentLimit else {
                    attachmentError = "\(url.lastPathComponent) 超过 8 MB。"
                    continue
                }
                let type = info.contentType ?? UTType(filenameExtension: url.pathExtension)
                addAttachment(
                    data: try Data(contentsOf: url),
                    name: url.lastPathComponent,
                    mimeType: type?.preferredMIMEType ?? "application/octet-stream",
                    isImage: type?.conforms(to: .image) == true
                )
            } catch {
                attachmentError = "无法读取 \(url.lastPathComponent)。"
            }
        }
    }

}

private struct CodeCameraPicker: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let onCapture: (UIImage) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator { image in
            if let image { onCapture(image) }
            dismiss()
        }
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let finish: (UIImage?) -> Void

        init(finish: @escaping (UIImage?) -> Void) {
            self.finish = finish
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            finish(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            finish(nil)
        }
    }
}
