import AVKit
import QuickLook
import Observation
import SwiftUI
import UIKit

struct CodeSessionView: View {
    @Bindable var store: CodeStore
    let sessionID: String
    let goBack: () -> Void
    var onOpenSession: ((String) -> Void)? = nil
    /// 页面容器忽略了顶部安全区（与聊天页一致），内容要自己让出状态栏与顶栏。
    var topInset: CGFloat = 0
    var waitForPushTransition: (@MainActor () async -> Void)? = nil

    @AppStorage(ClaudeFeaturePreference.autoScrollKey) private var autoScrollEnabled = true
    @AppStorage(ClaudeConversationFontSize.preferenceKey) private var conversationFontSizeRaw = ClaudeConversationFontSize.standard.rawValue
    @FocusState private var isComposerFocused: Bool

    private var conversationFontScale: String {
        ClaudeConversationFontSize.resolved(from: conversationFontSizeRaw).rawValue
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsDiff = false
    @State private var showsGitControls = false
    @State private var showsQuickCommitPushAlert = false
    @State private var quickCommitMessageDraft = ""
    @State private var gitToastMessage: String?
    @State private var gitToastTask: Task<Void, Never>?
    @State private var gitErrorMessage: String?
    @State private var showsCustomSnooze = false
    @State private var showsNewSession = false
    @State private var createdSessionID: String?
    @State private var activityID: String?
    @State private var showsModelPicker = false
    @State private var modelPickerRequiresImages = false
    @State private var footerTop: CGFloat = 0
    @State private var expandedAutomationIDs: Set<String> = []
    @State private var showsScheduledTasks = false
    @State private var showsSubagents = false
    @State private var transcriptPosition = ScrollPosition()
    @State private var followsLatest = true
    @State private var isReadingWithGesture = false
    @State private var awayFromBottom = false
    @State private var transcriptLanded = false
    @State private var visibleGroupLimit: Int
    @State private var historyWindow: CodeTranscriptWindow?
    @State private var scrollRuntime = ScrollRuntimeState()
    @State private var copiedItemID: String?
    @State private var selectingText: IdentifiableCodeText?
    @State private var sharingText: IdentifiableCodeText?
    @State private var isUpdatingConfig = false
    @State private var previewImage: IdentifiablePreviewImage?
    @State private var previewVideo: IdentifiablePreviewVideo?
    @State private var previewFileURL: URL?
    @State private var previewPath: IdentifiableMacFilePath?
    @State private var showsSearchBar = false
    @State private var searchQuery = ""
    @State private var searchResults = CodeTranscriptSearch()
    @State private var isSearching = false
    @State private var searchMatchIndex = 0
    @FocusState private var isSearchFocused: Bool

    private final class ScrollRuntimeState {
        var hasMeasuredGeometry = false
        var needsBottomPin = false
        var lastStreamScrollAt: Date = .distantPast
        var navigationRevision = 0
        var landing: Task<Void, Never>?
        var landingRevision = 0

        func cancelLanding() {
            landingRevision &+= 1
            landing?.cancel()
            landing = nil
        }
    }

    private struct TranscriptScrollMetrics: Equatable {
        let awayFromBottom: Bool
        let needsBottomPin: Bool
        let contentBottomBucket: Int
    }

    init(
        store: CodeStore,
        sessionID: String,
        goBack: @escaping () -> Void,
        onOpenSession: ((String) -> Void)? = nil,
        topInset: CGFloat = 0,
        waitForPushTransition: (@MainActor () async -> Void)? = nil
    ) {
        self.store = store
        self.sessionID = sessionID
        self.goBack = goBack
        self.onOpenSession = onOpenSession
        self.topInset = topInset
        self.waitForPushTransition = waitForPushTransition
        let initialLimit = (store.activeSession?.id == sessionID && !store.timelineGroups.isEmpty)
            ? CodeSessionTranscriptContent.initialVisibleGroupCount(for: store.timelineGroups)
            : 6
        _visibleGroupLimit = State(initialValue: initialLimit)
    }

    private var session: CodeSessionSummary? {
        store.sessionSummary(for: sessionID)
    }

    private var subagents: [CodeSessionSummary] {
        store.subagents(for: sessionID)
    }

    /// 验收用：从顶部开始看，方便检查用户消息气泡是否重复。
    private var debugScrollToTop: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--code-scroll-top")
        #else
        false
        #endif
    }

    private var pinsBottomOnSizeChanges: Bool {
        (autoScrollEnabled || !transcriptLanded) && !debugScrollToTop && followsLatest
            && historyWindow == nil && !isReadingWithGesture && !store.isLoadingOlderHistory
    }

    private var visibleGroupRange: Range<Int> {
        let groups = store.timelineGroups
        return historyWindow?.range(in: groups) ?? (max(0, groups.count - visibleGroupLimit)..<groups.count)
    }

    private var hasHiddenNewer: Bool {
        historyWindow != nil && visibleGroupRange.upperBound < store.timelineGroups.count
    }

    /// 停止跟随后固定当前第一组，避免新消息挤走读到一半的内容。
    private func holdVisibleHistory() {
        guard historyWindow == nil else { return }
        historyWindow = CodeTranscriptWindow(in: store.timelineGroups, startingAt: visibleGroupRange.lowerBound, fillPage: false)
    }

    private func resumeLatestWindow() {
        guard historyWindow != nil else { return }
        visibleGroupLimit = max(visibleGroupLimit, visibleGroupRange.count)
        historyWindow = nil
    }

