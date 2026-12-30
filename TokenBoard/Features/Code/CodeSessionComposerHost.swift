import AVFoundation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 输入区独立成视图：草稿是本视图的 @State，每次按键只重算这里，
/// 不再连带重算整条 transcript（上一版卡顿的主因）。
struct CodeSessionComposerHost: View {
    @Bindable var store: CodeStore
    let sessionID: String
    let session: CodeSessionSummary?
    let currentModel: CodeModelOption?
    let thinkingLabel: String
    let isUpdatingConfig: Bool
    @FocusState.Binding var isComposerFocused: Bool
    let onOpenModelPicker: (Bool) -> Void
    var onPreviewImage: ((UIImage, String) -> Void)? = nil
    var onPreviewVideo: ((URL, String) -> Void)? = nil
    let onSubmitted: () -> Void

    @State private var draft = ""
    @State private var pendingAttachments: [CodeAttachmentUpload] = []
    @State private var isSending = false
    @State private var isImportingPhotos = false
    @State private var attachmentRequest: ComposerAttachmentSource?
    @State private var showsCamera = false
    @State private var showsPhotoPicker = false
    @State private var showsFileImporter = false
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var attachmentError: String?
    @State private var showsCameraPermissionAlert = false
    @State private var queuedEditRun: CodeQueuedRun?
    @State private var queuedEditDraft = ""
    @State private var showsQueuedEditAlert = false
    @State private var showsPromptStash = false
    @State private var attachmentUploadTasks: [UUID: Task<Void, Never>] = [:]
    @State private var speechDictation = CodeSpeechDictation()
    @AppStorage(ClaudeFeaturePreference.codeVoiceDictationKey) private var voiceDictationEnabled = false

    private static let attachmentLimit = 8 * 1024 * 1024
    private static let videoAttachmentLimit = 45 * 1024 * 1024
    private static let attachmentCountLimit = 5

    private var isRunning: Bool { session?.running == true }
    private var readOnly: Bool { session?.readOnly == true }

    private var sessionPendingSubmissions: [CodePendingSubmission] {
        store.pendingSubmissions(for: sessionID)
    }

    private var hasPendingOrFailedAttachments: Bool {
        pendingAttachments.contains { !$0.uploadState.isUploaded }
    }

    /// 未连接、断网或附件尚未上传完成时进入「等待发送」模式（发送键自动切为 archive-arrow-up）。
    private var isPendingDeliveryMode: Bool {
        #if DEBUG
        if store.isDebugDemoMode { return hasPendingOrFailedAttachments }
        #endif
        return !store.linkPhase.isConnected || hasPendingOrFailedAttachments
    }

