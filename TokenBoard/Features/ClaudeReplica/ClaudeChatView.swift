import AVFoundation
import PhotosUI
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum ClaudeChatTypography {
    static let bodySize: CGFloat = ClaudeConversationFontSize.standard.bodySize
    static let composerSize: CGFloat = 17
}

private struct IdentifiedURL: Identifiable {
    let id = UUID()
    let url: URL
}

/// 主对话页：包含顶部导航栏、正常/无痕空状态 Hero、实时流式对话流与自适应底部输入框。
struct ClaudeChatView: View {
    @Bindable var store: ClaudeChatStore
    @FocusState.Binding var isComposerFocused: Bool
    let topInset: CGFloat
    var onOpenSidebar: () -> Void
    var onGoBack: () -> Void
    var usesSharedConversationControls = false
    @Environment(\.claudeSplashVisible) private var splashVisible
    @Environment(\.scenePhase) private var scenePhase
    @State private var previewPath: IdentifiableMacFilePath?
    @State private var previewImage: IdentifiablePreviewImage?
    @State private var previewFileURL: URL?
    @State private var transcriptPosition = ScrollPosition()
    @State private var followsLatest = true
    @State private var isReadingWithGesture = false
    @State private var awayFromBottom = false
    @State private var chatLanded = true
    @State private var lastStreamScrollAt: Date = .distantPast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var responseDetails: ClaudeResponseDetailsRoute?
    @State private var messageSheet: ClaudeMessageSheet?
    @State private var showsThinkingSheet = false
    @State private var editingMessage: ClaudeChatMessage?
    @State private var editDraft = ""
    @State private var submittedEdit: (id: String, message: ClaudeChatMessage, text: String)?
    @AppStorage(ClaudeLinkOpenMode.preferenceKey) private var linkOpenModeRaw = ClaudeLinkOpenMode.defaultBrowser.rawValue
    @AppStorage(ClaudeFeaturePreference.autoScrollKey) private var autoScrollEnabled = true
    @AppStorage(ClaudeConversationFontSize.preferenceKey) private var conversationFontSizeRaw = ClaudeConversationFontSize.standard.rawValue

    private var conversationFontScale: String {
        ClaudeConversationFontSize.resolved(from: conversationFontSizeRaw).rawValue
    }
    @State private var inAppBrowserURL: IdentifiedURL?
    @State private var showsIncognitoInfo = false
    @State private var inputFrame: CGRect = .zero
    @State private var footerTop: CGFloat = 0
    @State private var outgoing: ClaudeOutgoingBubble?
    @State private var outgoingTarget: CGRect?
    @State private var outgoingInFlight = false
    @State private var isPreparingToSend = false
    @State private var greetingText = ClaudeChatView.nextGreeting()
    @State private var pendingAttachments: [ClaudeChatAttachment] = []
    @State private var isImportingPhotos = false
    @State private var attachmentRequest: ComposerAttachmentSource?
    @State private var showsCamera = false
    @State private var showsPhotoPicker = false
    @State private var showsFileImporter = false
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var attachmentError: String?
    @State private var showsCameraPermissionAlert = false
    private static let attachmentLimit = 8 * 1024 * 1024
    private static let attachmentCountLimit = 5
    private static let inlineTextLimit = 64 * 1024

    private static func nextGreeting(excluding previous: String? = nil) -> String {
        let hour = Calendar.current.component(.hour, from: Date())
        let choices: [String] = switch hour {
        case 5..<12: ["早上好", "新的一天开始了", "今天想做点什么"]
        case 12..<18: ["下午好", "又开工了", "下午过得怎么样", "见到你真好"]
        default: ["晚上好", "今天过得怎么样", "见到你真好"]
        }
        return choices.filter { $0 != previous }.randomElement() ?? "你好"
    }

    private var lastAssistantId: String? {
        store.messages.last(where: { $0.role == .assistant })?.id
    }