    private var trimmedSearchQuery: String {
        showsSearchBar ? searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    private var activeSearchGroupID: String? {
        searchResults.hits.indices.contains(searchMatchIndex) ? searchResults.hits[searchMatchIndex].id : nil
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
                visibleGroupRange: visibleGroupRange,
                activeSearchGroupID: activeSearchGroupID,
                matchedSearchGroupIDs: searchResults.ids,
                onOpenThread: { targetId in
                    isComposerFocused = false
                    if let onOpenSession {
                        onOpenSession(targetId)
                    } else {
                        Task { await store.openSession(targetId) }
                    }
                },
                onLoadOlderHistory: { pageHistory(older: true, proxy: proxy) },
                onLoadNewerHistory: { pageHistory(older: false, proxy: proxy) }
            )
            .padding(.horizontal, 18)
            // 落地前先不画有内容的时间线：否则长对话含表格排版时会先看到半空再被拉到底。
            .opacity(transcriptLanded || store.timelineGroups.isEmpty ? 1 : 0)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .scrollPosition($transcriptPosition)
        .defaultScrollAnchor(debugScrollToTop ? .top : .bottom, for: .initialOffset)
        .defaultScrollAnchor(pinsBottomOnSizeChanges ? .bottom : nil, for: .sizeChanges)
        .defaultScrollAnchor(.top, for: .alignment)
        .onAppear {
            followsLatest = !debugScrollToTop && historyWindow == nil
            isReadingWithGesture = false
            if store.activeSession?.id == sessionID && !store.timelineGroups.isEmpty && historyWindow == nil {
                visibleGroupLimit = CodeSessionTranscriptContent.initialVisibleGroupCount(for: store.timelineGroups)
            }
        }
        .contentMargins(
            .top, ClaudeTranscriptLayout.contentTop(topInset: topInset, showsSearchBar: showsSearchBar),
            for: .scrollContent
        )
        .scrollDismissesKeyboard(.interactively)
        .simultaneousGesture(
            TapGesture().onEnded {
                if isComposerFocused { isComposerFocused = false }
            }
        )
        .onScrollGeometryChange(for: TranscriptScrollMetrics.self) { geometry in
            let contentBottom = geometry.contentSize.height + geometry.contentInsets.bottom
            let distanceToBottom = contentBottom - geometry.visibleRect.maxY
            return TranscriptScrollMetrics(
                awayFromBottom: distanceToBottom > 40,
                needsBottomPin: distanceToBottom > 6,
                contentBottomBucket: Int(contentBottom.rounded())
            )
        } action: { oldValue, newValue in
            scrollRuntime.hasMeasuredGeometry = true
            scrollRuntime.needsBottomPin = newValue.needsBottomPin
            if awayFromBottom != newValue.awayFromBottom {
                awayFromBottom = newValue.awayFromBottom
            }
            if isReadingWithGesture {
                let nextFollows = !newValue.awayFromBottom && !hasHiddenNewer
                if followsLatest != nextFollows { followsLatest = nextFollows }
            } else if oldValue.contentBottomBucket != newValue.contentBottomBucket,
                      newValue.needsBottomPin,
                      scrollRuntime.landing == nil,
                      pinsBottomOnSizeChanges,
                      (!transcriptLanded || session?.running == true) {
                // 仅在首次落地前或流式输出阶段手动贴底；已落地后的图片/表格异步解码交由系统 defaultScrollAnchor(.bottom, for: .sizeChanges) 稳定锚定，避免反复拉扯产生弹跳。
                scrollToBottomImmediately(proxy)
            }
        }
        .onScrollPhaseChange { _, phase in
            switch phase {
            case .interacting, .decelerating:
                if !isReadingWithGesture {
                    scrollRuntime.navigationRevision &+= 1
                    holdVisibleHistory()
                }
                isReadingWithGesture = true
                followsLatest = false
            case .idle:
                if isReadingWithGesture {
                    followsLatest = !awayFromBottom && !hasHiddenNewer
                    if followsLatest && autoScrollEnabled { resumeLatestWindow() }
                }
                isReadingWithGesture = false
            default: break
            }
        }
        .onChange(of: autoScrollEnabled) { _, enabled in
            if !enabled {
                transcriptPosition = ScrollPosition()
                holdVisibleHistory()
            } else if !awayFromBottom && !hasHiddenNewer && !isReadingWithGesture {
                followsLatest = true
                resumeLatestWindow()
            }
        }
        .onChange(of: isComposerFocused) { _, focused in
            // 键盘弹出时视口变矮，不补一次贴底就会停在半空（甚至整页空）。
            guard focused, autoScrollEnabled, pinsBottomOnSizeChanges else { return }
            Task {
                guard autoScrollEnabled, pinsBottomOnSizeChanges else { return }
                await pinToBottom(proxy)
            }
        }
        .onChange(of: store.timelineGroups.isEmpty) { wasEmpty, isEmpty in
            if wasEmpty && !isEmpty {
                if historyWindow == nil {
                    visibleGroupLimit = CodeSessionTranscriptContent.initialVisibleGroupCount(for: store.timelineGroups)
                }
                if !debugScrollToTop && followsLatest && !isReadingWithGesture {
                    let revision = scrollRuntime.landingRevision
                    Task {
                        guard revision == scrollRuntime.landingRevision, store.activeSession?.id == sessionID else { return }
                        await settleToBottom(proxy)
                        guard revision == scrollRuntime.landingRevision, store.activeSession?.id == sessionID else { return }
                        revealTranscriptImmediately()
                    }
                } else {
                    revealTranscriptImmediately()
                }
            }
        }
        .onChange(of: store.timelineGroups.first?.id) { oldID, newID in
            // 顶部补拉历史或缓存升级为完整时间线时，若用户仍在底部，立即无动画锁底，避免视口被顶飞到最旧消息。
            guard oldID != nil, newID != nil, oldID != newID else { return }
            if historyWindow != nil {
                historyWindow = CodeTranscriptWindow(in: store.timelineGroups, startingAt: visibleGroupRange.lowerBound, fillPage: false)
            }
            guard pinsBottomOnSizeChanges else { return }
            if scrollRuntime.landing == nil && scrollRuntime.needsBottomPin {
                scrollToBottomImmediately(proxy)
            }
        }
        .onChange(of: store.timelineGroups.last?.id) { oldID, newID in
            guard newID != nil, oldID != newID else { return }
            guard autoScrollEnabled, pinsBottomOnSizeChanges, scrollRuntime.landing == nil else { return }
            if transcriptLanded && oldID != nil && session?.running == true {
                withAnimation(reduceMotion ? nil : ClaudeMotion.quick) {
                    proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
                }
            } else if scrollRuntime.needsBottomPin || !transcriptLanded {
                scrollToBottomImmediately(proxy)
            }
        }
        .onChange(of: store.streamScrollTick) { _, _ in
            guard autoScrollEnabled, pinsBottomOnSizeChanges, scrollRuntime.landing == nil else { return }
            let now = Date()
            guard now.timeIntervalSince(scrollRuntime.lastStreamScrollAt) >= 0.09 else { return }
            scrollRuntime.lastStreamScrollAt = now
            scrollToBottomImmediately(proxy)
        }
        .onDisappear { scrollRuntime.cancelLanding() }
        .onChange(of: sessionID) { _, _ in
            scrollRuntime.cancelLanding()
            historyWindow = nil
            visibleGroupLimit = CodeSessionTranscriptContent.initialVisibleGroupCount(for: store.timelineGroups)
            transcriptPosition = ScrollPosition()
            scrollRuntime.hasMeasuredGeometry = false
            scrollRuntime.needsBottomPin = false
            transcriptLanded = debugScrollToTop
            followsLatest = !debugScrollToTop
            awayFromBottom = false
            isReadingWithGesture = false
            showsSearchBar = false
            searchQuery = ""
            searchMatchIndex = 0
            isSearchFocused = false
        }
        .task(id: [sessionID, trimmedSearchQuery]) {
            await observeSearch(needle: trimmedSearchQuery, proxy: proxy)
        }
        .padding(.top, -topInset)
        .overlay(alignment: .top) {
            ClaudeTopHeaderBackdrop(topInset: topInset)
        }
        .overlay(alignment: .top) {
            topHeaderBar
        }
        .overlay(alignment: .top) {
            if showsSearchBar {
                transcriptSearchBar(proxy: proxy)
                    .padding(.top, ClaudeTranscriptLayout.toolbarHeight)
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .background(ClaudePalette.canvas.ignoresSafeArea())
        .safeAreaBar(edge: .bottom, spacing: 0) {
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
                onPreviewImage: { image, title in
                    isComposerFocused = false
                    previewImage = IdentifiablePreviewImage(image: image, title: title)
                },
                onPreviewVideo: { url, title in
                    isComposerFocused = false
                    previewVideo = IdentifiablePreviewVideo(url: url, title: title)
                },
                onSubmitted: {
                    guard autoScrollEnabled else { return }
                    if historyWindow != nil { showLatest(proxy, animated: false) }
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
            guard !Task.isCancelled else { return }
            revealTranscriptImmediately()
        }
        .coordinateSpace(name: "claude-chat")
        .overlay {
            if (awayFromBottom || hasHiddenNewer) && footerTop > 31 {
                GeometryReader { geometry in
                    jumpToLatestButton(proxy).position(x: geometry.size.width / 2, y: footerTop - 31)
                }
            }
        }
        .task(id: sessionID) {
            historyWindow = nil
            let hasCache = store.prepareSessionCache(sessionID)
            let targetLimit = CodeSessionTranscriptContent.initialVisibleGroupCount(for: store.timelineGroups)
            if visibleGroupLimit != targetLimit {
                visibleGroupLimit = targetLimit
            }
            transcriptLanded = debugScrollToTop
            followsLatest = !debugScrollToTop
            isReadingWithGesture = false
            if hasCache && !debugScrollToTop {
                await settleToBottom(proxy)
                guard !Task.isCancelled else { return }
                revealTranscriptImmediately()
                await waitForPushTransition?()
                guard !Task.isCancelled else { return }
            }
            await store.openSession(sessionID, beforeCommit: hasCache ? nil : waitForPushTransition)
            guard !Task.isCancelled else { return }
            if historyWindow == nil {
                let updatedLimit = CodeSessionTranscriptContent.initialVisibleGroupCount(for: store.timelineGroups)
                if visibleGroupLimit != updatedLimit {
                    visibleGroupLimit = updatedLimit
                }
            }
            if pinsBottomOnSizeChanges {
                if !transcriptLanded || awayFromBottom {
                    await settleToBottom(proxy)
                } else if scrollRuntime.needsBottomPin {
                    scrollToBottomImmediately(proxy)
                }
            }
            revealTranscriptImmediately()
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
            if !Task.isCancelled, store.timeline.contains(where: { $0.scheduledTaskId != nil }) {
                await store.observeScheduledTasks(reportErrors: false)
            }
        }
        }
    }

    /// 禁用隐式/继承转场动画的瞬时贴底，避免 pushPage 的 0.3s 动画把贴底拖成可见跳动。
    private func scrollToBottomImmediately(_ proxy: ScrollViewProxy) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
            if autoScrollEnabled && transcriptPosition.edge != .bottom {
                transcriptPosition.scrollTo(edge: .bottom)
            }
        }
    }