    private var canSubmit: Bool {
        !readOnly && !isSending && !isUpdatingConfig
            && (store.activeSession?.id == sessionID || !store.linkPhase.isConnected)
            && (!store.isSessionLoading || !store.linkPhase.isConnected)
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

    var body: some View {
        VStack(spacing: 8) {
            if let req = store.pendingApprovals.first(where: { $0.sessionId == sessionID }) {
                let supportsTextReply = !readOnly
                if let questions = req.questions, !questions.isEmpty {
                    CodeQuestionCardView(
                        request: req,
                        isSubmitting: store.isSubmittingApproval,
                        onSubmit: { answers, attachmentsByQuestion in
                            Task {
                                await store.answerQuestions(
                                    req,
                                    answers: answers,
                                    attachmentsByQuestionId: attachmentsByQuestion
                                )
                            }
                        },
                        onDismiss: { Task { await store.dismissQuestion(req) } },
                        onPreviewImage: onPreviewImage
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
                                await store.resolveApproval(req, confirmed: false, feedback: reason)
                            }
                        } : nil,
                        allowsSelectionNote: supportsTextReply,
                        onSelect: { choice, note in
                            Task {
                                await store.resolveApproval(req, value: choice, cancelled: choice == nil, feedback: note)
                            }
                        },
                        onInput: { val in Task { await store.resolveApproval(req, value: val) } },
                        onSubmitForm: { content in
                            Task {
                                await store.resolveApproval(req, confirmed: true, elicitationContent: content)
                            }
                        },
                        onCancel: { Task { await store.resolveApproval(req, cancelled: true) } }
                    )
                    .id(req.id)
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }

            if let session, session.isRateLimited, !readOnly {
                rateLimitRecoveryBanner(for: session)
                    .padding(.horizontal, 12)
                    .transition(.opacity)
            }

            if !sessionPendingSubmissions.isEmpty, !readOnly {
                pendingOutboxBar
                    .padding(.horizontal, 12)
                    .transition(.opacity)
            }

            if !store.queuedRuns.isEmpty, !readOnly {
                queuedRunsBar
                    .padding(.horizontal, 12)
                    .transition(.opacity)
            }

            if !slashSuggestions.isEmpty {
                slashSuggestionsBar
                    .padding(.horizontal, 12)
            }

            if !readOnly, !isRunning, draft.isEmpty, let suggestion = store.visiblePromptSuggestion {
                promptSuggestionPill(suggestion)
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if readOnly {
                Text("T3 历史会话 · 在 T3 中继续对话")
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            } else {
                composerBar
            }
        }
        .onAppear { draft = store.draft(for: sessionID) }
        .onChange(of: sessionID) { _, _ in
            attachmentRequest = nil
            speechDictation.stop()
            cancelAllAttachmentUploads()
            pendingAttachments.removeAll()
            draft = store.draft(for: sessionID)
        }
        .onChange(of: store.linkPhase) { _, phase in
            if phase.isConnected {
                retryUnuploadedAttachments()
            }
        }
        .onChange(of: draft) { _, text in
            store.setDraft(text, for: sessionID)
        }
        .onDisappear {
            speechDictation.stop()
            cancelAllAttachmentUploads()
            store.commitDraft(for: sessionID)
        }
        .sheet(isPresented: $showsPromptStash) {
            CodePromptStashSheet(
                store: store,
                sessionID: sessionID,
                onInsert: { text, append in
                    if append && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        draft += "\n" + text
                    } else {
                        draft = text
                    }
                    isComposerFocused = true
                }
            )
            .presentationDetents([.medium, .large])
            .presentationCornerRadius(ClaudeRadius.sheet)
            .presentationDragIndicator(.hidden)
            .presentationBackground(ClaudePalette.canvas)
        }
        .sheet(isPresented: $showsCamera) {
            CodeCameraPicker { image in
                importPhoto(image)
            }
            .ignoresSafeArea()
        }
        .attachmentPresentation($attachmentRequest) { source in
            guard !readOnly, !isSending, !isImportingPhotos else { return }
            switch source {
            case .camera: openCameraIfAuthorized()
            case .photos: showsPhotoPicker = true
            case .files: showsFileImporter = true
            }
        }
        .photosPicker(
            isPresented: $showsPhotoPicker,
            selection: $selectedPhotos,
            maxSelectionCount: Self.attachmentCountLimit,
            matching: .any(of: [.images, .videos])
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
                    let isVideoItem = item.supportedContentTypes.contains { $0.conforms(to: .movie) || $0.conforms(to: .video) }
                    if isVideoItem {
                        if let picked = try? await item.loadTransferable(type: CodePickedVideoFile.self) {
                            await importVideo(url: picked.url)
                        } else {
                            attachmentError = "无法读取所选视频。"
                        }
                    } else if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                        importPhoto(image)
                    } else if let picked = try? await item.loadTransferable(type: CodePickedVideoFile.self) {
                        await importVideo(url: picked.url)
                    } else {
                        attachmentError = "无法读取所选照片或视频。"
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
        .onChange(of: voiceDictationEnabled) { _, enabled in
            if !enabled { speechDictation.stop() }
        }
        .alert("语音输入", isPresented: Binding(
            get: { speechDictation.errorMessage != nil },
            set: { if !$0 { speechDictation.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { speechDictation.errorMessage = nil }
        } message: {
            Text(speechDictation.errorMessage ?? "")
        }
    }

    // MARK: - 等待发送（离线 / 附件未就绪）

    /// 限额自动继续恢复条（对齐 T3 的 thread.metadata.update limitRecovery）。
    private func rateLimitRecoveryBanner(for session: CodeSessionSummary) -> some View {
        let resetDate = session.effectiveLimitResetAt.flatMap(ClaudeDateParser.parse)
        let resetTimeText = resetDate.map(Self.formatResetClock)
        let isPastReset = resetDate.map { $0 <= Date() } ?? false
        let isScheduled = session.isAutoResumeScheduled
        let isSnoozed = session.snoozedUntil != nil
        let hasRunAndReset = session.effectiveLimitResetAt != nil
            && !(session.limitRecovery?.runId ?? session.latestRunId ?? "").isEmpty
        let accentColor = isScheduled ? BoardTheme.accent : ClaudePalette.claudeCoral

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                (isScheduled ? ClaudeGlyph.history : ClaudeGlyph.warning)
                    .sized(14)
                    .foregroundStyle(accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(isScheduled ? "已开启限额重置后自动继续" : "当前会话已达限额")
                        .font(BoardFont.sans(13, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink)
                    if isPastReset {
                        Text(resetTimeText.map { "已于 \($0) 重置，请手动重试这个会话。" } ?? "重置时间已过，请手动重试这个会话。")
                            .font(BoardFont.sans(11.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    } else if let resetTimeText {
                        Text(isScheduled ? "预计于 \(resetTimeText) 自动恢复执行" : "预计于 \(resetTimeText) 重置额度")
                            .font(BoardFont.sans(11.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                }
                Spacer(minLength: 4)
                if store.isUpdatingLimitRecovery {
                    ProgressView()
                        .controlSize(.mini)
                }
            }

            if !isPastReset, hasRunAndReset {
                HStack(spacing: 8) {
                    Button {
                        ClaudeHaptics.impact()
                        Task { await store.toggleAutoResumeForActiveSession() }
                    } label: {
                        Text(isScheduled ? "取消自动继续" : "重置后自动继续")
                            .font(BoardFont.sans(12, weight: .semibold))
                            .foregroundStyle(isScheduled ? ClaudePalette.ink : Color.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                isScheduled ? ClaudePalette.canvas : BoardTheme.accent,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().stroke(
                                    isScheduled ? ClaudePalette.border : Color.clear,
                                    lineWidth: 0.5
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isUpdatingLimitRecovery)

                    Button {
                        ClaudeHaptics.impact()
                        Task {
                            if isSnoozed {
                                await store.wakeSnoozedActiveSession()
                            } else {
                                await store.snoozeLimitedActiveSession()
                            }
                        }
                    } label: {
                        Text(isSnoozed ? "立即唤醒" : "重置后再处理")
                            .font(BoardFont.sans(12, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(ClaudePalette.canvas, in: Capsule())
                            .overlay(Capsule().stroke(ClaudePalette.border, lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isUpdatingLimitRecovery)

                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(ClaudePalette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(accentColor.opacity(0.28), lineWidth: 0.75)
        )
    }

    private static let resetClockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm"
        return f
    }()

    private static func formatResetClock(_ date: Date) -> String {
        resetClockFormatter.string(from: date)
    }

    private var pendingOutboxBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image("CodeMenuQueue")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 13, height: 13)
                Text("等待发送 \(sessionPendingSubmissions.count) 条")
                    .font(BoardFont.sans(12, weight: .semibold))
                Spacer()
                if store.linkPhase.isConnected {
                    Button("全部重试") {
                        ClaudeHaptics.impact()
                        Task { await store.flushPendingSubmissions() }
                    }
                    .font(BoardFont.sans(12, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                }
            }
            .foregroundStyle(ClaudePalette.secondaryInk)

            ForEach(sessionPendingSubmissions) { entry in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.text.isEmpty ? (entry.fileQuotes?.first?.label ?? "（附件消息）") : entry.text)
                            .font(BoardFont.sans(13))
                            .foregroundStyle(ClaudePalette.ink)
                            .lineLimit(1)
                        HStack(spacing: 5) {
                            if entry.status.isBusy {
                                ProgressView().controlSize(.mini)
                            }
                            Text(entry.status.label)
                                .font(BoardFont.sans(11))
                                .foregroundStyle(
                                    entry.status == .waitingForConnection || entry.status.isBusy
                                        ? ClaudePalette.secondaryInk
                                        : ClaudePalette.destructive
                                )
                                .lineLimit(1)
                        }
                    }
                    if !entry.attachments.isEmpty {
                        Label { Text("\(entry.attachments.count)") } icon: { ClaudeGlyph.paperclip.sized(13) }
                            .font(BoardFont.sans(11))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    Spacer(minLength: 4)
                    pendingOutboxMenu(for: entry)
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

    private func pendingOutboxMenu(for entry: CodePendingSubmission) -> some View {
        Menu {
            Button {
                ClaudeHaptics.impact()
                Task { await store.retryPendingSubmission(entry.id) }
            } label: {
                Label("立即重试发送", image: "CodeMenuQueue")
            }
            .disabled(entry.status.isBusy)

            Button {
                ClaudeHaptics.impact()
                guard store.restoreFileQuotes(entry.fileQuotes ?? [], for: sessionID, version: store.configurationVersion) else {
                    store.sessionError = "无法回填全部引用。请先移除输入框中已有的引用，再试一次。"
                    return
                }
                draft = entry.text
                pendingAttachments = entry.attachments
                store.removePendingSubmission(entry.id)
                isComposerFocused = true
                if store.linkPhase.isConnected {
                    retryUnuploadedAttachments()
                }
            } label: {
                Label("编辑回填", image: "ClaudeIconRename")
            }
            .disabled(entry.status.isBusy)

            Button(role: .destructive) {
                ClaudeHaptics.impact()
                store.removePendingSubmission(entry.id)
            } label: {
                Label("取消这条", image: "ClaudeIconTrash")
            }
        } label: {
            ClaudeGlyph.more.sized(15)
                .foregroundStyle(ClaudePalette.secondaryInk)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
    }

    // MARK: - 排队

    private var queuedRunsBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image("CodeMenuQueue")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 13, height: 13)
                Text("排队中 \(store.queuedRuns.count) 条")
                    .font(BoardFont.sans(12, weight: .semibold))
                Spacer()
                if !isRunning {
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
                        Label { Text("\(run.attachmentCount)") } icon: { ClaudeGlyph.paperclip.sized(13) }
                            .font(BoardFont.sans(11))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    Spacer(minLength: 4)
                    if isRunning {
                        Button {
                            ClaudeHaptics.impact()
                            Task { await store.promoteQueuedRun(run) }
                        } label: {
                            Text("插话")
                                .font(BoardFont.sans(11.5, weight: .semibold))
                                .foregroundStyle(BoardTheme.accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(BoardTheme.accent.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Button {
                        ClaudeHaptics.impact()
                        queuedEditRun = run
                        queuedEditDraft = run.editableText ?? run.text
                        showsQueuedEditAlert = true
                    } label: {
                        Text("编辑")
                            .font(BoardFont.sans(11.5, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(ClaudePalette.composerPlusFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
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
            if isRunning {
                Button {
                    Task { await store.promoteQueuedRun(run) }
                } label: {
                    Label("立即插话", image: "ClaudeIconSteer")
                }
            } else {
                Button {
                    Task { await store.startQueuedRun(run) }
                } label: {
                    Label("优先发送这条", systemImage: "arrow.up.circle")
                }
            }
            Button {
                queuedEditRun = run
                queuedEditDraft = run.editableText ?? run.text
                showsQueuedEditAlert = true
            } label: {
                Label("编辑", image: "ClaudeIconRename")
            }
            Button {
                Task { await store.moveQueuedRun(run, up: true) }
            } label: {
                Label("上移", image: "ClaudeIconUp")
            }
            .disabled(run.id == store.queuedRuns.first?.id)
            Button {
                Task { await store.moveQueuedRun(run, up: false) }
            } label: {
                Label("下移", image: "ClaudeIconDown")
            }
            .disabled(run.id == store.queuedRuns.last?.id)
            Button(role: .destructive) {
                Task { await store.cancelQueuedRun(run) }
            } label: {
                Label("取消这条", image: "ClaudeIconTrash")
            }
        } label: {
            ClaudeGlyph.more.sized(15)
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

    // MARK: - 输入框

    private var composerBar: some View {
        let supportsSteering = !readOnly
        let clean = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let fileQuotes = store.fileQuotes(for: sessionID)
        let hasContent = !pendingAttachments.isEmpty || !fileQuotes.isEmpty
        let canSend = canSubmit && !isImportingPhotos && (!clean.isEmpty || hasContent)
            && (!isRunning || supportsSteering)

        return VStack(spacing: 0) {
            if !fileQuotes.isEmpty { fileQuoteStrip(fileQuotes) }
            if !pendingAttachments.isEmpty { attachmentStrip }
            ClaudeComposerView(
                draft: $draft,
                isStreaming: isRunning,
                allowsSending: canSend,
                hasAttachments: hasContent,
                allowsSteering: supportsSteering,
                inputDisabled: isSending,
                additionalInputActions: AnyView(attachmentActions),
                forceExpanded: hasContent,
                modelLabel: currentModel?.displayName ?? session?.shortModelLabel ?? "默认模型",
                thinkingLabel: thinkingLabel,
                contextTokens: session?.contextTokens,
                contextWindow: session?.contextWindow,
                isFocused: $isComposerFocused,
                onSelectThinking: {
                    guard canSubmit, !isRunning else { return }
                    isComposerFocused = false
                    onOpenModelPicker(pendingAttachments.contains { $0.kind == "image" })
                },
                onSend: {
                    guard canSend else { return }
                    ClaudeHaptics.impact()
                    submit(draft, attachments: pendingAttachments, fileQuotes: fileQuotes, mode: isRunning ? "steer" : "prompt")
                },
                onStop: {
                    ClaudeHaptics.impact()
                    Task { await store.abortActiveTurn() }
                },
                onQueueSend: {
                    guard canSend else { return }
                    ClaudeHaptics.impact()
                    submit(draft, attachments: pendingAttachments, fileQuotes: fileQuotes, mode: "queue")
                },
                prefersPendingQueueIcon: isPendingDeliveryMode,
                voiceAccessory: voiceDictationEnabled ? AnyView(voiceInputButton) : nil
            )
        }
    }

    private var voiceInputButton: some View {
        Button {
            ClaudeHaptics.impact()
            speechDictation.toggle(currentDraft: draft) { updated in
                draft = updated
            }
        } label: {
            Image(systemName: speechDictation.isRecording ? "waveform" : "mic")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(speechDictation.isRecording ? ClaudePalette.claudeCoral : ClaudePalette.iconInk)
                .frame(width: 32, height: 32)
                .background(
                    speechDictation.isRecording ? ClaudePalette.claudeCoral.opacity(0.14) : Color.clear,
                    in: Circle()
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canSubmit || isSending)
        .accessibilityLabel(speechDictation.isRecording ? "停止语音输入" : "语音输入")
    }

    private func promptSuggestionPill(_ suggestion: CodePromptSuggestion) -> some View {
        HStack(spacing: 8) {
            Button {
                ClaudeHaptics.impact()
                draft = suggestion.text
                isComposerFocused = true
            } label: {
                HStack(spacing: 7) {
                    ClaudeGlyph.sparkles.sized(13)
                        .foregroundStyle(BoardTheme.accent)
                    Text(suggestion.text)
                        .font(BoardFont.sans(13.5))
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                guard canSubmit else { return }
                ClaudeHaptics.impact()
                submit(suggestion.text, attachments: [], fileQuotes: [], mode: "prompt")
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: 28, height: 28)
                    .background(BoardTheme.accent, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
            .accessibilityLabel("直接发送建议提示词")

            Button {
                ClaudeHaptics.impact()
                store.dismissActivePromptSuggestion()
            } label: {
                ClaudeGlyph.close.sized(11)
                    .foregroundStyle(ClaudePalette.tertiaryInk)
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("忽略建议")
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: ClaudeRadius.composer, style: .continuous))
    }

    private func submit(_ text: String, attachments: [CodeAttachmentUpload], fileQuotes: [CodeFileQuote], mode: String) {
        speechDictation.stop()
        guard canSubmit else { return }
        let version = store.configurationVersion
        let sentQuoteIDs = Set(fileQuotes.map(\.id))
        onSubmitted()

        // 未连接 / 断网 / 附件尚未上传完成时，直接写入本地待发件箱，连上或补传完自动发送。
        if isPendingDeliveryMode {
            cancelAllAttachmentUploads()
            draft = ""
            store.clearDraft(for: sessionID)
            pendingAttachments.removeAll()
            isComposerFocused = false
            store.enqueuePendingSubmission(
                sessionID: sessionID,
                text: text,
                mode: mode,
                attachments: attachments,
                fileQuotes: fileQuotes,
                status: .waitingForConnection
            )
            store.removeFileQuotes(sentQuoteIDs, for: sessionID)
            return
        }

        isSending = true
        // 发出的瞬间就清空输入区并收键盘：长草稿若留在屏幕上，等回包再清会让输入区一下子
        // 塔陷几百点，和滚到底抢布局，结果就是整页空白（退出重进才恢复）。
        let keepsComposer = mode == "steer"
        if !keepsComposer {
            cancelAllAttachmentUploads()
            draft = ""
            store.clearDraft(for: sessionID)
            pendingAttachments.removeAll()
            isComposerFocused = false
        }
        Task {
            defer { isSending = false }
            let accepted = await store.sendMessage(text, mode: mode, attachments: attachments, fileQuotes: fileQuotes)
            guard store.configurationVersion == version else { return }
            if accepted {
                store.removeFileQuotes(sentQuoteIDs, for: sessionID)
                if keepsComposer {
                    store.clearDraft(for: sessionID)
                    if store.activeSession?.id == sessionID {
                        cancelAllAttachmentUploads()
                        draft = ""
                        pendingAttachments.removeAll()
                    }
                }
                return
            }
            guard store.activeSession?.id == sessionID else { return }
            // 若因瞬时断网/切网发送失败，自动转入等待发送发件箱，不丢内容也不报错打回。
            if !store.linkPhase.isConnected {
                if keepsComposer {
                    cancelAllAttachmentUploads()
                    draft = ""
                    store.clearDraft(for: sessionID)
                    pendingAttachments.removeAll()
                }
                store.sessionError = nil
                store.enqueuePendingSubmission(
                    sessionID: sessionID,
                    text: text,
                    mode: mode,
                    attachments: attachments,
                    fileQuotes: fileQuotes,
                    status: .waitingForConnection
                )
                store.removeFileQuotes(sentQuoteIDs, for: sessionID)
                return
            }
            // 其他业务错误把内容还回输入框，不用用户重打。
            if !keepsComposer {
                draft = text
                pendingAttachments = attachments
            }
        }
    }

    @ViewBuilder
    private var attachmentActions: some View {
        Button {
            isComposerFocused = false
            attachmentRequest = .camera
        } label: {
            Label("拍照", image: "CodeMenuCamera")
        }
        .disabled(readOnly || isSending || isImportingPhotos || currentModel?.supportsImages == false || !UIImagePickerController.isSourceTypeAvailable(.camera))
        Button {
            isComposerFocused = false
            attachmentRequest = .photos
        } label: {
            Label("照片与视频", image: "CodeMenuPhoto")
        }
        .disabled(readOnly || isSending || isImportingPhotos)
        Button {
            isComposerFocused = false
            attachmentRequest = .files
        } label: {
            Label("选择文件", image: "ClaudeIconFolder")
        }
        .disabled(readOnly || isSending || isImportingPhotos)

        Divider()

        let hasDraft = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasDraft {
            Button {
                ClaudeHaptics.impact()
                store.stashPrompt(draft, sessionID: sessionID)
                draft = ""
                store.clearDraft(for: sessionID)
            } label: {
                Label("暂存当前输入", image: "CodeMenuQueue")
            }
        }

        if !store.stashedPrompts.isEmpty {
            Button {
                ClaudeHaptics.impact()
                isComposerFocused = false
                showsPromptStash = true
            } label: {
                Label("暂存箱（\(store.stashedPrompts.count)）", image: "ClaudeIconNote")
            }
        }
    }

    private func fileQuoteStrip(_ quotes: [CodeFileQuote]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(quotes) { quote in
                    HStack(spacing: 6) {
                        Image(systemName: "text.quote")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                        Text(quote.label)
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.ink)
                            .lineLimit(1)
                        Button {
                            store.removeFileQuotes([quote.id], for: sessionID)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(5)
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("移除引用 \(quote.label)")
                        .disabled(isSending)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(ClaudePalette.surface, in: Capsule())
                    .overlay(Capsule().strokeBorder(ClaudePalette.border, lineWidth: 0.5))
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 4)
    }

    private static let previewImageCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 24
        return cache
    }()

    private func previewUIImage(for item: CodeAttachmentUpload) -> UIImage? {
        guard item.kind == "image" || item.isVideo else { return nil }
        let key = item.id.uuidString as NSString
        if let cached = Self.previewImageCache.object(forKey: key) {
            return cached
        }
        let rawData = item.previewData ?? (item.kind == "image" ? Data(base64Encoded: item.dataBase64, options: .ignoreUnknownCharacters) : nil)
        guard let rawData, let image = UIImage(data: rawData) else { return nil }
        Self.previewImageCache.setObject(image, forKey: key)
        return image
    }

    private func openImagePreview(for item: CodeAttachmentUpload) {
        guard let image = previewUIImage(for: item) else { return }
        ClaudeHaptics.selection()
        isComposerFocused = false
        onPreviewImage?(image, item.name)
    }

    private func openVideoPreview(for item: CodeAttachmentUpload) {
        guard let url = item.localFileURL else { return }
        ClaudeHaptics.selection()
        isComposerFocused = false
        onPreviewVideo?(url, item.name)
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(pendingAttachments) { item in
                    let previewImg = previewUIImage(for: item)
                    HStack(spacing: 6) {
                        if case .failed = item.uploadState {
                            Button {
                                ClaudeHaptics.impact()
                                startBackgroundUpload(for: item.id)
                            } label: {
                                Image("CodeMenuQueue")
                                    .renderingMode(.template)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 13, height: 13)
                                    .foregroundStyle(ClaudePalette.destructive)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("重试上传 \(item.name)")
                        }

                        if item.kind == "image", let previewImg {
                            Button {
                                openImagePreview(for: item)
                            } label: {
                                HStack(spacing: 6) {
                                    ZStack {
                                        Image(uiImage: previewImg)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 22, height: 22)
                                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        if case .uploading = item.uploadState {
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(Color.black.opacity(0.45))
                                                .frame(width: 22, height: 22)
                                            ProgressView()
                                                .controlSize(.mini)
                                                .tint(.white)
                                        }
                                    }
                                    Text(item.name)
                                        .lineLimit(1)
                                        .frame(maxWidth: 150, alignment: .leading)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("预览图片 \(item.name)")
                        } else if item.isVideo, item.localFileURL != nil {
                            Button {
                                openVideoPreview(for: item)
                            } label: {
                                HStack(spacing: 6) {
                                    ZStack {
                                        if let previewImg {
                                            Image(uiImage: previewImg)
                                                .resizable()
                                                .scaledToFill()
                                                .frame(width: 22, height: 22)
                                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        } else {
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(ClaudePalette.border)
                                                .frame(width: 22, height: 22)
                                        }
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(Color.black.opacity(0.35))
                                            .frame(width: 22, height: 22)
                                        if case .uploading = item.uploadState {
                                            ProgressView()
                                                .controlSize(.mini)
                                                .tint(.white)
                                        } else {
                                            Image(systemName: "play.fill")
                                                .font(.system(size: 8.5, weight: .bold))
                                                .foregroundStyle(.white)
                                        }
                                    }
                                    Text(item.name)
                                        .lineLimit(1)
                                        .frame(maxWidth: 150, alignment: .leading)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("预览视频 \(item.name)")
                        } else {
                            HStack(spacing: 6) {
                                Group {
                                    switch item.uploadState {
                                    case .uploading:
                                        ProgressView()
                                            .controlSize(.mini)
                                            .frame(width: 14, height: 14)
                                    case .failed:
                                        EmptyView()
                                    case .idle:
                                        Image("CodeMenuQueue")
                                            .renderingMode(.template)
                                            .resizable()
                                            .scaledToFit()
                                            .frame(width: 13, height: 13)
                                            .foregroundStyle(ClaudePalette.secondaryInk)
                                    case .uploaded:
                                        (item.kind == "image" ? ClaudeGlyph.photo : ClaudeGlyph.paperclip).sized(13)
                                    }
                                }
                                Text(item.name)
                                    .lineLimit(1)
                                    .frame(maxWidth: 150, alignment: .leading)
                            }
                        }

                        Button {
                            attachmentUploadTasks[item.id]?.cancel()
                            attachmentUploadTasks.removeValue(forKey: item.id)
                            Self.previewImageCache.removeObject(forKey: item.id.uuidString as NSString)
                            if let localURL = item.localFileURL {
                                try? FileManager.default.removeItem(at: localURL)
                            }
                            pendingAttachments.removeAll { $0.id == item.id }
                        } label: {
                            ClaudeGlyph.close.sized(11)
                                .frame(width: 26, height: 26)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("移除 \(item.name)")
                    }
                    .font(BoardFont.sans(12))
                    .foregroundStyle(item.uploadState.failureMessage != nil ? ClaudePalette.destructive : ClaudePalette.ink)
                    .padding(.leading, (previewImg != nil && item.uploadState.failureMessage == nil) ? 4 : 9)
                    .padding(.vertical, 3)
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
        let item = CodeAttachmentUpload(
            kind: isImage ? "image" : "file",
            name: name,
            mimeType: mimeType,
            dataBase64: encoded,
            previewData: isImage ? data : nil
        )
        pendingAttachments.append(item)
        #if DEBUG
        if store.isDebugDemoMode {
            if let idx = pendingAttachments.firstIndex(where: { $0.id == item.id }) {
                pendingAttachments[idx].uploadState = .uploaded
            }
            return
        }
        #endif
        if store.linkPhase.isConnected {
            startBackgroundUpload(for: item.id)
        }
    }

    private func startBackgroundUpload(for id: UUID) {
        guard let idx = pendingAttachments.firstIndex(where: { $0.id == id }) else { return }
        guard pendingAttachments[idx].uploadedAttachmentId == nil else {
            pendingAttachments[idx].uploadState = .uploaded
            return
        }
        attachmentUploadTasks[id]?.cancel()
        pendingAttachments[idx].uploadState = .uploading
        let snapshot = pendingAttachments[idx]
        attachmentUploadTasks[id] = Task {
            do {
                let res = try await T3CodeBackend.shared.uploadAttachment(snapshot)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    attachmentUploadTasks.removeValue(forKey: id)
                    if let curIdx = pendingAttachments.firstIndex(where: { $0.id == id }) {
                        pendingAttachments[curIdx].uploadedAttachmentId = res.attachmentId
                        pendingAttachments[curIdx].uploadedSizeBytes = res.sizeBytes
                        pendingAttachments[curIdx].uploadState = .uploaded
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    attachmentUploadTasks.removeValue(forKey: id)
                    if let curIdx = pendingAttachments.firstIndex(where: { $0.id == id }) {
                        if CodeStore.isTransientNetworkError(error) {
                            pendingAttachments[curIdx].uploadState = .idle
                        } else {
                            pendingAttachments[curIdx].uploadState = .failed(error.localizedDescription)
                        }
                    }
                }
            }
        }
    }

    private func retryUnuploadedAttachments() {
        for item in pendingAttachments where item.uploadedAttachmentId == nil && !item.uploadState.isUploading {
            startBackgroundUpload(for: item.id)
        }
    }

    private func cancelAllAttachmentUploads() {
        for task in attachmentUploadTasks.values { task.cancel() }
        attachmentUploadTasks.removeAll()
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

    private func importVideo(url: URL, preferredName: String? = nil) async {
        guard pendingAttachments.count < Self.attachmentCountLimit else {
            attachmentError = "每条消息最多可附加 5 项。"
            return
        }
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard fileSize > 0 else {
            attachmentError = "无法读取所选视频。"
            return
        }
        guard fileSize <= Self.videoAttachmentLimit else {
            attachmentError = "所选视频超过 45 MB，请裁剪或压缩后再上传。"
            try? FileManager.default.removeItem(at: url)
            return
        }
        let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension.lowercased()
        let mimeType = UTType(filenameExtension: ext)?.preferredMIMEType
            ?? (ext == "mov" ? "video/quicktime" : "video/mp4")
        let name = preferredName ?? "视频-\(UUID().uuidString.prefix(8)).\(ext)"
        let thumbData = await Self.generateVideoThumbnail(url: url)

        let item = CodeAttachmentUpload(
            kind: "file",
            name: name,
            mimeType: mimeType,
            dataBase64: "",
            previewData: thumbData,
            localFileURL: url
        )
        pendingAttachments.append(item)
        #if DEBUG
        if store.isDebugDemoMode {
            if let idx = pendingAttachments.firstIndex(where: { $0.id == item.id }) {
                pendingAttachments[idx].uploadState = .uploaded
            }
            return
        }
        #endif
        if store.linkPhase.isConnected {
            startBackgroundUpload(for: item.id)
        }
    }

    private nonisolated static func generateVideoThumbnail(url: URL) async -> Data? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        return await withCheckedContinuation { continuation in
            generator.generateCGImageAsynchronously(for: .zero) { cgImage, _, _ in
                if let cgImage {
                    let data = UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.72)
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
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
                let type = info.contentType ?? UTType(filenameExtension: url.pathExtension)
                let isVideo = type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true
                if isVideo {
                    guard count <= Self.videoAttachmentLimit else {
                        attachmentError = "\(url.lastPathComponent) 超过 45 MB。"
                        continue
                    }
                    if let copiedURL = CodePickedVideoFile.copyToTemp(from: url) {
                        let fileName = url.lastPathComponent
                        Task { await importVideo(url: copiedURL, preferredName: fileName) }
                    } else {
                        attachmentError = "无法读取 \(url.lastPathComponent)。"
                    }
                    continue
                }
                guard count <= Self.attachmentLimit else {
                    attachmentError = "\(url.lastPathComponent) 超过 8 MB。"
                    continue
                }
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

private struct CodePickedVideoFile: Transferable {
    let url: URL

    static func copyToTemp(from source: URL) -> URL? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-picked-media", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = source.pathExtension.isEmpty ? "mp4" : source.pathExtension
        let dest = dir.appendingPathComponent("\(UUID().uuidString).\(ext)")
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.copyItem(at: source, to: dest)
            return dest
        } catch {
            return nil
        }
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            guard let copied = copyToTemp(from: received.file) else {
                throw CocoaError(.fileReadUnknown)
            }
            return Self(url: copied)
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

/// 提示词暂存箱弹窗：支持一键替换回填、追加到末尾或删除暂存条目。
private struct CodePromptStashSheet: View {
    @Bindable var store: CodeStore
    let sessionID: String
    let onInsert: (_ text: String, _ append: Bool) -> Void
    @Environment(\.dismiss) private var dismiss

    private var items: [CodeStashedPrompt] {
        store.stashedPrompts(for: sessionID)
    }

    var body: some View {
        NavigationStack {
            Group {
                if items.isEmpty {
                    VStack(spacing: 8) {
                        Text("暂无暂存内容")
                            .font(BoardFont.sans(15, weight: .medium))
                            .foregroundStyle(ClaudePalette.ink)
                        Text("在输入框左下角「+」菜单里点「暂存当前输入」，即可先收起长提示词，稍后随时取回。")
                            .font(BoardFont.sans(13))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: 10) {
                            ForEach(items) { item in
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack(spacing: 6) {
                                        if item.sessionID == sessionID {
                                            Text("当前会话")
                                                .font(BoardFont.sans(11, weight: .semibold))
                                                .foregroundStyle(BoardTheme.accent)
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 2)
                                                .background(BoardTheme.accent.opacity(0.12), in: Capsule())
                                        }
                                        Spacer()
                                        Text(item.createdAt, style: .relative)
                                            .font(BoardFont.mono(11))
                                            .foregroundStyle(ClaudePalette.tertiaryInk)
                                    }

                                    Text(item.text)
                                        .font(BoardFont.sans(14.5))
                                        .foregroundStyle(ClaudePalette.ink)
                                        .lineLimit(5)
                                        .frame(maxWidth: .infinity, alignment: .leading)

                                    HStack(spacing: 10) {
                                        Button {
                                            ClaudeHaptics.impact()
                                            onInsert(item.text, false)
                                            store.removeStashedPrompt(item.id)
                                            dismiss()
                                        } label: {
                                            Text("取回到输入框")
                                                .font(BoardFont.sans(12.5, weight: .semibold))
                                                .foregroundStyle(ClaudePalette.ink)
                                                .padding(.horizontal, 11)
                                                .padding(.vertical, 6)
                                                .background(ClaudePalette.composerPlusFill, in: Capsule())
                                        }
                                        .buttonStyle(.plain)

                                        Button {
                                            ClaudeHaptics.impact()
                                            onInsert(item.text, true)
                                            dismiss()
                                        } label: {
                                            Text("追加保留")
                                                .font(BoardFont.sans(12.5, weight: .medium))
                                                .foregroundStyle(ClaudePalette.secondaryInk)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .background(ClaudePalette.surface, in: Capsule())
                                                .overlay(Capsule().strokeBorder(ClaudePalette.border, lineWidth: 0.5))
                                        }
                                        .buttonStyle(.plain)

                                        Spacer()

                                        Button(role: .destructive) {
                                            ClaudeHaptics.impact()
                                            store.removeStashedPrompt(item.id)
                                        } label: {
                                            Image("ClaudeIconTrash")
                                                .renderingMode(.template)
                                                .resizable()
                                                .scaledToFit()
                                                .frame(width: 15, height: 15)
                                                .foregroundStyle(ClaudePalette.secondaryInk)
                                                .frame(width: 30, height: 30)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("删除暂存")
                                    }
                                }
                                .padding(14)
                                .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .strokeBorder(ClaudePalette.border, lineWidth: 0.5)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                }
            }
            .background(ClaudePalette.canvas)
            .navigationTitle("提示词暂存箱")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