    var body: some View {
        chatContent
            .environment(\.openURL, OpenURLAction { url in
                if let path = ClaudePathLinker.path(from: url) {
                    isComposerFocused = false
                    previewPath = IdentifiableMacFilePath(path: path)
                    return .handled
                }
                if linkOpenModeRaw == ClaudeLinkOpenMode.inAppBrowser.rawValue,
                   let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                    inAppBrowserURL = IdentifiedURL(url: url)
                    return .handled
                }
                return .systemAction
            })
            .background {
                Color.clear
                    .sheet(item: $previewPath) { target in
                        MacFilePreviewSheet(path: target.path)
                            .presentationDragIndicator(.visible)
                    }
            }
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
                    .quickLookPreview($previewFileURL)
            }
            .safeAreaBar(edge: .bottom, spacing: 0) {
                footer
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.frame(in: .named("claude-chat")).minY
                    } action: { y in
                        footerTop = y
                    }
            }
        .coordinateSpace(name: "claude-chat")
        .overlay {
            if editingMessage == nil && awayFromBottom && footerTop > 31 {
                GeometryReader { geometry in
                    jumpToLatestButton.position(x: geometry.size.width / 2, y: footerTop - 31)
                }
            }
        }
        .overlay(alignment: .topLeading) { outgoingBubble }
        .task(id: outgoing?.id) {
            guard let id = outgoing?.id else { return }
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { finishOutgoingBubble(id) }
        }
        .animation(ClaudeMotion.snappy, value: store.errorBanner)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && store.messages.isEmpty {
                greetingText = Self.nextGreeting(excluding: greetingText)
            }
        }
        .onChange(of: store.welcomeVisit) { _, _ in
            attachmentRequest = nil
            greetingText = Self.nextGreeting(excluding: greetingText)
            cancelEditing()
            pendingAttachments.removeAll()
        }
        .onChange(of: store.isIncognito) { _, _ in
            attachmentRequest = nil
            cancelEditing()
            pendingAttachments.removeAll()
        }
        .onChange(of: store.activeSessionId) { _, _ in
            attachmentRequest = nil
            pendingAttachments.removeAll()
        }
        .onChange(of: store.failedEditID) { _, id in
            guard let id, let submittedEdit, submittedEdit.id == id else { return }
            self.submittedEdit = nil
            edit(submittedEdit.message)
            editDraft = submittedEdit.text
        }
        .sheet(item: $responseDetails) { route in
            ClaudeResponseDetailsSheet(store: store, route: route)
                .presentationDetents(route.kind.detents)
                .presentationCornerRadius(ClaudeRadius.sheet)
                .presentationDragIndicator(.hidden)
                .presentationBackground(ClaudePalette.canvas)
        }
        .sheet(item: $inAppBrowserURL) { target in
            ClaudeSafariView(url: target.url)
                .ignoresSafeArea()
        }
        .sheet(isPresented: $showsIncognitoInfo) {
            ClaudeIncognitoInfoSheet()
        }
        .sheet(isPresented: $showsThinkingSheet) {
            ClaudeThinkingEffortSheet(selection: $store.thinkingEffort)
                .presentationDetents([.height(385)])
                .presentationCornerRadius(ClaudeRadius.sheet)
                .presentationDragIndicator(.hidden)
                .presentationBackground(ClaudePalette.canvas)
        }
        .sheet(item: $messageSheet) { sheet in
            switch sheet {
            case .share(let message):
                ClaudeMessageShare(text: message.content)
            case .selection(let message):
                NavigationStack {
                    ClaudeSelectableMessage(text: message.content, fontSize: ClaudeChatTypography.bodySize)
                        .background(ClaudePalette.canvas)
                        .navigationTitle("选择文本")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { messageSheet = nil }
                            }
                        }
                }
            }
        }
        .sheet(isPresented: $showsCamera) {
            ChatCameraPicker { image in
                importPhoto(image)
            }
            .ignoresSafeArea()
        }
        .attachmentPresentation($attachmentRequest) { source in
            guard !store.isStreaming, !isImportingPhotos else { return }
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
                        if let data = try? await item.loadTransferable(type: Data.self) {
                            guard data.count <= Self.attachmentLimit else {
                                attachmentError = "Chat 模式下视频超过 8 MB，请在 Code 会话中发送大视频。"
                                continue
                            }
                            let mime = item.supportedContentTypes.first?.preferredMIMEType ?? "video/mp4"
                            let ext = mime == "video/quicktime" ? "mov" : "mp4"
                            pendingAttachments.append(
                                ClaudeChatAttachment(
                                    kind: .file,
                                    name: "视频-\(UUID().uuidString.prefix(8)).\(ext)",
                                    mimeType: mime,
                                    sizeBytes: data.count,
                                    dataBase64: data.base64EncodedString()
                                )
                            )
                        } else {
                            attachmentError = "无法读取所选视频。"
                        }
                    } else if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                        importPhoto(image)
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
    }

    private var chatContent: some View {
        Group {
            if store.messages.isEmpty {
                VStack(spacing: 0) {
                    topBar
                    Group {
                        if store.isLoadingMessages {
                            ClaudeDelayedSkeleton { ClaudeTranscriptSkeleton() }
                        } else if let error = store.messageLoadError {
                            ClaudeEmptyStateView(
                                icon: .wifi,
                                iconTint: BoardTheme.accent,
                                title: "无法载入对话",
                                message: T3ClientError.sanitizeText(error),
                                style: .plain,
                                primaryTitle: "重新加载",
                                primaryAction: { store.retryLoadingConversation() }
                            )
                            .padding(.horizontal, 20)
                        } else if store.isChannelContinuation {
                            ClaudeEmptyStateView(
                                icon: .chat,
                                title: "手机上还没有这条对话的记录",
                                message: "请先切回原通道载入对话，再跨通道续聊。",
                                style: .plain
                            )
                            .padding(.horizontal, 20)
                        } else if store.activeSessionId != nil {
                            ClaudeEmptyStateView(
                                icon: .chat,
                                title: "这条对话还没有消息",
                                message: "在下方输入消息即可继续对话。",
                                style: .plain
                            )
                            .padding(.horizontal, 20)
                        } else {
                            emptyHero
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { isComposerFocused = false }
                }
            } else {
                transcriptScroll
                    .padding(.top, -topInset)
                    .overlay(alignment: .top) {
                        ClaudeTopHeaderBackdrop(topInset: topInset)
                    }
                    .overlay(alignment: .top) {
                        topBar
                    }
            }
        }
    }

    private var footer: some View {
        @Bindable var store = store
        let hasChatAttachments = editingMessage == nil && !pendingAttachments.isEmpty
        return VStack(spacing: 0) {
            if let errorBanner = store.errorBanner {
                errorBannerView(errorBanner)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if store.isChannelContinuation && !store.messages.isEmpty {
                Label {
                    Text(store.channelContinuationNotice)
                } icon: {
                    Image(systemName: "arrow.triangle.branch")
                }
                .font(BoardFont.sans(13))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.bottom, 8)
            }

            if hasChatAttachments {
                chatAttachmentStrip
            }

            ClaudeComposerView(
                draft: editingMessage == nil ? $store.draft : $editDraft,
                isStreaming: store.isStreaming,
                allowsSending: store.canSubmit && !isImportingPhotos,
                hasAttachments: hasChatAttachments,
                additionalInputActions: editingMessage == nil ? AnyView(chatAttachmentActions) : nil,
                forceExpanded: debugForceExpanded || hasChatAttachments,
                modelLabel: store.modelDisplayName,
                thinkingLabel: store.thinkingEffort.title,
                contextTokens: store.latestContextTokens,
                contextWindow: store.latestContextWindow,
                isFocused: $isComposerFocused,
                onCancelEdit: editingMessage == nil ? nil : { dismissEditor() },
                onInputFrameChange: { inputFrame = $0 },
                onSelectThinking: {
                    ClaudeHaptics.impact()
                    showsThinkingSheet = true
                },
                onSend: send,
                onStop: {
                    ClaudeHaptics.impact()
                    store.stopStreaming()
                }
            )
        }
    }

    private func edit(_ message: ClaudeChatMessage) {
        followsLatest = true
        editDraft = message.content
        editingMessage = message
        isComposerFocused = true
    }

    private func cancelEditing() {
        editingMessage = nil
        editDraft = ""
    }

    private func dismissEditor() {
        cancelEditing()
        isComposerFocused = false
        followsLatest = false
    }

    private func send() {
        guard !isPreparingToSend, !store.isStreaming, store.canSubmit else { return }
        let source = inputFrame
        guard isComposerFocused else {
            send(from: source)
            return
        }

        // UIKit commits marked keyboard text as the editor resigns first responder.
        isPreparingToSend = true
        let conversation = store.conversationVisit
        let welcome = store.welcomeVisit
        let incognito = store.isIncognito
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        isComposerFocused = false
        DispatchQueue.main.async {
            isPreparingToSend = false
            guard store.conversationVisit == conversation, store.welcomeVisit == welcome,
                  store.isIncognito == incognito, store.mode == .chat else { return }
            send(from: source)
        }
    }

    private func send(from source: CGRect) {
        let id = UUID().uuidString
        let text = (editingMessage == nil ? store.draft : editDraft)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = editingMessage == nil ? pendingAttachments : []
        guard (!text.isEmpty || !attachments.isEmpty), !store.isStreaming, store.canSubmit, !isImportingPhotos else { return }
        followsLatest = true
        isReadingWithGesture = false
        if !reduceMotion && !source.isEmpty && !text.isEmpty && attachments.isEmpty {
            outgoingTarget = nil
            outgoingInFlight = false
            outgoing = ClaudeOutgoingBubble(id: id, text: text, source: source)
        }
        guard store.sendMessage(id: id, attachments: attachments, edit: editingMessage.map { ($0, text) }) else {
            finishOutgoingBubble(id)
            return
        }
        if editingMessage == nil {
            pendingAttachments.removeAll()
        }
        submittedEdit = store.isIncognito ? nil : editingMessage.map { (id, $0, text) }
        cancelEditing()
        isComposerFocused = false
    }

    // MARK: - Attachments

    @ViewBuilder
    private var chatAttachmentActions: some View {
        Button {
            isComposerFocused = false
            attachmentRequest = .camera
        } label: {
            Label("拍照", image: "CodeMenuCamera")
        }
        .disabled(store.isStreaming || isImportingPhotos || !UIImagePickerController.isSourceTypeAvailable(.camera))

        Button {
            isComposerFocused = false
            attachmentRequest = .photos
        } label: {
            Label("从相册选取", image: "CodeMenuPhoto")
        }
        .disabled(store.isStreaming || isImportingPhotos)

        Button {
            isComposerFocused = false
            attachmentRequest = .files
        } label: {
            Label("选择文件", image: "ClaudeIconFolder")
        }
        .disabled(store.isStreaming || isImportingPhotos)
    }

    private func fullPreviewImage(for item: ClaudeChatAttachment) -> UIImage? {
        if let raw = item.dataBase64,
           let data = Data(base64Encoded: raw, options: .ignoreUnknownCharacters),
           let full = UIImage(data: data) {
            return full
        }
        return ClaudeAttachmentImageCache.image(for: item)
    }

    private var chatAttachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(pendingAttachments) { item in
                    HStack(spacing: 6) {
                        if item.isImage {
                            Button {
                                guard let image = fullPreviewImage(for: item) else { return }
                                ClaudeHaptics.selection()
                                isComposerFocused = false
                                previewImage = IdentifiablePreviewImage(image: image, title: item.name)
                            } label: {
                                HStack(spacing: 6) {
                                    if let uiImage = ClaudeAttachmentImageCache.image(for: item) {
                                        Image(uiImage: uiImage)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 22, height: 22)
                                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    } else {
                                        ClaudeGlyph.photo.sized(13)
                                    }
                                    Text(item.name)
                                        .lineLimit(1)
                                        .frame(maxWidth: 150, alignment: .leading)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("预览图片 \(item.name)")
                        } else {
                            ClaudeGlyph.paperclip.sized(13)
                            Text(item.name)
                                .lineLimit(1)
                                .frame(maxWidth: 150, alignment: .leading)
                        }
                        Button {
                            ClaudeHaptics.impact()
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
                    .padding(.leading, item.isImage ? 4 : 9)
                    .padding(.vertical, 3)
                    .background(ClaudePalette.composerPlusFill, in: Capsule())
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.top, 10)
        .padding(.bottom, 2)
        .disabled(store.isStreaming)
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
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let jpeg = resized.jpegData(compressionQuality: 0.78) else {
            attachmentError = "无法处理所选图片。"
            return
        }
        let thumb = makeThumbnailBase64(from: resized)
        addAttachment(
            data: jpeg,
            name: "图片-\(UUID().uuidString.prefix(8)).jpg",
            mimeType: "image/jpeg",
            isImage: true,
            thumbnailBase64: thumb,
            textContent: nil
        )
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
                let data = try Data(contentsOf: url)
                let type = info.contentType ?? UTType(filenameExtension: url.pathExtension)
                let isImage = type?.conforms(to: .image) == true
                if isImage, let uiImage = UIImage(data: data) {
                    importPhoto(uiImage)
                    continue
                }
                let mimeType = type?.preferredMIMEType ?? "application/octet-stream"
                let inlineText = extractInlineText(data: data, mimeType: mimeType, fileExtension: url.pathExtension)
                addAttachment(
                    data: data,
                    name: url.lastPathComponent,
                    mimeType: mimeType,
                    isImage: false,
                    thumbnailBase64: nil,
                    textContent: inlineText
                )
            } catch {
                attachmentError = "无法读取 \(url.lastPathComponent)。"
            }
        }
    }

    private func addAttachment(
        data: Data,
        name: String,
        mimeType: String,
        isImage: Bool,
        thumbnailBase64: String?,
        textContent: String?
    ) {
        guard pendingAttachments.count < Self.attachmentCountLimit else {
            attachmentError = "每条消息最多可附加 5 项。"
            return
        }
        let encoded = data.base64EncodedString()
        let alreadyEncoded = pendingAttachments.reduce(0) { $0 + ($1.dataBase64?.utf8.count ?? 0) }
        guard alreadyEncoded + encoded.utf8.count <= 4 * ((Self.attachmentLimit + 2) / 3) else {
            attachmentError = "每条消息的附件总大小不能超过 8 MB。"
            return
        }
        let item = ClaudeChatAttachment(
            kind: isImage ? .image : .file,
            name: name,
            mimeType: mimeType,
            sizeBytes: data.count,
            dataBase64: encoded,
            thumbnailBase64: thumbnailBase64,
            textContent: textContent
        )
        pendingAttachments.append(item)
    }

    private func makeThumbnailBase64(from image: UIImage) -> String? {
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return nil }
        let scale = min(1, 240 / longest)
        let size = CGSize(width: max(1, image.size.width * scale), height: max(1, image.size.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let thumb = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return thumb.jpegData(compressionQuality: 0.65)?.base64EncodedString()
    }

    private func extractInlineText(data: Data, mimeType: String, fileExtension: String) -> String? {
        let ext = fileExtension.lowercased()
        let mime = mimeType.lowercased()
        let textExts: Set<String> = [
            "txt", "md", "markdown", "json", "yaml", "yml", "toml", "xml", "csv", "tsv",
            "swift", "py", "js", "ts", "tsx", "jsx", "html", "css", "scss", "sql", "sh",
            "zsh", "bash", "c", "h", "cpp", "hpp", "m", "mm", "go", "rs", "java", "kt",
            "rb", "php", "ini", "conf", "env", "log", "plist", "gitignore"
        ]
        let isTextLike = mime.hasPrefix("text/")
            || mime == "application/json"
            || mime == "application/xml"
            || mime == "application/javascript"
            || textExts.contains(ext)
        guard isTextLike, !data.isEmpty else { return nil }
        let slice = data.prefix(Self.inlineTextLimit)
        guard let text = String(data: slice, encoding: .utf8), !text.isEmpty else { return nil }
        return data.count > Self.inlineTextLimit ? text + "\n…（文件较长，已截断前 64 KB）" : text
    }

    @ViewBuilder private var outgoingBubble: some View {
        if let outgoing {
            let source = outgoing.source.insetBy(dx: -ClaudeUserBubble.horizontalInset, dy: -ClaudeUserBubble.verticalInset)
            let frame = outgoingInFlight ? (outgoingTarget ?? source) : source
            ClaudeUserBubble(text: outgoing.text, fontSize: ClaudeChatTypography.bodySize, backgroundOpacity: outgoingInFlight ? 1 : 0)
                .frame(width: frame.width, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .offset(x: frame.minX, y: frame.minY)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .task(id: outgoingTarget == nil ? nil : outgoing.id) {
                    guard outgoingTarget != nil else { return }
                    try? await Task.sleep(for: .milliseconds(16))
                    guard !Task.isCancelled, self.outgoing?.id == outgoing.id, outgoingTarget != nil else { return }
                    withAnimation(ClaudeMotion.smooth, completionCriteria: .removed) {
                        outgoingInFlight = true
                    } completion: {
                        finishOutgoingBubble(outgoing.id)
                    }
                }
        }
    }

    private func finishOutgoingBubble(_ id: String) {
        guard outgoing?.id == id else { return }
        outgoing = nil
        outgoingTarget = nil
        outgoingInFlight = false
    }

    private var debugForceExpanded: Bool {
        #if DEBUG
        return store.forceExpandedComposerForDebug
        #else
        return false
        #endif
    }

    // MARK: - Top Bar

    private var topBar: some View {
        let hasBack = store.returnPage != nil
        return ClaudeFloatingHeaderBar(
            leading: hasBack
                ? .back {
                    isComposerFocused = false
                    onGoBack()
                }
                : .menu {
                    isComposerFocused = false
                    onOpenSidebar()
                },
            center: {
                if store.isIncognito {
                    Text("无痕模式")
                        .font(BoardFont.sans(14, weight: .regular))
                        .foregroundStyle(ClaudePalette.iconInk)
                        .lineLimit(1)
                }
            },
            trailing: {
                if store.messages.isEmpty && store.activeSessionId == nil {
                    ClaudeCircleIconButton(
                        accessibilityLabel: store.isIncognito ? "关闭无痕模式" : "开启无痕模式"
                    ) {
                        ClaudeHaptics.impact()
                        withAnimation(ClaudeMotion.snappy) {
                            store.toggleIncognito()
                        }
                    } label: {
                        ClaudeGhostIcon(style: store.isIncognito ? .activeDisc : .outline)
                    }
                } else if !usesSharedConversationControls {
                    conversationControls
                }
            }
        )
    }

    private var conversationControls: some View {
        ClaudeJoinedCapsule {
            Button {
                ClaudeHaptics.impact()
                store.startNewChat(incognito: false)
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
                ClaudeSessionMenu(store: store, session: store.activeSession, sharesConversation: true)
            } label: {
                ClaudeGlyph.more.sized(ClaudeGlyph.Size.control)
                    .foregroundStyle(ClaudePalette.moreInk)
                    .offset(x: 2.0 / 3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .menuOrder(.fixed)
            .tint(ClaudePalette.ink)
            .accessibilityLabel("更多对话操作")
        }
    }

    // MARK: - Empty Hero

    private var emptyHero: some View {
        VStack(spacing: 0) {
            Spacer()

            if store.isIncognito {
                ClaudeGhostIcon(style: .solidHero)
                    .frame(width: 34, height: 34)

                Button {
                    ClaudeHaptics.impact()
                    showsIncognitoInfo = true
                } label: {
                    Text("无痕会话不会出现在本机历史、记忆与兜底搜索中（上游模型服务隐私规则以其条款为准）。\(Text("了解更多").underline())")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.ink)
                        .multilineTextAlignment(.center)
                        .lineSpacing(0)
                        .padding(.horizontal, 30)
                        .padding(.top, 13)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("查看无痕模式说明")
            } else {
                HStack(alignment: .center, spacing: 10) {
                    Image("TokenBoardLaunchMark")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 30, height: 30)
                        .opacity(splashVisible ? 0 : 1)
                        .anchorPreference(key: ClaudeWelcomeMarkBounds.self, value: .bounds) { $0 }
                        .accessibilityHidden(true)

                    Text(store.personalProfile.nickname.isEmpty
                         ? greetingText : "\(greetingText)，\(store.personalProfile.nickname)")
                        .font(BoardFont.sans(20.5))
                        .foregroundStyle(ClaudePalette.iconInk)
                }
                .padding(.horizontal, 24)
            }

            Spacer()
        }
    }

    // MARK: - Transcript

    private var transcriptMessages: ArraySlice<ClaudeChatMessage> {
        guard let editingMessage,
              let index = store.messages.firstIndex(where: { $0.id == editingMessage.id }) else {
            return store.messages[...]
        }
        return store.messages[...index]
    }

    private var transcriptScroll: some View {
        ScrollViewReader { proxy in
            transcriptList
                .onChange(of: editingMessage?.id) { previous, id in
                    if let target = id ?? previous, store.messages.contains(where: { $0.id == target }) {
                        proxy.scrollTo(target, anchor: .top)
                    }
                }
        }
    }

    @ViewBuilder
    private func messageRows(_ messages: ArraySlice<ClaudeChatMessage>) -> some View {
        ForEach(messages) { message in
            ClaudeMessageRow(
                message: message,
                isLastAssistant: message.id == lastAssistantId,
                fontScale: conversationFontScale,
                onRegenerate: {
                    store.regenerateLastResponse()
                },
                onDetails: { kind in
                    responseDetails = ClaudeResponseDetailsRoute(messageID: message.id, kind: kind)
                },
                onShare: { messageSheet = .share(message) },
                onSelectText: { messageSheet = .selection(message) },
                onEdit: store.canEdit(message) ? { edit(message) } : nil,
                onPreviewImage: { image, title in
                    isComposerFocused = false
                    previewImage = IdentifiablePreviewImage(image: image, title: title)
                },
                outgoingFrame: outgoing?.id == message.id ? { frame in
                    outgoingTarget = frame
                } : nil
            )
            .equatable()
            .opacity(outgoing != nil && message.id == lastAssistantId ? 0 : 1)
            .id(message.id)
        }
    }

    private var transcriptList: some View {
        let messages = transcriptMessages
        return ScrollView {
            VStack(spacing: 0) {
                Group {
                    if messages.count <= 40 {
                        VStack(alignment: .leading, spacing: 20) {
                            messageRows(messages)
                        }
                    } else {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            messageRows(messages)
                        }
                    }
                }
                if editingMessage != nil {
                    Text("编辑此消息将从此处重新开始对话。")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.top, 9)
                } else if !store.isStreaming, store.messages.last?.role == .assistant,
                   store.messages.last?.content.isEmpty == false {
                    Text("AI 回复可能存在误差，请自行核验。")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 24)
                }
                Color.clear
                    .frame(height: 40)
            }
            .padding(.horizontal, 16)
            .opacity(chatLanded ? 1 : 0)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .scrollPosition($transcriptPosition)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.top, for: .alignment)
        .onAppear {
            followsLatest = true
            awayFromBottom = false
            isReadingWithGesture = false
        }
        .task(id: store.activeSessionId) {
            guard store.activeSessionId != nil, !store.isStreaming, outgoing == nil else {
                chatLanded = true
                return
            }
            chatLanded = false
            transcriptPosition.scrollTo(edge: .bottom)
            try? await Task.sleep(nanoseconds: 36_000_000)
            if !Task.isCancelled && followsLatest && !isReadingWithGesture {
                transcriptPosition.scrollTo(edge: .bottom)
            }
            chatLanded = true
        }
        .contentMargins(.top, ClaudeTranscriptLayout.contentTop(topInset: topInset), for: .scrollContent)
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
            guard focused, editingMessage == nil else { return }
            followsLatest = true
            Task {
                for attempt in 0..<4 {
                    guard !Task.isCancelled, followsLatest, !isReadingWithGesture else { return }
                    transcriptPosition.scrollTo(edge: .bottom)
                    if attempt < 3 { try? await Task.sleep(nanoseconds: 60_000_000) }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .simultaneousGesture(
            TapGesture().onEnded {
                if isComposerFocused { isComposerFocused = false }
            }
        )
        .onChange(of: store.messages.count) { _, _ in
            guard autoScrollEnabled, store.isStreaming, editingMessage == nil, followsLatest, !isReadingWithGesture else { return }
            withAnimation(reduceMotion ? nil : ClaudeMotion.quick) {
                transcriptPosition.scrollTo(edge: .bottom)
            }
        }
        .onChange(of: store.messages.last?.content) { _, _ in
            guard autoScrollEnabled, store.isStreaming, editingMessage == nil, followsLatest, !isReadingWithGesture else { return }
            let now = Date()
            guard now.timeIntervalSince(lastStreamScrollAt) >= 0.09 else { return }
            lastStreamScrollAt = now
            transcriptPosition.scrollTo(edge: .bottom)
        }
    }

    private var jumpToLatestButton: some View {
        ClaudeCircleIconButton(accessibilityLabel: "回到底部", size: 38, hitSize: 48) {
            ClaudeHaptics.impact()
            isReadingWithGesture = false
            followsLatest = true
            // 单次 scrollTo 在长对话里经常停在半空，连着补几次；不手动改 awayFromBottom，由 onScrollGeometryChange 同步。
            Task {
                for attempt in 0..<4 {
                    guard !Task.isCancelled, followsLatest, !isReadingWithGesture else { return }
                    transcriptPosition.scrollTo(edge: .bottom)
                    if attempt < 3 { try? await Task.sleep(nanoseconds: 60_000_000) }
                }
            }
        } label: {
            ClaudeGlyph.down.sized(ClaudeGlyph.Size.control).foregroundStyle(ClaudePalette.iconInk)
        }
    }

    // MARK: - Error Banner

    private func errorBannerView(_ text: String) -> some View {
        HStack(spacing: 10) {
            ClaudeGlyph.warning.sized(ClaudeGlyph.Size.text)
                .foregroundStyle(ClaudePalette.destructive)

            Text(text)
                .font(BoardFont.sans(13))
                .foregroundStyle(ClaudePalette.ink)
                .lineLimit(2)

            Spacer(minLength: 4)

            if !store.isConfigured {
                Button("去设置") {
                    store.isSettingsPresented = true
                }
                .font(BoardFont.sans(13, weight: .semibold))
                .foregroundStyle(ClaudePalette.ink)
                .buttonStyle(.plain)
            } else {
                Button("重试") {
                    if editingMessage != nil {
                        send()
                    } else {
                        store.regenerateLastResponse()
                    }
                }
                .font(BoardFont.sans(13, weight: .semibold))
                .foregroundStyle(ClaudePalette.ink)
                .buttonStyle(.plain)
            }

            Button {
                store.errorBanner = nil
            } label: {
                ClaudeGlyph.close.sized(11)
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(ClaudePalette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ClaudePalette.border, lineWidth: 1)
        )
    }
}

private struct ClaudeOutgoingBubble {
    let id: String
    let text: String
    let source: CGRect
}

private enum ClaudeMessageSheet: Identifiable {
    case share(ClaudeChatMessage)
    case selection(ClaudeChatMessage)

    var id: String {
        switch self {
        case .share(let message): "share-\(message.id)"
        case .selection(let message): "selection-\(message.id)"
        }
    }
}

struct ClaudeMessageShare: UIViewControllerRepresentable {
    let text: String

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [text], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct ClaudeSelectableMessage: UIViewRepresentable {
    let text: String
    var fontSize: CGFloat = ClaudeChatTypography.bodySize

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.textColor = UIColor(ClaudePalette.ink)
        view.font = BoardFont.uiFont(fontSize, family: .sans)
        view.textContainerInset = UIEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        view.textContainer.lineFragmentPadding = 0
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
        let targetFont = BoardFont.uiFont(fontSize, family: .sans)
        if view.font != targetFont { view.font = targetFont }
    }
}

struct ClaudeUserBubble: View {
    let text: String
    var fontSize: CGFloat = ClaudeChatTypography.bodySize
    var backgroundOpacity: Double = 1
    var textSelectionEnabled: Bool = false
    var collapsible: Bool = true
    static let cornerRadius: CGFloat = 20
    static let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    static let horizontalInset: CGFloat = 16
    static let verticalInset: CGFloat = 11
    /// 对齐 T3 桌面端 `max-h-44`（176pt）长消息折叠阈值。
    static let collapsedMaxHeight: CGFloat = 176
    private static let overflowTolerance: CGFloat = 12
    private static let fadeHeight: CGFloat = 32
    private static let footerSpacing: CGFloat = 8

    @State private var isExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 短单行消息不可能超过 176pt，跳过折叠容器以保持零开销。
    private var needsCollapsibleLayout: Bool {
        collapsible && (text.utf16.count > 100 || text.contains("\n"))
    }

    @ViewBuilder
    private var messageText: some View {
        if textSelectionEnabled {
            Text(text)
                .font(BoardFont.sans(fontSize))
                .foregroundStyle(ClaudePalette.ink)
                .lineSpacing(4)
                .textSelection(.enabled)
        } else {
            Text(text)
                .font(BoardFont.sans(fontSize))
                .foregroundStyle(ClaudePalette.ink)
                .lineSpacing(4)
        }
    }

    var body: some View {
        Group {
            if needsCollapsibleLayout {
                CollapsibleUserTextLayout(
                    isExpanded: isExpanded,
                    collapsedMaxHeight: Self.collapsedMaxHeight,
                    overflowTolerance: Self.overflowTolerance,
                    fadeHeight: Self.fadeHeight,
                    footerSpacing: Self.footerSpacing
                ) {
                    ClippedTopTextLayout {
                        messageText
                    }
                    .clipped()
                    .contentShape(Rectangle())

                    LinearGradient(
                        colors: [
                            ClaudePalette.warmSand.opacity(0),
                            ClaudePalette.warmSand.opacity(backgroundOpacity)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .allowsHitTesting(false)
                    .clipped()

                    Button {
                        ClaudeHaptics.impact()
                        withAnimation(reduceMotion ? nil : ClaudeMotion.snappy) {
                            isExpanded.toggle()
                        }
                    } label: {
                        Text(isExpanded ? "收起" : "显示完整消息")
                            .font(BoardFont.sans(12.5, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .clipped()
                }
            } else {
                messageText
            }
        }
        .padding(.horizontal, Self.horizontalInset)
        .padding(.vertical, Self.verticalInset)
        .background(ClaudePalette.warmSand.opacity(backgroundOpacity), in: Self.shape)
    }
}

/// 顶部对齐裁剪容器：height 为 nil 时回报完整自然高度，传入限高时从顶部截断而不产生省略号。
private struct ClippedTopTextLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let natural = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        if let maxH = proposal.height {
            return CGSize(width: natural.width, height: min(natural.height, maxH))
        }
        return natural
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: nil)
        )
    }
}

/// 单次布局即可同步判断是否超长并折叠，避免首帧全高再收缩导致的滚动跳动。
/// 子视图顺序：0 = 文本容器，1 = 底部渐隐遮罩，2 = 展开/收起按钮。
private struct CollapsibleUserTextLayout: Layout {
    let isExpanded: Bool
    let collapsedMaxHeight: CGFloat
    let overflowTolerance: CGFloat
    let fadeHeight: CGFloat
    let footerSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return .zero }
        let textNatural = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let isOverflowing = textNatural.height > collapsedMaxHeight + overflowTolerance
        guard isOverflowing else { return textNatural }

        let footerSize = subviews[2].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let visibleTextHeight = isExpanded ? textNatural.height : collapsedMaxHeight
        let width = max(textNatural.width, footerSize.width)
        let height = visibleTextHeight + footerSpacing + footerSize.height
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let textNatural = subviews[0].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        let isOverflowing = textNatural.height > collapsedMaxHeight + overflowTolerance

        guard isOverflowing else {
            subviews[0].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: nil)
            )
            subviews[1].place(at: bounds.origin, anchor: .topLeading, proposal: .zero)
            subviews[2].place(at: bounds.origin, anchor: .topLeading, proposal: .zero)
            return
        }

        let visibleTextHeight = isExpanded ? textNatural.height : collapsedMaxHeight
        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: isExpanded ? nil : collapsedMaxHeight)
        )

        if isExpanded {
            subviews[1].place(at: bounds.origin, anchor: .topLeading, proposal: .zero)
        } else {
            let actualFadeHeight = min(fadeHeight, visibleTextHeight)
            subviews[1].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + visibleTextHeight - actualFadeHeight),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: actualFadeHeight)
            )
        }

        let footerSize = subviews[2].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        subviews[2].place(
            at: CGPoint(x: bounds.maxX - footerSize.width, y: bounds.minY + visibleTextHeight + footerSpacing),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: footerSize.width, height: footerSize.height)
        )
    }
}