    private func revealTranscriptImmediately() {
        if !autoScrollEnabled { holdVisibleHistory() }
        guard !transcriptLanded else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            transcriptLanded = true
        }
    }

    @ViewBuilder
    private func transcriptSearchBar(proxy: ScrollViewProxy) -> some View {
        let buttonSize = ClaudeTranscriptLayout.searchButtonSize
        let matches = searchResults.hits
        let hasMatches = !matches.isEmpty
        let displayIndex = hasMatches ? (min(max(0, searchMatchIndex), matches.count - 1) + 1) : 0

        HStack(spacing: 8) {
            Image("ClaudeIconSearch")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 15, height: 15)
                .foregroundStyle(ClaudePalette.secondaryInk)

            TextField("查找已加载的内容…", text: $searchQuery)
                .font(BoardFont.sans(14))
                .foregroundStyle(ClaudePalette.ink)
                .focused($isSearchFocused)
                .onAppear { isSearchFocused = true }
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit {
                    guard hasMatches else { return }
                    let next = (searchMatchIndex - 1 + matches.count) % matches.count
                    searchMatchIndex = next
                    jumpToSearchMatch(at: next, matches: matches, proxy: proxy)
                }

            if isSearching {
                ProgressView().controlSize(.mini)
            } else if !trimmedSearchQuery.isEmpty {
                Text("\(displayIndex)/\(matches.count)")
                    .font(BoardFont.mono(11.5))
                    .foregroundStyle(hasMatches ? ClaudePalette.secondaryInk : ClaudePalette.tertiaryInk)
                    .monospacedDigit()
            }

            HStack(spacing: 0) {
                Button {
                    guard hasMatches else { return }
                    ClaudeHaptics.impact()
                    let prev = (searchMatchIndex - 1 + matches.count) % matches.count
                    searchMatchIndex = prev
                    jumpToSearchMatch(at: prev, matches: matches, proxy: proxy)
                } label: {
                    ClaudeGlyph.up.sized(13)
                        .foregroundStyle(hasMatches ? ClaudePalette.ink : ClaudePalette.tertiaryInk)
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!hasMatches)
                .accessibilityLabel("上一条匹配")

                Button {
                    guard hasMatches else { return }
                    ClaudeHaptics.impact()
                    let next = (searchMatchIndex + 1) % matches.count
                    searchMatchIndex = next
                    jumpToSearchMatch(at: next, matches: matches, proxy: proxy)
                } label: {
                    ClaudeGlyph.down.sized(13)
                        .foregroundStyle(hasMatches ? ClaudePalette.ink : ClaudePalette.tertiaryInk)
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!hasMatches)
                .accessibilityLabel("下一条匹配")
            }

            Button {
                ClaudeHaptics.impact()
                isSearchFocused = false
                withAnimation(reduceMotion ? nil : ClaudeMotion.snappy) {
                    showsSearchBar = false
                    searchQuery = ""
                    searchMatchIndex = 0
                }
            } label: {
                Image("ClaudeIconClose")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 14, height: 14)
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .frame(width: buttonSize, height: buttonSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭查找")
        }
        .padding(.leading, 12)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private func observeSearch(needle: String, proxy: ScrollViewProxy) async {
        searchResults = CodeTranscriptSearch()
        searchMatchIndex = 0
        isSearching = !needle.isEmpty
        guard !needle.isEmpty else { return }
        // 串行合并连续的流式变更，避免每个增量都取消还没完成的首次检索。
        let changes = Observations { [store] in store.timelineGroups.count }
        let navigation = scrollRuntime.navigationRevision
        var previous = CodeTranscriptSearch()
        do {
            for await _ in changes {
                try await Task.sleep(for: .milliseconds(140))
                guard store.activeSession?.id == sessionID else { continue }
                let revision = store.searchHistoryRevision
                let result = try await previous.updated(for: needle, groups: store.timelineGroups, historyRevision: revision)
                guard !Task.isCancelled, trimmedSearchQuery == needle, store.activeSession?.id == sessionID else { return }
                guard revision == store.searchHistoryRevision else { continue }
                previous = result
                let first = isSearching
                isSearching = false
                guard result.hits != searchResults.hits else { continue }
                let selectedID = activeSearchGroupID
                searchResults = result
                searchMatchIndex = result.hits.firstIndex { $0.id == selectedID } ?? max(0, result.hits.count - 1)
                if first && !isReadingWithGesture && navigation == scrollRuntime.navigationRevision {
                    jumpToSearchMatch(at: searchMatchIndex, matches: result.hits, proxy: proxy)
                }
            }
        } catch { /* 关闭查找、切换会话或输入新关键词时取消旧检索。 */ }
    }

    private func jumpToSearchMatch(at index: Int, matches: [CodeTranscriptSearch.Hit], proxy: ScrollViewProxy) {
        guard matches.indices.contains(index) else { return }
        let target = matches[index]
        let groups = store.timelineGroups
        let hint = target.offset
        let offset = groups.indices.contains(hint) && groups[hint].id == target.id
            ? hint : groups.firstIndex { $0.id == target.id }
        guard let offset else { return }
        scrollRuntime.navigationRevision &+= 1
        let navigation = scrollRuntime.navigationRevision
        transcriptPosition = ScrollPosition()
        followsLatest = false
        isReadingWithGesture = false
        historyWindow = CodeTranscriptWindow(in: groups, startingAt: offset - CodeTranscriptWindow.step)
        Task {
            await Task.yield()
            guard store.activeSession?.id == sessionID, scrollRuntime.navigationRevision == navigation,
                  activeSearchGroupID == target.id, showsSearchBar else { return }
            withAnimation(reduceMotion ? nil : ClaudeMotion.snappy) {
                proxy.scrollTo(target.id, anchor: .center)
            }
        }
    }

    private func pageHistory(older: Bool, proxy: ScrollViewProxy) {
        let range = visibleGroupRange
        let anchor = older ? range.first : range.last
        guard let anchor else { return }
        let anchorID = store.timelineGroups[anchor].id
        scrollRuntime.navigationRevision &+= 1
        let navigation = scrollRuntime.navigationRevision
        transcriptPosition = ScrollPosition()
        followsLatest = false
        isReadingWithGesture = false
        Task {
            if older && range.lowerBound == 0 { await store.loadOlderHistory() }
            guard !Task.isCancelled, store.activeSession?.id == sessionID, scrollRuntime.navigationRevision == navigation,
                  !isReadingWithGesture, let offset = store.timelineGroups.firstIndex(where: { $0.id == anchorID }) else { return }
            let first = offset - CodeTranscriptWindow.step + (older ? 0 : 1)
            historyWindow = CodeTranscriptWindow(in: store.timelineGroups, startingAt: first)
            await Task.yield()
            guard scrollRuntime.navigationRevision == navigation, store.activeSession?.id == sessionID else { return }
            proxy.scrollTo(anchorID, anchor: older ? .top : .bottom)
        }
    }

    /// 等待表格/输入区布局与滚动几何真正贴底后再显露内容。
    private func settleToBottom(_ proxy: ScrollViewProxy) async {
        guard !debugScrollToTop else { return }
        // 首批消息和 openSession 完成可能在同一帧到达，共用一次定位。
        if let landing = scrollRuntime.landing {
            await landing.value
            return
        }
        let revision = scrollRuntime.landingRevision
        let navigation = scrollRuntime.navigationRevision
        let landing = Task { @MainActor in
            for attempt in 0..<6 {
                await Task.yield()
                guard !Task.isCancelled, navigation == scrollRuntime.navigationRevision,
                      followsLatest, !isReadingWithGesture else { return }
                if scrollRuntime.hasMeasuredGeometry && !awayFromBottom && !scrollRuntime.needsBottomPin {
                    return
                }
                scrollToBottomImmediately(proxy)
                if attempt < 5 {
                    try? await Task.sleep(nanoseconds: attempt == 0 ? 35_000_000 : 45_000_000)
                }
            }
        }
        scrollRuntime.landing = landing
        await landing.value
        if revision == scrollRuntime.landingRevision { scrollRuntime.landing = nil }
    }

    /// 用户主动回到底部或键盘弹出贴底；不手动覆写 awayFromBottom，由 onScrollGeometryChange 单一真源同步按钮显示状态。
    private func pinToBottom(_ proxy: ScrollViewProxy, animated: Bool = false) async {
        guard !debugScrollToTop else { return }
        followsLatest = true
        isReadingWithGesture = false
        if animated && !reduceMotion {
            withAnimation(ClaudeMotion.quick) {
                proxy.scrollTo(CodeSessionTranscriptContent.bottomAnchor, anchor: .bottom)
            }
            try? await Task.sleep(nanoseconds: 260_000_000)
        } else {
            scrollToBottomImmediately(proxy)
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        for _ in 0..<3 {
            guard !Task.isCancelled, followsLatest, !isReadingWithGesture else { return }
            guard awayFromBottom else { return }
            scrollToBottomImmediately(proxy)
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }



    var body: some View {
        chatWithPreviews
            // 顶栏、消息和底部输入区共同位于遮罩下方，完成提示不拦截触摸。
            .overlay(alignment: .top) {
                if let text = (store.isRunningGitAction ? store.gitActionProgress : nil) ?? gitToastMessage {
                    CodeActionLoadingOverlay(
                        statusText: text,
                        topPadding: ClaudeTranscriptLayout.toolbarHeight * (showsSearchBar ? 2 : 1),
                        isBusy: store.isRunningGitAction
                    )
                }
            }
            .statusBarHidden(false)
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
                            if item.isTodoListItem, let steps = item.todoSteps, !steps.isEmpty {
                                CodeTodoStepsCard(steps: steps)
                            } else if item.isTodoListItem {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("任务清单")
                                        .font(BoardFont.sans(12, weight: .semibold))
                                        .foregroundStyle(ClaudePalette.secondaryInk)
                                    ClaudeMarkdownView(text: item.thinking, fileRoot: session?.cwd, fontScale: conversationFontScale).equatable()
                                }
                            } else {
                                VStack(alignment: .leading, spacing: 6) {
                                    ClaudeMarkdownView(text: item.thinking, fileRoot: session?.cwd, fontScale: conversationFontScale).equatable()
                                    if item.isContentOmitted {
                                        Button {
                                            Task { _ = await store.hydrateOmittedTurnItem(itemId: item.id) }
                                        } label: {
                                            Label("加载完整思考过程", systemImage: "arrow.down.circle")
                                                .font(BoardFont.sans(12, weight: .medium))
                                                .foregroundStyle(BoardTheme.accent)
                                        }
                                        .buttonStyle(.plain)
                                        .task(id: item.id) {
                                            _ = await store.hydrateOmittedTurnItem(itemId: item.id)
                                        }
                                    }
                                }
                            }
                        }
                        if item.role == "assistant",
                           !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           !visibleIDs.contains(item.id) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("过程播报")
                                    .font(BoardFont.sans(12, weight: .semibold))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                                ClaudeMarkdownView(text: item.text, fileRoot: session?.cwd, fontScale: conversationFontScale).equatable()
                            }
                        }
                        if let tool = item.toolCall {
                            CodeToolCardView(
                                tool: tool,
                                viewedImages: item.viewedImages,
                                sessionID: sessionID,
                                itemID: item.id,
                                onHydrateOmitted: {
                                    _ = await store.hydrateOmittedTurnItem(itemId: item.id)
                                },
                                onOpenThread: { targetId in
                                    activityID = nil
                                    if let onOpenSession {
                                        onOpenSession(targetId)
                                    } else {
                                        Task { await store.openSession(targetId) }
                                    }
                                }
                            )
                        } else if let viewedImages = item.viewedImages, !viewedImages.isEmpty {
                            CodeViewedImagesStrip(images: viewedImages, title: "查看了图片")
                        }
                    }
                } else {
                    Text("正在处理…")
                        .font(BoardFont.sans(16))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
            }
            .presentationDetents(ClaudeResponseDetailsKind.thinking.detents)
            .presentationCornerRadius(ClaudeRadius.sheet)
            .presentationDragIndicator(.hidden)
            .presentationBackground(ClaudePalette.canvas)
        }
        .sheet(isPresented: $showsModelPicker) {
            CodeModelSelectionSheet(
                store: store,
                modelID: session?.model,
                thinking: rawThinkingLevel,
                modelOptions: session?.modelOptions ?? [:],
                requiresImages: modelPickerRequiresImages,
                projectID: session?.projectId,
                engine: session?.engine,
                runtimeMode: session?.runtimeMode,
                availableRuntimeModes: session?.readOnly == true ? [] : store.availableRuntimeModes,
                interactionMode: session?.interactionMode,
                availableInteractionModes: session?.readOnly == true ? [] : store.availableInteractionModes,
                onSelectRuntimeMode: { mode in
                    Task { await store.updateRuntimeMode(mode) }
                },
                onSelectInteractionMode: { mode in
                    Task { await store.updateInteractionMode(mode) }
                }
            ) { modelID, level, options in
                updateSessionConfig(model: modelID, thinking: level ?? "", modelOptions: options)
            }
        }
        .sheet(isPresented: $showsCustomSnooze) {
            CodeSnoozeCustomSheet { targetDate in
                Task { try? await store.organizeSession(id: sessionID, action: "snooze", snoozedUntil: targetDate) }
            }
        }
        .sheet(isPresented: $showsGitControls) {
            CodeGitControlsSheet(store: store) {
                showsDiff = true
            }
        }
        .alert("提交并推送", isPresented: $showsQuickCommitPushAlert) {
            TextField("提交说明（留空由 T3 自动生成）", text: $quickCommitMessageDraft)
            Button("取消", role: .cancel) {}
            Button("提交并推送") {
                runQuickCommitPush(commitMessage: quickCommitMessageDraft)
            }
        } message: {
            Text("将当前工作区全部改动提交并推送。填写说明可跳过自动生成；切后台/锁屏期间仅尽力保活约 30 秒。")
        }
        .alert(
            "提交并推送失败",
            isPresented: Binding(
                get: { gitErrorMessage != nil },
                set: { if !$0 { gitErrorMessage = nil } }
            )
        ) {
            Button("知道了", role: .cancel) { gitErrorMessage = nil }
        } message: {
            Text(gitErrorMessage ?? "")
        }
        .task(id: session?.cwd) {
            guard let cwd = session?.cwd, !cwd.isEmpty else { return }
            await store.refreshActiveVcsStatus(localOnly: true)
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
            .presentationCornerRadius(ClaudeRadius.sheet)
            .presentationDragIndicator(.hidden)
            .presentationBackground(ClaudePalette.canvas)
        }
        .sheet(isPresented: $showsDiff) {
            CodeDiffSheet(store: store)
                .presentationCornerRadius(ClaudeRadius.sheet)
        }
        .sheet(isPresented: $showsScheduledTasks) {
            CodeScheduledTasksSheet(store: store)
                .presentationCornerRadius(ClaudeRadius.sheet)
        }
        .sheet(isPresented: $showsSubagents) {
            CodeSubagentsSheet(
                store: store,
                parentSessionID: sessionID,
                onSelect: { sid in
                    showsSubagents = false
                    if let onOpenSession {
                        onOpenSession(sid)
                    } else {
                        Task { await store.openSession(sid) }
                    }
                }
            )
            .presentationDetents([.medium, .large])
            .presentationCornerRadius(ClaudeRadius.sheet)
            .presentationDragIndicator(.visible)
            .presentationBackground(ClaudePalette.canvas)
        }
    }

    /// 提示与预览层。
    private var chatWithPreviews: some View {
        chatWithSheets
        .sheet(item: $sharingText) { target in
            ClaudeMessageShare(text: target.text)
        }
        .sheet(item: $selectingText) { target in
            NavigationStack {
                ClaudeSelectableMessage(text: target.text, fontSize: ClaudeChatTypography.bodySize)
                    .background(ClaudePalette.canvas)
                    .navigationTitle("选择文本")
                    .navigationBarTitleDisplayMode(.inline)
                    .appSheetNavigationInset()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { selectingText = nil }
                        }
                    }
            }
            .presentationCornerRadius(ClaudeRadius.sheet)
        }
        .environment(\.openURL, OpenURLAction { url in
            if let targetThreadId = ClaudePathLinker.threadID(from: url) {
                isComposerFocused = false
                if let onOpenSession {
                    onOpenSession(targetThreadId)
                } else {
                    Task { await store.openSession(targetThreadId) }
                }
                return .handled
            }
            if let ctx = ClaudePathLinker.contextLink(from: url) {
                isComposerFocused = false
                handleContextLink(kind: ctx.kind, id: ctx.id)
                return .handled
            }
            if let path = ClaudePathLinker.path(from: url, root: session?.cwd) {
                isComposerFocused = false
                previewPath = IdentifiableMacFilePath(path: path)
                return .handled
            }
            return .systemAction
        })
        // 独立挂载到背景层，避免与同层级多组 .sheet 互相吞掉弹窗。
        .background {
            Color.clear
                .sheet(item: $previewPath) { target in
                    let version = store.configurationVersion
                    let root = session?.readOnly == true ? nil : session?.cwd
                    MacFilePreviewSheet(path: target.path, quoteRoot: root) { quote in
                        guard let root, store.activeSession?.cwd == root else { return false }
                        return store.addFileQuote(quote, sessionID: sessionID, version: version)
                    }
                    .presentationCornerRadius(ClaudeRadius.sheet)
                    .presentationDragIndicator(.visible)
                }
        }
        .onChange(of: store.configurationVersion) { _, _ in previewPath = nil }
        .background {
            Color.clear
                .fullScreenCover(item: $previewImage) { item in
                    FullscreenImageViewer(image: item.image, title: item.title) {
                        previewImage = nil
                    }
                }
        }
        .background {
            Color.clear
                .fullScreenCover(item: $previewVideo) { item in
                    FullscreenVideoViewer(url: item.url, title: item.title) {
                        previewVideo = nil
                    }
                }
        }
        .background {
            Color.clear
                .quickLookPreview($previewFileURL)
        }
        .onChange(of: previewFileURL) { _, newURL in
            if newURL != nil {
                isComposerFocused = false
            }
        }
        .onChange(of: previewImage?.id) { _, newID in
            if newID != nil {
                isComposerFocused = false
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
                        if session?.isSubagent == true {
                            Text("子代理")
                                .font(BoardFont.sans(10, weight: .semibold))
                                .foregroundStyle(BoardTheme.accent)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(BoardTheme.accent.opacity(0.12), in: Capsule())
                        }
                        // 与 T3 一致：副标题是「项目 · 分支」，模型放进模型菜单。
                        Text(session?.projectName ?? session?.engineDisplayName ?? "T3")
                        if let branch = session?.gitBranch, !branch.isEmpty {
                            Text("· \(branch)")
                        }
                        if !subagents.isEmpty {
                            let runningCount = subagents.filter { $0.running || $0.listStatus == "working" || $0.listStatus == "preparing" }.count
                            Button {
                                ClaudeHaptics.impact()
                                isComposerFocused = false
                                showsSubagents = true
                            } label: {
                                HStack(spacing: 3) {
                                    if runningCount > 0 {
                                        Circle()
                                            .fill(BoardTheme.accent)
                                            .frame(width: 5, height: 5)
                                    }
                                    Text("\(subagents.count) 子代理")
                                }
                                .font(BoardFont.sans(10.5, weight: .medium))
                                .foregroundStyle(runningCount > 0 ? BoardTheme.accent : ClaudePalette.ink)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(
                                    (runningCount > 0 ? BoardTheme.accent.opacity(0.12) : ClaudePalette.surface),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().stroke(
                                        runningCount > 0 ? BoardTheme.accent.opacity(0.28) : ClaudePalette.border,
                                        lineWidth: 0.5
                                    )
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("查看 \(subagents.count) 个子代理")
                        }
                    }
                    .font(BoardFont.mono(10.5))
                    .foregroundStyle(ClaudePalette.tertiaryInk)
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

    private var gitBranchMenuHeader: String {
        let branch = store.activeVcsStatus?.branchLabel ?? session?.gitBranch ?? "Git"
        if let vcs = store.activeVcsStatus {
            return "\(branch) · \(vcs.compactMenuSubtitle)"
        }
        if let s = session {
            let stats = store.workingTreeStats[s.cwd]
            let added = stats?.added ?? s.gitAdded
            let removed = stats?.removed ?? s.gitRemoved
            if (added + removed) > 0 {
                return "\(branch) · +\(added) −\(removed)"
            }
        }
        return branch
    }

    @ViewBuilder
    private var sessionMenu: some View {
        Button {
            ClaudeHaptics.impact()
            isComposerFocused = false
            showsSearchBar = true
            isSearchFocused = true
        } label: {
            Label("在会话中查找", image: "ClaudeIconSearch")
        }
        .disabled(store.timelineGroups.isEmpty)

        // MARK: T3 稍后处理 & 搞定
        if session?.readOnly != true {
            Section {
                Menu {
                    let now = Date()
                    let oneHour = CodeSnoozePreset.oneHour(from: now)
                    let threeHours = CodeSnoozePreset.threeHours(from: now)
                    let tomorrow = CodeSnoozePreset.tomorrowMorning(from: now)
                    let nextWeek = CodeSnoozePreset.nextMondayMorning(from: now)

                    Button {
                        ClaudeHaptics.impact()
                        Task { try? await store.organizeSession(id: sessionID, action: "snooze", snoozedUntil: oneHour) }
                    } label: {
                        Text("1 小时后")
                        Text(CodeSnoozePreset.timeLabel(oneHour))
                    }

                    Button {
                        ClaudeHaptics.impact()
                        Task { try? await store.organizeSession(id: sessionID, action: "snooze", snoozedUntil: threeHours) }
                    } label: {
                        Text("3 小时后")
                        Text(CodeSnoozePreset.timeLabel(threeHours))
                    }

                    Button {
                        ClaudeHaptics.impact()
                        Task { try? await store.organizeSession(id: sessionID, action: "snooze", snoozedUntil: tomorrow) }
                    } label: {
                        Text("明天")
                        Text(CodeSnoozePreset.timeLabel(tomorrow))
                    }

                    Button {
                        ClaudeHaptics.impact()
                        Task { try? await store.organizeSession(id: sessionID, action: "snooze", snoozedUntil: nextWeek) }
                    } label: {
                        Text("下周")
                        Text(CodeSnoozePreset.weekdayTimeLabel(nextWeek))
                    }

                    Button {
                        ClaudeHaptics.impact()
                        Task {
                            try? await store.organizeSession(
                                id: sessionID,
                                action: "snooze",
                                snoozedUntilISO: CodeSnoozePreset.indefiniteISO
                            )
                        }
                    } label: {
                        Text("无限期")
                    }

                    Button {
                        ClaudeHaptics.impact()
                        isComposerFocused = false
                        showsCustomSnooze = true
                    } label: {
                        Text("自定义...")
                    }

                    if session?.snoozedUntil != nil {
                        Divider()
                        Button {
                            ClaudeHaptics.impact()
                            Task { try? await store.organizeSession(id: sessionID, action: "unsnooze") }
                        } label: {
                            Label("取消推迟", image: "ClaudeIconNotifications")
                        }
                    }
                } label: {
                    Label("推迟至", image: "ClaudeIconHistory")
                }

                Button {
                    ClaudeHaptics.impact()
                    Task { await store.toggleCurrentSessionSettled() }
                } label: {
                    Label(
                        session?.settled == true ? "取消搞定" : "搞定",
                        image: "ClaudeIconCheck"
                    )
                }
            }
        }

        // MARK: T3 Git 控件 & 工作区文件（不含终端）
        Section {
            Menu {
                Section("Git 控件") {
                    Button {} label: {
                        Label(gitBranchMenuHeader, image: "ClaudeIconBranch")
                    }
                    .disabled(true)

                    Button {
                        ClaudeHaptics.impact()
                        isComposerFocused = false
                        isSearchFocused = false
                        quickCommitMessageDraft = ""
                        showsQuickCommitPushAlert = true
                    } label: {
                        Label("提交并推送", image: "ClaudeIconSend")
                    }
                    .disabled(store.isRunningGitAction || store.activeVcsStatus?.isRepo == false)

                    Button {
                        ClaudeHaptics.impact()
                        isComposerFocused = false
                        showsDiff = true
                    } label: {
                        Label {
                            Text("查看更改")
                            Text("轮次差异和工作树更改")
                        } icon: {
                            Image("ClaudeIconChat")
                        }
                    }

                    Button {
                        ClaudeHaptics.impact()
                        isComposerFocused = false
                        showsGitControls = true
                    } label: {
                        Label {
                            Text("更多")
                            Text("提交、文件、分支")
                        } icon: {
                            Image("ClaudeIconMore")
                        }
                    }
                }
            } label: {
                Label("Git 控件", image: "ClaudeIconBranch")
            }

            if let cwd = session?.cwd, !cwd.isEmpty {
                Button {
                    ClaudeHaptics.impact()
                    isComposerFocused = false
                    previewPath = IdentifiableMacFilePath(path: cwd)
                } label: {
                    Label("浏览工作区文件", image: "ClaudeIconFolder")
                }
            }
        }

        if !subagents.isEmpty || session?.running == true {
            Section {
                if !subagents.isEmpty {
                    Button {
                        ClaudeHaptics.impact()
                        isComposerFocused = false
                        showsSubagents = true
                    } label: {
                        Label("子代理（\(subagents.count)）", image: "ClaudeIconBranch")
                    }
                }

                if session?.running == true {
                    Button(role: .destructive) {
                        Task { await store.forceStopActiveTurn() }
                    } label: {
                        Label("强制停止进程", image: "CodeMenuStop")
                    }
                }
            }
        }
    }

    private var currentModel: CodeModelOption? {
        store.model(session?.model, engine: session?.engine)
    }

    private var rawThinkingLevel: String? {
        session?.thinkingLevel ?? currentModel?.defaultThinking
    }

    private var composerThinkingLabel: String {
        let base: String = {
            if let model = currentModel {
                if let label = model.reasoningDisplayLabel(for: rawThinkingLevel) {
                    return label
                }
                return model.reasoningChoices.isEmpty ? "" : "默认"
            }
            if let raw = rawThinkingLevel?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return CodeThinkingDisplay.label(id: raw)
            }
            return ""
        }()
        if session?.interactionMode == "plan" {
            return base.isEmpty ? "Plan" : "\(base) · Plan"
        }
        return base
    }

    private func updateSessionConfig(
        model: String? = nil,
        thinking: String? = nil,
        modelOptions: [String: CodeJSONValue]? = nil,
        title: String? = nil
    ) {
        guard !isUpdatingConfig, store.activeSession?.id == sessionID else { return }
        isUpdatingConfig = true
        Task {
            defer { isUpdatingConfig = false }
            await store.updateConfig(model: model, thinkingLevel: thinking, modelOptions: modelOptions, title: title)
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

    private func showLatest(_ proxy: ScrollViewProxy, animated: Bool) {
        scrollRuntime.navigationRevision &+= 1
        let changedWindow = historyWindow != nil
        if changedWindow {
            historyWindow = nil
            visibleGroupLimit = CodeSessionTranscriptContent.initialVisibleGroupCount(for: store.timelineGroups)
        }
        isReadingWithGesture = false
        followsLatest = true
        Task {
            if changedWindow { await Task.yield() }
            guard store.activeSession?.id == sessionID, followsLatest, !isReadingWithGesture else { return }
            await pinToBottom(proxy, animated: animated && !changedWindow)
            if !autoScrollEnabled && store.activeSession?.id == sessionID { holdVisibleHistory() }
        }
    }

    private func jumpToLatestButton(_ proxy: ScrollViewProxy) -> some View {
        ClaudeCircleIconButton(accessibilityLabel: "回到底部", size: 38, hitSize: 48) {
            ClaudeHaptics.impact()
            showLatest(proxy, animated: true)
        } label: {
            ClaudeGlyph.down.sized(ClaudeGlyph.Size.control).foregroundStyle(ClaudePalette.iconInk)
        }
    }

    private func runQuickCommitPush(commitMessage: String) {
        gitToastTask?.cancel()
        gitToastMessage = nil
        gitErrorMessage = nil
        Task {
            do {
                let outcome = try await store.runGitAction(.commitPush, commitMessage: commitMessage)
                gitToastMessage = outcome.summary
                gitToastTask = Task {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard !Task.isCancelled else { return }
                    gitToastMessage = nil
                }
            } catch is CancellationError {
            } catch {
                gitErrorMessage = error.localizedDescription
            }
        }
    }

    private func handleContextLink(kind: String, id: String) {
        let allRecords = store.timeline.flatMap { $0.contextRecords ?? [] }
        let matched = allRecords.first { $0.contextId == id && ($0.kind == kind || kind.isEmpty) }
            ?? allRecords.first { $0.contextId == id }
        if let threadId = matched?.threadId ?? (kind == "thread" ? id : nil), !threadId.isEmpty {
            if let onOpenSession {
                onOpenSession(threadId)
            } else {
                Task { await store.openSession(threadId) }
            }
            return
        }
        if let filePath = matched?.filePath, !filePath.isEmpty {
            let resolved: String
            if filePath.hasPrefix("/") || filePath.hasPrefix("~") {
                resolved = filePath
            } else if let root = session?.cwd, !root.isEmpty {
                resolved = (root as NSString).appendingPathComponent(filePath)
            } else {
                resolved = filePath
            }
            previewPath = IdentifiableMacFilePath(path: resolved)
            return
        }
        if let attachmentId = matched?.attachmentId ?? (kind == "image" ? id : nil), !attachmentId.isEmpty {
            Task {
                if let data = try? await T3CodeBackend.shared.attachmentData(
                    attachmentId: attachmentId,
                    fileName: matched?.label ?? "attachment.png",
                    mimeType: "image/png"
                ), let img = UIImage(data: data) {
                    previewImage = IdentifiablePreviewImage(image: img, title: matched?.label ?? "图片")
                } else if let url = await store.attachmentFileURL(id: attachmentId, name: matched?.label ?? "context") {
                    previewFileURL = url
                }
            }
            return
        }
        if let snippet = matched?.snippet, !snippet.isEmpty {
            let header = [matched?.label, matched?.rangeLabel].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            selectingText = IdentifiableCodeText(text: header.isEmpty ? snippet : "\(header)\n\n\(snippet)")
        }
    }
}

private struct CodeSubagentsSheet: View {
    let store: CodeStore
    let parentSessionID: String
    let onSelect: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    private var subagents: [CodeSessionSummary] {
        store.subagents(for: parentSessionID)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 10) {
                    if subagents.isEmpty {
                        ClaudeEmptyStateView(
                            icon: .code,
                            title: "当前会话暂无子代理",
                            message: "主会话派生子代理后，会在这里实时显示进度并支持点击进入。",
                            style: .plain
                        )
                        .padding(.top, 24)
                    } else {
                        ForEach(subagents) { subagent in
                            Button {
                                ClaudeHaptics.impact()
                                onSelect(subagent.id)
                            } label: {
                                subagentRow(subagent)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .navigationTitle("子代理（\(subagents.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .appSheetNavigationInset()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(ClaudePalette.ink)
                }
            }
        }
    }

    private func subagentRow(_ subagent: CodeSessionSummary) -> some View {
        let isRunning = subagent.running || subagent.listStatus == "working" || subagent.listStatus == "preparing"
        let isFailed = subagent.listStatus == "failed" || subagent.listStatus == "error"
        let isError = isFailed || subagent.listStatus == "limited"
        let statusTint: Color = isRunning ? BoardTheme.accent : (isError ? ClaudePalette.claudeCoral : ClaudePalette.statusGreen)
        let statusText: String = isRunning ? "运行中" : (subagent.listStatus == "limited" ? "已达限额" : (isFailed ? "异常" : "已完成"))

        return HStack(spacing: 12) {
            CodeHarnessIcon(engine: subagent.engine, driver: subagent.engineDriver)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(BoardFont.mixedSans(subagent.title.isEmpty ? "子代理任务" : subagent.title, size: 15, weight: .semibold))
                        .font(BoardFont.sans(15, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(statusTint)
                            .frame(width: 6, height: 6)
                        Text(statusText)
                            .font(BoardFont.sans(11, weight: .medium))
                            .foregroundStyle(statusTint)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(statusTint.opacity(0.11), in: Capsule())
                }
                if !subagent.preview.isEmpty {
                    Text(subagent.preview)
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineLimit(2)
                }
                HStack(spacing: 6) {
                    if let model = subagent.model, !model.isEmpty {
                        Text(model)
                            .lineLimit(1)
                    }
                    if let timeLabel = Self.relativeTimeLabel(subagent.updatedAt) {
                        if let model = subagent.model, !model.isEmpty {
                            Text("·")
                                .foregroundStyle(ClaudePalette.placeholderInk)
                        }
                        Text(timeLabel)
                    }
                }
                .font(BoardFont.mono(11))
                .foregroundStyle(ClaudePalette.secondaryInk)
            }
            ClaudeGlyph.chevron.sized(11)
                .foregroundStyle(ClaudePalette.placeholderInk)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(ClaudePalette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(ClaudePalette.border, lineWidth: 0.5)
        )
    }

    private static func relativeTimeLabel(_ raw: String) -> String? {
        guard let date = ClaudeDateParser.parse(raw) else { return nil }
        let delta = max(0, Int(Date().timeIntervalSince(date)))
        if delta < 60 { return "刚刚" }
        if delta < 3600 { return "\(delta / 60) 分钟前" }
        if delta < 86_400 { return "\(delta / 3600) 小时前" }
        return ClaudeDateParser.formatMonthDay(date)
    }
}

private struct IdentifiablePreviewVideo: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
}

private struct FullscreenVideoViewer: View {
    let url: URL
    let title: String
    let onDismiss: () -> Void
    @State private var player: AVPlayer?

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            if let player {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
            } else {
                ProgressView()
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 12) {
                Button {
                    ClaudeHaptics.impact()
                    player?.pause()
                    onDismiss()
                } label: {
                    ClaudeGlyph.close.sized(15)
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.black.opacity(0.55), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭视频预览")

                Text(title)
                    .font(BoardFont.sans(14, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
        }
        .onAppear {
            let avPlayer = AVPlayer(url: url)
            player = avPlayer
            avPlayer.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}