struct ClaudeMessageRow: View, Equatable {
    let message: ClaudeChatMessage
    let isLastAssistant: Bool
    var isPreview = false
    var bodySize: CGFloat = ClaudeChatTypography.bodySize
    var fontScale: String = ClaudeConversationFontSize.current.rawValue
    var onRegenerate: () -> Void = {}
    var onDetails: (ClaudeResponseDetailsKind) -> Void = { _ in }
    var onShare: () -> Void = {}
    var onSelectText: () -> Void = {}
    var onEdit: (() -> Void)?
    var onPreviewImage: ((UIImage, String) -> Void)? = nil
    var outgoingFrame: ((CGRect) -> Void)?

    @State private var copied = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func == (lhs: ClaudeMessageRow, rhs: ClaudeMessageRow) -> Bool {
        lhs.message == rhs.message &&
        lhs.isLastAssistant == rhs.isLastAssistant &&
        lhs.isPreview == rhs.isPreview &&
        lhs.bodySize == rhs.bodySize &&
        lhs.fontScale == rhs.fontScale &&
        (lhs.onEdit != nil) == (rhs.onEdit != nil) &&
        (lhs.outgoingFrame != nil) == (rhs.outgoingFrame != nil)
    }

    var body: some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 52)
                userBubble
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if !isPreview && hasThinkingRow {
                    thinkingRow
                }
                if !isPreview, let queries = message.details.searchQueries, !queries.isEmpty {
                    Button {
                        ClaudeHaptics.impact()
                        onDetails(.search)
                    } label: {
                        HStack(spacing: 8) {
                            ClaudeGlyph.globe.sized(17)
                            Text("搜索了网页")
                                .font(BoardFont.sans(14))
                            detailChevron
                        }
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if !message.content.isEmpty {
                    ClaudeMarkdownView(text: message.content, bodySize: bodySize, fontScale: fontScale).equatable()
                    if message.isStreaming {
                        ClaudeThinkingDots()
                            .padding(.top, 2)
                    }
                } else if let err = message.errorMessage, !err.isEmpty {
                    Text(err)
                        .font(BoardFont.font(14.5))
                        .foregroundStyle(ClaudePalette.destructive)
                        .padding(.vertical, 4)
                }

                if !isPreview && !message.isStreaming && !message.content.isEmpty {
                    actionRow
                        .transition(.opacity.combined(with: .offset(y: 4)))
                }
            }
            .animation(ClaudeMotion.resolve(ClaudeMotion.gentle, reduceMotion: reduceMotion), value: message.isStreaming)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var userBubble: some View {
        let attachments = message.resolvedAttachments
        let hasText = !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let bubble = VStack(alignment: .trailing, spacing: 6) {
            if !attachments.isEmpty {
                ClaudeMessageAttachmentsView(
                    attachments: attachments,
                    onOpenImage: onPreviewImage
                )
            }
            if hasText {
                ClaudeUserBubble(text: message.content, fontSize: bodySize)
            }
        }
        if isPreview {
            bubble
        } else if let outgoingFrame {
            bubble
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .named("claude-chat"))
                } action: { frame in
                    outgoingFrame(frame)
                }
                .hidden()
                .accessibilityHidden(true)
        } else {
            bubble
                .contentShape(.contextMenuPreview, ClaudeUserBubble.shape)
                .contextMenu {
                    if hasText {
                        Button {
                            UIPasteboard.general.string = message.content
                            ClaudeHaptics.impact()
                        } label: {
                            Label("复制", image: "ClaudeIconCopy")
                        }
                        Button { onShare() } label: {
                            Label("发送到", image: "ClaudeIconMessageForward")
                        }
                        Button { onSelectText() } label: {
                            Label("选择文本", image: "ClaudeIconMessageSelection")
                        }
                    }
                    if let onEdit, hasText {
                        Button { onEdit() } label: {
                            Label("编辑", image: "ClaudeIconRename")
                        }
                    }
                }
        }
    }

    private var isThinking: Bool { message.isStreaming && message.content.isEmpty }

    private var hasThinkingRow: Bool {
        isThinking || !message.thinking.isEmpty || !(message.details.summary ?? []).isEmpty
    }

    private var thinkingRow: some View {
        let label = isThinking
            ? (message.thinkingHighlights.last ?? "思考中…")
            : (message.details.summary?.last ?? message.thinkingTitle)
        return ClaudeActivityRow(title: label, isRunning: isThinking) {
            onDetails(isThinking ? .summary : .thinking)
        }
    }

    private var detailChevron: some View {
        ClaudeGlyph.chevron.sized(11)
            .accessibilityHidden(true)
    }

    private var actionRow: some View {
        let sources = message.sourceLinks
        return HStack(spacing: 16) {
            Button {
                UIPasteboard.general.string = message.content
                ClaudeHaptics.soft()
                withAnimation(ClaudeMotion.quick) { copied = true }
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    withAnimation(ClaudeMotion.quick) { copied = false }
                }
            } label: {
                HStack(spacing: 4) {
                    ClaudeResponseActionIcon(action: copied ? .checked : .copy)
                    if copied {
                        Text("已复制")
                            .font(BoardFont.sans(12.5))
                    }
                }
                .foregroundStyle(ClaudePalette.secondaryInk)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.claudePressIcon)
            .accessibilityLabel("复制回复")

            if isLastAssistant {
                Button(action: onRegenerate) {
                    ClaudeResponseActionIcon(action: .regenerate)
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.claudePressIcon)
                .accessibilityLabel("重新生成")
            }
            if !sources.isEmpty {
                Button {
                    ClaudeHaptics.soft()
                    onDetails(.sources)
                } label: {
                    HStack(spacing: 4) {
                        HStack(spacing: -5) {
                            ForEach(sources.prefix(3)) { source in
                                ClaudeSourceIcon(source: source, size: 18)
                            }
                        }
                        Text("\(sources.count) 个来源")
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .lineLimit(1)
                    }
                    .frame(minHeight: 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.claudePress)
            }
        }
        .padding(.top, 2)
    }
}

enum ClaudeResponseDetailsKind: String {
    case summary, thinking, search, sources

    var detents: Set<PresentationDetent> {
        switch self {
        case .summary: [.fraction(0.64), .large]
        case .thinking, .search: [.fraction(0.56), .large]
        case .sources: [.large]
        }
    }
}

private struct ClaudeResponseDetailsRoute: Identifiable {
    let messageID: String
    let kind: ClaudeResponseDetailsKind
    var id: String { "\(messageID)-\(kind.rawValue)" }
}

struct ClaudeActivitySheet<Content: View>: View {
    let title: String
    var topPadding: CGFloat = 10
    var confirm: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20, content: content)
                    .padding(.horizontal, 20)
                    .padding(.top, topPadding)
                    .padding(.bottom, 10)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ClaudeToolbarCloseButton(accessibilityLabel: "关闭\(title)") { dismiss() }
                }
                if let confirm {
                    ToolbarItem(placement: .topBarTrailing) {
                        ClaudeToolbarSaveButton(accessibilityLabel: "完成", canSave: true, action: confirm)
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
        }
    }
}

struct ClaudeActivityRow: View {
    let title: String
    let isRunning: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            ClaudeHaptics.impact()
            action()
        } label: {
            HStack(spacing: 8) {
                Group {
                    if isRunning { ClaudeThinkingDots() }
                    else { ClaudeGlyph.history.sized(ClaudeGlyph.Size.text) }
                }
                .frame(width: 23, alignment: .leading)
                .accessibilityHidden(true)
                Group {
                    if isRunning { ClaudeThinkingLabel(text: title) }
                    else { Text(title) }
                }
                .font(BoardFont.sans(14))
                .lineLimit(1)
                .contentTransition(.opacity)
                ClaudeGlyph.chevron.sized(11).accessibilityHidden(true)
            }
            .foregroundStyle(ClaudePalette.secondaryInk)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : ClaudeMotion.snappy, value: title)
        }
        .buttonStyle(.plain)
        .accessibilityHint(isRunning ? "打开思考摘要" : "打开思考过程")
    }
}

private struct ClaudeResponseDetailsSheet: View {
    let store: ClaudeChatStore
    let route: ClaudeResponseDetailsRoute
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(ClaudeLinkOpenMode.preferenceKey) private var linkOpenModeRaw = ClaudeLinkOpenMode.defaultBrowser.rawValue
    @AppStorage(ClaudeConversationFontSize.preferenceKey) private var conversationFontSizeRaw = ClaudeConversationFontSize.standard.rawValue
    @State private var inAppBrowserURL: IdentifiedURL?

    private var conversationFontScale: String {
        ClaudeConversationFontSize.resolved(from: conversationFontSizeRaw).rawValue
    }

    var body: some View {
        if let message = store.messages.first(where: { $0.id == route.messageID }) {
            let title = sheetTitle(for: message)
            ClaudeActivitySheet(title: title, topPadding: route.kind == .sources ? 0 : 10) {
            switch route.kind {
            case .summary:
                summary(message)
                    .padding(.horizontal, 6)
            case .thinking:
                ClaudeMarkdownView(text: message.details.summary?.joined(separator: "\n\n") ?? message.thinking, fontScale: conversationFontScale)
                    .padding(.horizontal, 6)
            case .search:
                if let queries = message.details.searchQueries, !queries.isEmpty {
                    sectionLabel("输入")
                    Text(queries.joined(separator: "\n"))
                        .font(BoardFont.sans(15))
                        .foregroundStyle(ClaudePalette.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(ClaudePalette.surface, in: .rect(cornerRadius: 22))
                        .overlay { RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(ClaudePalette.border, lineWidth: 0.5) }
                }
                if !message.sourceLinks.isEmpty {
                    sectionLabel("输出")
                    sourceCard(message.sourceLinks)
                }
            case .sources:
                sourceCard(message.sourceLinks)
            }
            }
            .sheet(item: $inAppBrowserURL) { target in
                ClaudeSafariView(url: target.url)
                    .ignoresSafeArea()
            }
            .environment(\.openURL, OpenURLAction { url in
                if linkOpenModeRaw == ClaudeLinkOpenMode.inAppBrowser.rawValue,
                   let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                    inAppBrowserURL = IdentifiedURL(url: url)
                    return .handled
                }
                return .systemAction
            })
        }
    }

    private func sheetTitle(for message: ClaudeChatMessage) -> String {
        switch route.kind {
        case .summary: "摘要"
        case .thinking: message.thinkingTitle
        case .search: "已搜索网页"
        case .sources: "来源"
        }
    }

    private func summary(_ message: ClaudeChatMessage) -> some View {
        let items = message.thinkingHighlights
        let waiting = message.isStreaming && message.content.isEmpty
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, text in
                summaryRow(text, continuing: index + 1 < items.count || waiting, waiting: false)
                    .transition(.offset(y: 5).combined(with: .opacity))
            }
            if waiting {
                summaryRow("思考中…", continuing: false, waiting: true)
            }
        }
        .animation(reduceMotion ? nil : ClaudeMotion.snappy, value: items)
    }

    private func summaryRow(_ text: String, continuing: Bool, waiting: Bool) -> some View {
        HStack(alignment: .top, spacing: 19) {
            VStack(spacing: 12) {
                Circle()
                    .fill(ClaudePalette.placeholderInk)
                    .frame(width: 7, height: 7)
                if continuing {
                    Capsule().fill(ClaudePalette.separator).frame(width: 2)
                }
            }
            .padding(.top, 7)
            .padding(.bottom, 3)
            .frame(width: 16)
            .accessibilityHidden(true)
            Group {
                if waiting {
                    ClaudeThinkingLabel(text: text)
                } else {
                    Text(text).foregroundStyle(ClaudePalette.ink)
                }
            }
                .font(BoardFont.sans(16))
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 22)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func sourceCard(_ sources: [ClaudeChatSource]) -> some View {
        VStack(spacing: 0) {
            ForEach(sources) { source in
                if source.id != sources.first?.id {
                    ClaudeDivider(leading: 43)
                }
                Link(destination: source.url) {
                    HStack(alignment: .top, spacing: 8) {
                        ClaudeSourceIcon(source: source, size: 17)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(source.label)
                                .font(BoardFont.sans(16))
                                .foregroundStyle(ClaudePalette.ink)
                                .lineLimit(1)
                            Text(source.host)
                                .font(BoardFont.sans(12))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 17)
                    .padding(.vertical, 13.5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .claudeCard()
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(BoardFont.sans(13))
            .foregroundStyle(ClaudePalette.secondaryInk)
            .padding(.leading, 14)
    }
}

private struct ClaudeSourceIcon: View {
    let source: ClaudeChatSource
    let size: CGFloat

    var body: some View {
        let host = source.host
        let name = host.hasPrefix("www.") ? host.dropFirst(4) : host[...]
        Text(String(name.prefix(1)).uppercased())
            .font(BoardFont.sans(size * 0.55, weight: .semibold))
            .foregroundStyle(ClaudePalette.mutedInk)
            .frame(width: size, height: size)
            .background(ClaudePalette.warmSand, in: Circle())
            .overlay { Circle().strokeBorder(ClaudePalette.border, lineWidth: 0.5) }
            .accessibilityHidden(true)
    }
}

private extension ClaudeChatMessage {
    var thinkingTitle: String {
        guard let seconds = details.thinkingSeconds else { return "思考过程" }
        return "思考了 \(seconds) 秒"
    }
}

private struct ClaudeThinkingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            HStack(spacing: 2.5) {
                ForEach(0..<3) { index in
                    let time = timeline.date.timeIntervalSinceReferenceDate
                    let phase = reduceMotion ? 1 : 0.62 + 0.38 * sin(time * 7 - Double(index))
                    Circle()
                        .fill(BoardTheme.accent)
                        .frame(width: 3.5, height: 3.5)
                        .scaleEffect(phase)
                        .opacity(phase)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

private struct ClaudeThinkingLabel: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            Text(text).foregroundStyle(ClaudePalette.secondaryInk)
        } else {
            TimelineView(.animation) { timeline in
                let cycle = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.8)
                let position = cycle / 1.8 * 1.6 - 0.6
                Text(text)
                    .foregroundStyle(
                        LinearGradient(
                            colors: [ClaudePalette.secondaryInk, ClaudePalette.ink, ClaudePalette.secondaryInk],
                            startPoint: UnitPoint(x: position, y: 0.5),
                            endPoint: UnitPoint(x: position + 0.6, y: 0.5)
                        )
                    )
            }
        }
    }
}

private struct ClaudeThinkingEffortSheet: View {
    @Binding var selection: ClaudeThinkingEffort
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Text("思考强度")
                    .font(BoardFont.sans(17, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                HStack {
                    ClaudeCircleIconButton(accessibilityLabel: "关闭思考强度", size: 44, hitSize: 44) {
                        dismiss()
                    } label: {
                        ClaudeGlyph.back.sized(ClaudeGlyph.Size.control).foregroundStyle(ClaudePalette.iconInk)
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 18)

            VStack(spacing: 0) {
                ForEach(Array(ClaudeThinkingEffort.allCases.enumerated()), id: \.element.id) { index, level in
                    if index > 0 {
                        ClaudeDivider(leading: 20, trailing: 20)
                    }
                    ClaudeSelectionRow(title: level.title, selected: selection == level) {
                        if selection != level {
                            selection = level
                            ClaudeHaptics.impact()
                        }
                        dismiss()
                    } accessory: {
                        if level.isRecommended {
                            Text("推荐")
                                .font(BoardFont.sans(12, weight: .medium))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(ClaudePalette.composerPlusFill))
                        } else if level.isHighCostWarning {
                            HStack(spacing: 4) {
                                ClaudeGlyph.warning.sized(11)
                                Text("耗时更长")
                                    .font(BoardFont.sans(12, weight: .medium))
                            }
                            .foregroundStyle(
                                colorScheme == .dark
                                    ? Color(red: 0.96, green: 0.78, blue: 0.42)
                                    : Color(red: 0.54, green: 0.34, blue: 0.06)
                            )
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(
                                Capsule().fill(
                                    colorScheme == .dark
                                        ? Color(red: 0.42, green: 0.30, blue: 0.10).opacity(0.55)
                                        : Color(red: 0.95, green: 0.87, blue: 0.67)
                                )
                            )
                        }
                    }
                }
            }
            .claudeCard()
            .padding(.horizontal, 20)

            Text("投入程度越高，回复越详尽，但耗时越长，且会更快消耗您的使用限额。")
                .font(BoardFont.sans(13))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .lineSpacing(3)
                .padding(.horizontal, 40)
                .padding(.top, 14)

            Spacer(minLength: 0)
        }
    }
}

private struct ClaudeIncognitoInfoSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        ClaudeGhostIcon(style: .activeDisc)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("无痕模式说明")
                                .font(BoardFont.sans(17, weight: .semibold))
                                .foregroundStyle(ClaudePalette.ink)
                            Text("仅在本次本地会话内保留上下文")
                                .font(BoardFont.sans(13))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                    }
                    .padding(.bottom, 4)

                    VStack(alignment: .leading, spacing: 12) {
                        infoRow("不写入历史库", "无痕对话消息不会保存到本地缓存或 Mac 网关的 SQLite 会话数据库。")
                        ClaudeDivider()
                        infoRow("不跨会话记忆", "无痕对话不会进入历史列表、搜索结果或项目上下文。")
                        ClaudeDivider()
                        infoRow("保留个人指令", "您的称呼与个人指令仍可用于本次回复风格（关闭窗口即结束）。")
                    }
                    .claudeCard(padded: true)
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 28)
            }
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .navigationTitle("无痕模式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ClaudeToolbarCloseButton(accessibilityLabel: "关闭说明") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.height(370)])
        .presentationCornerRadius(ClaudeRadius.sheet)
        .presentationDragIndicator(.hidden)
        .presentationBackground(ClaudePalette.canvas)
    }

    private func infoRow(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(BoardFont.sans(15, weight: .medium))
                .foregroundStyle(ClaudePalette.ink)
            Text(detail)
                .font(BoardFont.sans(13.5))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .lineSpacing(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private enum ClaudeAttachmentImageCache {
    static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 80
        return c
    }()

    static func image(for item: ClaudeChatAttachment) -> UIImage? {
        guard item.isImage, let b64 = item.thumbnailBase64 ?? item.dataBase64 else { return nil }
        let key = "\(item.id)_\(b64.count)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let data = Data(base64Encoded: b64), let decoded = UIImage(data: data) else { return nil }
        cache.setObject(decoded, forKey: key)
        return decoded
    }
}

private struct ClaudeMessageAttachmentsView: View {
    let attachments: [ClaudeChatAttachment]
    var onOpenImage: ((UIImage, String) -> Void)? = nil

    var body: some View {
        let images = attachments.filter(\.isImage)
        let files = attachments.filter { !$0.isImage }
        VStack(alignment: .trailing, spacing: 6) {
            if !images.isEmpty {
                let tileSize: CGFloat = images.count == 1 ? 140 : (images.count == 2 ? 104 : 84)
                let columns = Array(repeating: GridItem(.fixed(tileSize), spacing: 6), count: min(images.count, 3))
                LazyVGrid(columns: columns, alignment: .trailing, spacing: 6) {
                    ForEach(images) { item in
                        imageCard(item, size: tileSize)
                    }
                }
            }
            ForEach(files) { item in
                HStack(spacing: 8) {
                    ClaudeGlyph.paperclip.sized(13)
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.name)
                            .font(BoardFont.sans(13, weight: .medium))
                            .foregroundStyle(ClaudePalette.ink)
                            .lineLimit(1)
                        Text(item.formattedSize)
                            .font(BoardFont.sans(11))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(ClaudePalette.border, lineWidth: 0.5)
                }
            }
        }
    }

    @ViewBuilder
    private func imageCard(_ item: ClaudeChatAttachment, size: CGFloat) -> some View {
        if let uiImage = ClaudeAttachmentImageCache.image(for: item) {
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            Button {
                ClaudeHaptics.impact()
                onOpenImage?(uiImage, item.name)
            } label: {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(shape)
                    .overlay {
                        shape.strokeBorder(ClaudePalette.border, lineWidth: 0.5)
                    }
                    .contentShape(shape)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("查看大图 \(item.name)")
            .contextMenu {
                Button {
                    onOpenImage?(uiImage, item.name)
                } label: {
                    Label("查看大图", image: "ClaudeIconPhoto")
                }
                Button {
                    UIPasteboard.general.image = uiImage
                    ClaudeHaptics.success()
                } label: {
                    Label("复制图片", image: "ClaudeIconCopy")
                }
            } preview: {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 340, maxHeight: 440)
            }
        } else {
            HStack(spacing: 6) {
                ClaudeGlyph.photo.sized(13)
                    .foregroundStyle(ClaudePalette.secondaryInk)
                Text(item.name)
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(ClaudePalette.border, lineWidth: 0.5)
            }
        }
    }
}

private struct ChatCameraPicker: UIViewControllerRepresentable {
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
