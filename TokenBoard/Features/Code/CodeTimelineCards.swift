import AVKit
import SwiftUI
import UIKit
import WebKit

// MARK: - 通用附件渲染条（支持图片、音视频、pasted-text 折叠预览、文件类型图标与体积）

struct CodeAttachmentRichStrip: View {
    let store: CodeStore
    let attachments: [CodeTimelineAttachment]
    let alignment: HorizontalAlignment
    let onPreviewImage: (UIImage, String) -> Void
    let onPreviewFileURL: (URL) -> Void

    var body: some View {
        VStack(alignment: alignment, spacing: 8) {
            ForEach(Array(attachments.enumerated()), id: \.offset) { _, attachment in
                if isImage(attachment), attachment.id != nil {
                    CodeAttachmentThumbnail(store: store, attachment: attachment) { image in
                        onPreviewImage(image, attachment.name)
                    }
                } else if isVideo(attachment) || isAudio(attachment) {
                    CodeAttachmentMediaPlayerCard(
                        attachment: attachment,
                        isAudioOnly: isAudio(attachment)
                    )
                } else {
                    CodeFileAttachmentChip(
                        store: store,
                        attachment: attachment,
                        onPreviewFileURL: onPreviewFileURL
                    )
                }
            }
        }
    }

    private func isImage(_ att: CodeTimelineAttachment) -> Bool {
        att.kind == "image" || att.mimeType.lowercased().hasPrefix("image/")
    }

    private func isVideo(_ att: CodeTimelineAttachment) -> Bool {
        if att.kind == "video" || att.mimeType.lowercased().hasPrefix("video/") { return true }
        let ext = (att.name as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "webm"].contains(ext)
    }

    private func isAudio(_ att: CodeTimelineAttachment) -> Bool {
        if att.kind == "audio" || att.mimeType.lowercased().hasPrefix("audio/") { return true }
        let ext = (att.name as NSString).pathExtension.lowercased()
        return ["mp3", "wav", "m4a", "aac", "flac", "ogg"].contains(ext)
    }
}

private struct CodeAttachmentMediaPlayerCard: View {
    let attachment: CodeTimelineAttachment
    let isAudioOnly: Bool

    @State private var player: AVPlayer?
    @State private var isLoading = true
    @State private var errorText: String?

    private var displayName: String {
        let base = (attachment.name as NSString).lastPathComponent
        return base.isEmpty ? (isAudioOnly ? "音频附件" : "视频录屏") : base
    }

    var body: some View {
        Group {
            if let player {
                if isAudioOnly {
                    ClaudeInlineAudioBar(player: player, title: displayName)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        VideoPlayer(player: player)
                            .frame(height: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.8)
                            )
                        HStack(spacing: 6) {
                            Image(systemName: "video.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                            Text(displayName)
                                .font(BoardFont.sans(12))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .lineLimit(1)
                            if let size = attachment.sizeBytes, size > 0 {
                                Text("· \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))")
                                    .font(BoardFont.sans(11.5))
                                    .foregroundStyle(ClaudePalette.placeholderInk)
                            }
                        }
                    }
                }
            } else if isLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在加载 \(displayName)…")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.8)
                )
            } else {
                HStack(spacing: 8) {
                    Image(systemName: isAudioOnly ? "waveform" : "video.slash")
                        .font(.system(size: 13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Text(errorText ?? "无法加载 \(displayName)")
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .task(id: attachment.id ?? attachment.name) { await load() }
        .onDisappear { player?.pause() }
    }

    private func load() async {
        isLoading = true
        errorText = nil
        defer { isLoading = false }
        let ext = (displayName as NSString).pathExtension.lowercased()
        let fallbackExt = isAudioOnly ? "m4a" : "mp4"
        do {
            let data: Data
            if let id = attachment.id, !id.isEmpty {
                data = try await T3CodeBackend.shared.attachmentData(
                    attachmentId: id,
                    fileName: displayName,
                    mimeType: attachment.mimeType
                )
            } else if attachment.name.hasPrefix("/") {
                let payload = try await MacFileClient.shared.read(path: attachment.name)
                guard let raw = payload.rawData else {
                    errorText = "媒体文件为空"
                    return
                }
                data = raw
            } else {
                errorText = "缺少附件来源"
                return
            }
            guard let url = QuickLookPreviewCache.write(
                data: data,
                name: displayName,
                defaultExtension: ext.isEmpty ? fallbackExt : ext
            ) else {
                errorText = "缓存媒体失败"
                return
            }
            player = AVPlayer(url: url)
        } catch {
            errorText = error.localizedDescription
        }
    }
}

private struct CodeFileAttachmentChip: View {
    let store: CodeStore
    let attachment: CodeTimelineAttachment
    let onPreviewFileURL: (URL) -> Void

    @State private var isExpandedPastedText = false
    @State private var pastedTextContent: String?
    @State private var isLoadingText = false

    private var isPastedText: Bool {
        let lower = attachment.name.lowercased()
        return lower.contains("pasted-text") || lower.hasPrefix("pasted_")
            || (attachment.mimeType.lowercased() == "text/plain" && (attachment.sizeBytes ?? 0) <= 200_000)
    }

    private var iconName: String {
        let ext = (attachment.name as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "doc.richtext"
        case "swift", "ts", "tsx", "js", "jsx", "py", "rs", "go", "json", "yaml", "yml", "html", "css":
            return "chevron.left.forwardslash.chevron.right"
        case "md", "txt", "log", "csv": return "doc.text"
        case "zip", "tar", "gz", "7z": return "archivebox"
        default: return "paperclip"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    guard let id = attachment.id else { return }
                    ClaudeHaptics.selection()
                    if isPastedText {
                        withAnimation(.snappy(duration: 0.2)) {
                            isExpandedPastedText.toggle()
                        }
                        if isExpandedPastedText && pastedTextContent == nil {
                            Task { await loadPastedText(id: id) }
                        }
                    } else {
                        Task {
                            if let url = await store.attachmentFileURL(id: id, name: attachment.name) {
                                onPreviewFileURL(url)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: iconName)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(BoardTheme.accent)
                        Text(attachment.name)
                            .font(BoardFont.sans(12.5, weight: .medium))
                            .foregroundStyle(ClaudePalette.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let size = attachment.sizeBytes, size > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                                .font(BoardFont.mono(11))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                        if isPastedText {
                            Image(systemName: isExpandedPastedText ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(ClaudePalette.border.opacity(0.7), lineWidth: 0.7)
                    )
                }
                .buttonStyle(.plain)
                .disabled(attachment.id == nil)

                if isPastedText, let id = attachment.id {
                    Button {
                        ClaudeHaptics.selection()
                        Task {
                            if let url = await store.attachmentFileURL(id: id, name: attachment.name) {
                                onPreviewFileURL(url)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .frame(width: 28, height: 28)
                            .background(ClaudePalette.surface, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("全屏预览文本")
                }
            }

            if isExpandedPastedText {
                if isLoadingText {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("正在读取文本内容…")
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    .padding(10)
                } else if let text = pastedTextContent {
                    ScrollView {
                        Text(text)
                            .font(BoardFont.mono(12))
                            .foregroundStyle(ClaudePalette.ink)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 200)
                    .padding(10)
                    .background(ClaudePalette.composerPlusFill.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
    }

    private func loadPastedText(id: String) async {
        isLoadingText = true
        defer { isLoadingText = false }
        if let data = try? await T3CodeBackend.shared.attachmentData(
            attachmentId: id,
            fileName: attachment.name,
            mimeType: attachment.mimeType
        ), let decoded = String(data: data, encoding: .utf8) {
            pastedTextContent = decoded
        } else {
            pastedTextContent = "（无法读取文本内容）"
        }
    }
}

// MARK: - 工具查看/产出的图片缩略图条（P0-3）

struct CodeViewedImagesStrip: View {
    let images: [CodeToolOutputImage]
    let title: String?

    @State private var loaded: [String: UIImage] = [:]
    @State private var fullscreen: IdentifiablePreviewImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title, !title.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 11.5))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Text(title)
                        .font(BoardFont.sans(12, weight: .medium))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(images) { item in
                        Button {
                            if let img = loaded[item.id] {
                                ClaudeHaptics.selection()
                                fullscreen = IdentifiablePreviewImage(
                                    image: img,
                                    title: item.label ?? "图片"
                                )
                            }
                        } label: {
                            ZStack {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(ClaudePalette.surface)
                                if let img = loaded[item.id] {
                                    Image(uiImage: img)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                } else {
                                    ProgressView().controlSize(.mini)
                                }
                            }
                            .frame(width: 76, height: 76)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(ClaudePalette.border.opacity(0.75), lineWidth: 0.8)
                            )
                        }
                        .buttonStyle(.plain)
                        .task(id: item.id) { await loadImage(item) }
                    }
                }
            }
        }
        .fullScreenCover(item: $fullscreen) { target in
            FullscreenImageViewer(image: target.image, title: target.title) {
                fullscreen = nil
            }
        }
    }

    private func loadImage(_ item: CodeToolOutputImage) async {
        guard loaded[item.id] == nil else { return }
        if let b64 = item.dataBase64,
           let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
           let img = UIImage(data: data) {
            loaded[item.id] = img
            return
        }
        if let attId = item.attachmentId, !attId.isEmpty,
           let data = try? await T3CodeBackend.shared.attachmentData(
               attachmentId: attId,
               fileName: item.label ?? "image.png",
               mimeType: item.mimeType ?? "image/png"
           ),
           let img = UIImage(data: data) {
            loaded[item.id] = img
            return
        }
        if let path = item.path, !path.isEmpty,
           let payload = try? await MacFileClient.shared.read(path: path),
           let data = payload.rawData,
           let img = UIImage(data: data) {
            loaded[item.id] = img
        }
    }
}

// MARK: - 敏感凭据请求卡（secret_request，P0-6）

struct CodeSecretRequestCard: View {
    let itemId: String
    let info: CodeSecretRequestInfo
    let onSubmit: (_ secret: String?, _ values: [String: String]?, _ decline: Bool) async -> Bool

    @State private var singleValue = ""
    @State private var multiValues: [String: String] = [:]
    @State private var revealedFields: Set<String> = []
    @State private var isSubmitting = false

    private var isPending: Bool { info.status == "pending" }

    private var canSubmit: Bool {
        if let fields = info.fields, !fields.isEmpty {
            return fields.allSatisfy { field in
                field.isOptional || !(multiValues[field.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
        return !singleValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        if !isPending {
            statusPill
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(BoardTheme.accent)
                    Text(info.label)
                        .font(BoardFont.sans(14.5, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink)
                    Spacer(minLength: 4)
                    if isSubmitting { ProgressView().controlSize(.mini) }
                }

                if !info.reason.isEmpty {
                    Text(info.reason)
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let urlStr = info.url, let url = URL(string: urlStr) {
                    Link(destination: url) {
                        Label("打开凭据来源页面", systemImage: "safari")
                            .font(BoardFont.sans(12.5, weight: .medium))
                            .foregroundStyle(BoardTheme.accent)
                    }
                }

                if let fields = info.fields, !fields.isEmpty {
                    ForEach(fields) { field in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(field.label + (field.isOptional ? "（可选）" : ""))
                                .font(BoardFont.sans(12, weight: .medium))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                            secretInputRow(
                                key: field.name,
                                placeholder: field.placeholder ?? "输入 \(field.label)",
                                isSecret: field.isSecret,
                                text: Binding(
                                    get: { multiValues[field.name] ?? "" },
                                    set: { multiValues[field.name] = $0 }
                                )
                            )
                        }
                    }
                } else {
                    secretInputRow(
                        key: "__single__",
                        placeholder: info.placeholder ?? "输入凭据内容",
                        isSecret: true,
                        text: $singleValue
                    )
                }

                HStack(spacing: 10) {
                    Button {
                        ClaudeHaptics.impact()
                        Task {
                            isSubmitting = true
                            _ = await onSubmit(nil, nil, true)
                            isSubmitting = false
                        }
                    } label: {
                        Text("拒绝")
                            .font(BoardFont.sans(13.5, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(ClaudePalette.composerPlusFill, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        ClaudeHaptics.impact()
                        Task {
                            isSubmitting = true
                            let ok: Bool
                            if let fields = info.fields, !fields.isEmpty {
                                let filtered = multiValues.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                                ok = await onSubmit(nil, filtered, false)
                            } else {
                                ok = await onSubmit(singleValue, nil, false)
                            }
                            if ok {
                                singleValue = ""
                                multiValues = [:]
                            }
                            isSubmitting = false
                        }
                    } label: {
                        Text("安全保存")
                            .font(BoardFont.sans(13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(canSubmit ? BoardTheme.accent : ClaudePalette.disabledSendFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSubmit)
                }
            }
            .disabled(isSubmitting)
            .padding(14)
            .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(BoardTheme.accent.opacity(0.4), lineWidth: 1)
            )
        }
    }

    private func secretInputRow(key: String, placeholder: String, isSecret: Bool, text: Binding<String>) -> some View {
        let revealed = !isSecret || revealedFields.contains(key)
        return HStack(spacing: 8) {
            Group {
                if revealed {
                    TextField(placeholder, text: text)
                } else {
                    SecureField(placeholder, text: text)
                }
            }
            .font(BoardFont.mono(13.5))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .foregroundStyle(ClaudePalette.ink)

            if isSecret {
                Button {
                    if revealedFields.contains(key) {
                        revealedFields.remove(key)
                    } else {
                        revealedFields.insert(key)
                    }
                } label: {
                    Image(systemName: revealed ? "eye.slash" : "eye")
                        .font(.system(size: 13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(ClaudePalette.searchField, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(ClaudePalette.border, lineWidth: 0.5)
        )
    }

    private var statusPill: some View {
        let (icon, text, tint): (String, String, Color) = switch info.status {
        case "saved": ("checkmark.shield.fill", "已保存凭据：\(info.label)", ClaudePalette.statusGreen)
        case "declined": ("xmark.shield", "已拒绝提供凭据：\(info.label)", ClaudePalette.secondaryInk)
        default: ("minus.circle", "凭据请求已取消：\(info.label)", ClaudePalette.secondaryInk)
        }
        return HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 12.5))
                .foregroundStyle(tint)
            Text(text)
                .font(BoardFont.sans(12.5, weight: .medium))
                .foregroundStyle(ClaudePalette.secondaryInk)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.6), lineWidth: 0.7)
        )
    }
}

// MARK: - 代理反馈上报卡（feedback_request，P0-7）

struct CodeFeedbackRequestCard: View {
    let info: CodeFeedbackRequestInfo
    let onAnswer: (_ send: Bool, _ includeConversation: Bool) async -> Bool

    @State private var includeConversation = false
    @State private var isSubmitting = false

    var body: some View {
        if info.status != "pending" {
            HStack(spacing: 7) {
                Image(systemName: info.status == "sent" ? "paperplane.fill" : "xmark.circle")
                    .font(.system(size: 12.5))
                    .foregroundStyle(info.status == "sent" ? ClaudePalette.statusGreen : ClaudePalette.secondaryInk)
                Text(info.status == "sent" ? "已发送反馈：\(info.subject)" : "已跳过反馈：\(info.subject)")
                    .font(BoardFont.sans(12.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "bubble.left.and.exclamationmark.bubble.right")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(BoardTheme.accent)
                    Text(info.subject.isEmpty ? "代理反馈报告" : info.subject)
                        .font(BoardFont.sans(14, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink)
                    Spacer(minLength: 4)
                    if isSubmitting { ProgressView().controlSize(.mini) }
                }

                if !info.expected.isEmpty {
                    feedbackDetailRow("预期", info.expected)
                }
                if !info.actual.isEmpty {
                    feedbackDetailRow("实际", info.actual)
                }
                if !info.workaround.isEmpty {
                    feedbackDetailRow("临时方案", info.workaround)
                }

                if info.hasConversationTrace {
                    Toggle("附带完整对话追踪", isOn: $includeConversation)
                        .font(BoardFont.sans(13))
                        .tint(BoardTheme.accent)
                }

                HStack(spacing: 10) {
                    Button {
                        ClaudeHaptics.impact()
                        Task {
                            isSubmitting = true
                            _ = await onAnswer(false, false)
                            isSubmitting = false
                        }
                    } label: {
                        Text("不发送")
                            .font(BoardFont.sans(13.5, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(ClaudePalette.composerPlusFill, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        ClaudeHaptics.impact()
                        Task {
                            isSubmitting = true
                            _ = await onAnswer(true, includeConversation)
                            isSubmitting = false
                        }
                    } label: {
                        Text("发送反馈")
                            .font(BoardFont.sans(13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(BoardTheme.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .disabled(isSubmitting)
            .padding(14)
            .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(BoardTheme.accent.opacity(0.35), lineWidth: 1)
            )
        }
    }

    private func feedbackDetailRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(BoardFont.sans(11.5, weight: .semibold))
                .foregroundStyle(ClaudePalette.secondaryInk)
            Text(value)
                .font(BoardFont.sans(13))
                .foregroundStyle(ClaudePalette.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - 跨机关联（link_request）与跨机移交（handoff_request）请求卡（P0-7）

struct CodeLinkRequestCard: View {
    let info: CodeLinkRequestInfo
    let onDecline: () async -> Bool

    @State private var isSubmitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "link.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(info.status == "linked" ? ClaudePalette.statusGreen : BoardTheme.accent)
                Text(info.label ?? info.linkedLabel ?? info.hint ?? "关联远程环境")
                    .font(BoardFont.sans(14, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer(minLength: 4)
                Text(statusText(info.status))
                    .font(BoardFont.sans(11.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(ClaudePalette.composerPlusFill, in: Capsule())
            }
            if !info.reason.isEmpty {
                Text(info.reason)
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.mutedInk)
            }
            if let url = info.url, !url.isEmpty {
                Text(url)
                    .font(BoardFont.mono(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            if let failure = info.failure, !failure.isEmpty {
                Text(failure)
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.destructive)
            }
            if info.status == "pending" {
                HStack(spacing: 10) {
                    Text("请在 Mac 端 T3 完成设备配对，或在此拒绝。")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                    Button {
                        ClaudeHaptics.impact()
                        Task {
                            isSubmitting = true
                            _ = await onDecline()
                            isSubmitting = false
                        }
                    } label: {
                        Text("拒绝")
                            .font(BoardFont.sans(13, weight: .medium))
                            .foregroundStyle(ClaudePalette.ink)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(ClaudePalette.composerPlusFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isSubmitting)
                }
            }
        }
        .padding(14)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(ClaudePalette.border.opacity(0.75), lineWidth: 0.8)
        )
    }

    private func statusText(_ status: String) -> String {
        switch status {
        case "pending": return "待确认"
        case "linked": return "已关联"
        case "declined": return "已拒绝"
        case "cancelled": return "已取消"
        case "failed": return "失败"
        default: return status
        }
    }
}

struct CodeHandoffRequestCard: View {
    let info: CodeHandoffRequestInfo
    let onDecline: () async -> Bool

    @State private var isSubmitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.right.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(BoardTheme.accent)
                Text("移交会话至 \(info.acceptedLabel ?? info.label ?? "远程环境")")
                    .font(BoardFont.sans(14, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer(minLength: 4)
                Text(statusText(info.status))
                    .font(BoardFont.sans(11.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(ClaudePalette.composerPlusFill, in: Capsule())
            }
            if let prompt = info.continuationPrompt, !prompt.isEmpty {
                Text(prompt)
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.mutedInk)
                    .lineLimit(4)
            }
            if info.status == "pending" {
                HStack(spacing: 10) {
                    Text("请在 Mac 端 T3 确认移交，或在此拒绝。")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                    Button {
                        ClaudeHaptics.impact()
                        Task {
                            isSubmitting = true
                            _ = await onDecline()
                            isSubmitting = false
                        }
                    } label: {
                        Text("拒绝")
                            .font(BoardFont.sans(13, weight: .medium))
                            .foregroundStyle(ClaudePalette.ink)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(ClaudePalette.composerPlusFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isSubmitting)
                }
            }
        }
        .padding(14)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(ClaudePalette.border.opacity(0.75), lineWidth: 0.8)
        )
    }

    private func statusText(_ status: String) -> String {
        switch status {
        case "pending": return "待移交"
        case "accepted", "completed": return "已移交"
        case "declined": return "已拒绝"
        case "cancelled": return "已取消"
        case "failed": return "失败"
        default: return status
        }
    }
}

// MARK: - 线程级结构化事件卡（notification / thread_created / fork / handoff / subagent / proposed_plan / answered QA / resolved approval / checkpoint）

struct CodeThreadEventCard: View {
    let item: CodeTimelineItem
    let event: CodeThreadEventInfo
    let onOpenThread: (String) -> Void
    let onImplementPlan: (_ planId: String, _ freshContext: Bool) async -> Void
    let onHydrateOmitted: () async -> Void

    @State private var isExpanded = false
    @State private var isWorking = false

    var body: some View {
        switch event.eventKind {
        case "notification":
            notificationCard
        case "thread_created", "fork", "subagent":
            threadLinkCard
        case "handoff":
            handoffCard
        case "proposed_plan":
            planActionBar
        case "user_input_answered":
            answeredQuestionsCard
        case "approval_resolved":
            resolvedApprovalCard
        case "checkpoint":
            checkpointCard
        default:
            EmptyView()
        }
    }

    private var notificationCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: notificationIcon)
                    .font(.system(size: 13))
                    .foregroundStyle(notificationTint)
                Text(event.title ?? "通知")
                    .font(BoardFont.sans(13.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer(minLength: 4)
                if let detail = event.detail, !detail.isEmpty {
                    Button {
                        withAnimation(.snappy(duration: 0.18)) { isExpanded.toggle() }
                    } label: {
                        Text(isExpanded ? "收起" : "详情")
                            .font(BoardFont.sans(12, weight: .medium))
                            .foregroundStyle(BoardTheme.accent)
                    }
                    .buttonStyle(.plain)
                }
            }
            if let summary = event.summary, !summary.isEmpty {
                Text(summary)
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.mutedInk)
                    .textSelection(.enabled)
            }
            if isExpanded, let detail = event.detail, !detail.isEmpty {
                Text(detail)
                    .font(BoardFont.mono(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ClaudePalette.composerPlusFill.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .padding(12)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.75), lineWidth: 0.75)
        )
    }

    private var notificationIcon: String {
        switch event.outcome?.lowercased() {
        case "error", "failed": return "exclamationmark.triangle.fill"
        case "success", "completed": return "checkmark.circle.fill"
        default: return "bell.badge.fill"
        }
    }

    private var notificationTint: Color {
        switch event.outcome?.lowercased() {
        case "error", "failed": return ClaudePalette.destructive
        case "success", "completed": return ClaudePalette.statusGreen
        default: return BoardTheme.accent
        }
    }

    private var threadLinkCard: some View {
        let icon: String = switch event.eventKind {
        case "fork": "arrow.triangle.branch"
        case "subagent": "person.2.fill"
        default: "plus.bubble.fill"
        }
        let kindTag: String = switch event.eventKind {
        case "fork": "分叉会话"
        case "subagent": "子代理会话"
        default: "新建会话"
        }
        return Button {
            guard let targetId = event.targetThreadId, !targetId.isEmpty else { return }
            ClaudeHaptics.selection()
            onOpenThread(targetId)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(BoardTheme.accent)
                    .frame(width: 28, height: 28)
                    .background(BoardTheme.accent.opacity(0.12), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(kindTag)
                            .font(BoardFont.sans(11.5, weight: .medium))
                            .foregroundStyle(BoardTheme.accent)
                        if let model = event.targetModel, !model.isEmpty {
                            Text(model)
                                .font(BoardFont.mono(11))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .lineLimit(1)
                        }
                    }
                    Text(event.title ?? "打开目标会话")
                        .font(BoardFont.sans(13.5, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1)
                    if let summary = event.summary, !summary.isEmpty {
                        Text(summary)
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 4)
                if event.outcome == "running" || event.outcome == "in_progress" {
                    ProgressView().controlSize(.mini)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(ClaudePalette.border.opacity(0.75), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
        .disabled(event.targetThreadId == nil)
    }

    private var handoffCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.swap")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(BoardTheme.accent)
                Text(event.title ?? "上下文已移交")
                    .font(BoardFont.sans(13.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer(minLength: 4)
                if let model = event.targetModel, !model.isEmpty {
                    Text(model)
                        .font(BoardFont.mono(11))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineLimit(1)
                }
            }
            if let summary = event.summary, !summary.isEmpty {
                Text(summary)
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.mutedInk)
                    .lineLimit(isExpanded ? nil : 3)
                if summary.count > 120 {
                    Button(isExpanded ? "收起摘要" : "展开摘要") {
                        withAnimation(.snappy(duration: 0.18)) { isExpanded.toggle() }
                    }
                    .font(BoardFont.sans(12, weight: .medium))
                    .foregroundStyle(BoardTheme.accent)
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.75), lineWidth: 0.75)
        )
    }

    private var planActionBar: some View {
        let status = event.planStatus ?? "proposed"
        let isImplemented = status == "implemented" || status == "completed"
        let isStreaming = status == "streaming"
        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: isImplemented ? "checkmark.circle.fill" : "list.bullet.clipboard")
                    .font(.system(size: 13))
                    .foregroundStyle(isImplemented ? ClaudePalette.statusGreen : BoardTheme.accent)
                Text(isImplemented ? "计划已实施" : (isStreaming ? "正在生成计划…" : "待确认实施计划"))
                    .font(BoardFont.sans(12.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
            }
            Spacer(minLength: 4)
            if let planId = event.planId, !planId.isEmpty, !isImplemented, !isStreaming {
                Menu {
                    Button {
                        Task {
                            isWorking = true
                            await onImplementPlan(planId, false)
                            isWorking = false
                        }
                    } label: {
                        Label("在当前上下文实施", systemImage: "play.fill")
                    }
                    Button {
                        Task {
                            isWorking = true
                            await onImplementPlan(planId, true)
                            isWorking = false
                        }
                    } label: {
                        Label("清空旧上下文后实施", systemImage: "sparkles")
                    }
                } label: {
                    HStack(spacing: 5) {
                        if isWorking {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 11))
                        }
                        Text("按计划实施")
                            .font(BoardFont.sans(12.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(BoardTheme.accent, in: Capsule())
                }
                .disabled(isWorking)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(BoardTheme.accent.opacity(isImplemented ? 0.2 : 0.35), lineWidth: 0.8)
        )
    }

    private var answeredQuestionsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.bubble.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(ClaudePalette.statusGreen)
                Text(event.title ?? "已回答提问")
                    .font(BoardFont.sans(12.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            ForEach(event.answeredPairs ?? []) { pair in
                VStack(alignment: .leading, spacing: 2) {
                    Text(pair.question)
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Text(pair.answer)
                        .font(BoardFont.sans(13.5, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.75)
        )
    }

    private var resolvedApprovalCard: some View {
        let outcome = event.outcome?.lowercased() ?? ""
        let accepted = outcome.contains("accept") || outcome == "completed" || outcome == "approved"
        let label = accepted ? "已允许" : (outcome.contains("cancel") ? "已取消" : "已拒绝")
        return HStack(spacing: 8) {
            Image(systemName: accepted ? "checkmark.shield.fill" : "xmark.shield")
                .font(.system(size: 12.5))
                .foregroundStyle(accepted ? ClaudePalette.statusGreen : ClaudePalette.secondaryInk)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(event.title ?? "审批") · \(label)")
                    .font(BoardFont.sans(12.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                if let summary = event.summary, !summary.isEmpty {
                    Text(summary)
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.7)
        )
    }

    private var checkpointCard: some View {
        let count = event.fileCount ?? event.files?.count ?? 0
        let added = event.additions ?? 0
        let removed = event.deletions ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                ClaudeHaptics.selection()
                withAnimation(.snappy(duration: 0.18)) { isExpanded.toggle() }
                if isExpanded && (event.filesOmitted == true || (event.files?.isEmpty ?? true)) {
                    Task {
                        isWorking = true
                        await onHydrateOmitted()
                        isWorking = false
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "flag.checkered")
                        .font(.system(size: 12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Text("检查点 · \(count) 个文件")
                        .font(BoardFont.sans(12.5, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                    if added > 0 || removed > 0 {
                        HStack(spacing: 4) {
                            Text("+\(added)").foregroundStyle(ClaudePalette.statusGreen)
                            Text("-\(removed)").foregroundStyle(ClaudePalette.destructive)
                        }
                        .font(BoardFont.mono(11.5, weight: .semibold))
                    }
                    Spacer(minLength: 4)
                    if isWorking {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded, let files = event.files, !files.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(files.prefix(30), id: \.self) { file in
                        Text(file)
                            .font(BoardFont.mono(11.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.7)
        )
    }
}

// MARK: - MCP App 嵌入式视图卡（t3McpApp，P1-6）

struct CodeMcpAppCard: View {
    let sessionID: String
    let itemID: String
    let app: CodeMcpAppRender

    @State private var htmlContent: String?
    @State private var isLoading = true
    @State private var errorText: String?
    @State private var showsFullscreen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "puzzlepiece.extension.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(BoardTheme.accent)
                Text(app.displayTitle)
                    .font(BoardFont.sans(13.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(1)
                if let server = app.server, !server.isEmpty {
                    Text(server)
                        .font(BoardFont.mono(11))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if htmlContent != nil {
                    Button {
                        ClaudeHaptics.selection()
                        showsFullscreen = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .frame(width: 28, height: 28)
                            .background(ClaudePalette.composerPlusFill, in: Circle())
                    }
                    .buttonStyle(.plain)
                }
            }

            if let htmlContent {
                CodeMcpAppWebView(
                    html: htmlContent,
                    sessionID: sessionID,
                    itemID: itemID,
                    toolInputJSON: app.toolInputJSON,
                    toolOutputJSON: app.toolOutputJSON
                )
                .frame(height: CGFloat(max(200, min(app.height ?? 320, 560))))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.7)
                )
            } else if isLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在加载 MCP 应用视图…")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
                .padding(.vertical, 12)
            } else {
                HStack(spacing: 8) {
                    Text(errorText ?? "无法加载 MCP 应用视图")
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                    Button("重试") { Task { await load() } }
                        .font(BoardFont.sans(12.5, weight: .medium))
                        .foregroundStyle(BoardTheme.accent)
                        .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.75), lineWidth: 0.8)
        )
        .task(id: app.resourceUri) { await load() }
        .sheet(isPresented: $showsFullscreen) {
            NavigationStack {
                if let htmlContent {
                    CodeMcpAppWebView(
                        html: htmlContent,
                        sessionID: sessionID,
                        itemID: itemID,
                        toolInputJSON: app.toolInputJSON,
                        toolOutputJSON: app.toolOutputJSON
                    )
                    .ignoresSafeArea(edges: .bottom)
                    .navigationTitle(app.displayTitle)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showsFullscreen = false }
                        }
                    }
                }
            }
        }
    }

    private func load() async {
        isLoading = true
        errorText = nil
        defer { isLoading = false }
        do {
            htmlContent = try await T3CodeBackend.shared.readMcpAppResource(
                threadId: sessionID,
                itemId: itemID,
                uri: app.resourceUri
            )
        } catch {
            errorText = error.localizedDescription
        }
    }
}

private struct CodeMcpAppWebView: UIViewRepresentable {
    let html: String
    let sessionID: String
    let itemID: String
    let toolInputJSON: String?
    let toolOutputJSON: String?

    func makeCoordinator() -> Coordinator {
        Coordinator(sessionID: sessionID, itemID: itemID)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let controller = WKUserContentController()
        controller.add(context.coordinator, name: "t3McpCallTool")
        config.userContentController = controller
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        context.coordinator.webView = webView
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        guard context.coordinator.lastHTML != html else { return }
        context.coordinator.lastHTML = html
        webView.loadHTMLString(html, baseURL: nil)
    }

    final class Coordinator: NSObject, WKScriptMessageHandler {
        let sessionID: String
        let itemID: String
        weak var webView: WKWebView?
        var lastHTML: String?

        init(sessionID: String, itemID: String) {
            self.sessionID = sessionID
            self.itemID = itemID
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "t3McpCallTool",
                  let body = message.body as? [String: Any],
                  let name = body["name"] as? String else { return }
            let rawArgs = body["arguments"] as? [String: Any] ?? [:]
            let callbackId = body["callbackId"] as? String
            Task {
                var encodedArgs: [String: CodeJSONValue] = [:]
                if let data = try? JSONSerialization.data(withJSONObject: rawArgs),
                   let json = try? JSONDecoder().decode(CodeJSONValue.self, from: data),
                   case .object(let obj) = json {
                    encodedArgs = obj
                }
                let result = try? await T3CodeBackend.shared.callMcpAppTool(
                    threadId: sessionID,
                    itemId: itemID,
                    name: name,
                    arguments: encodedArgs
                )
                if let callbackId, let result,
                   let encoded = try? JSONEncoder().encode(result),
                   let jsonStr = String(data: encoded, encoding: .utf8) {
                    await MainActor.run {
                        _ = self.webView?.evaluateJavaScript(
                            "window.__t3McpCallback && window.__t3McpCallback(\(Self.jsQuote(callbackId)), \(jsonStr));"
                        )
                    }
                }
            }
        }

        private static func jsQuote(_ s: String) -> String {
            let escaped = s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }
    }
}

// MARK: - Home Widget 卡片（t3_widget_set，P1-6）

struct CodeHomeWidgetCard: View {
    let widget: CodeHomeWidgetRef

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "square.grid.2x2.fill")
                .font(.system(size: 14))
                .foregroundStyle(BoardTheme.accent)
                .frame(width: 28, height: 28)
                .background(BoardTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(widget.title ?? "已更新桌面小组件")
                    .font(BoardFont.sans(13.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                Text("Widget ID: \(widget.widgetId)")
                    .font(BoardFont.mono(11))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.75), lineWidth: 0.75)
        )
    }
}

// MARK: - Todo List 三态任务清单卡（P2-2）

struct CodeTodoStepsCard: View {
    let steps: [CodeTodoStep]

    private var completedCount: Int {
        steps.filter { $0.status == "completed" }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("任务清单")
                    .font(BoardFont.sans(12, weight: .semibold))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                Spacer()
                Text("\(completedCount)/\(steps.count)")
                    .font(BoardFont.mono(11.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            ForEach(steps) { step in
                HStack(alignment: .top, spacing: 8) {
                    stepIcon(for: step.status)
                        .frame(width: 16, height: 16)
                        .padding(.top, 2)
                    Text(step.text)
                        .font(BoardFont.sans(13.5))
                        .foregroundStyle(step.status == "completed" ? ClaudePalette.secondaryInk : ClaudePalette.ink)
                        .strikethrough(step.status == "completed", color: ClaudePalette.secondaryInk)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(12)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.7)
        )
    }

    @ViewBuilder
    private func stepIcon(for status: String) -> some View {
        switch status {
        case "completed":
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13.5))
                .foregroundStyle(ClaudePalette.statusGreen)
        case "running", "in_progress":
            ProgressView()
                .controlSize(.mini)
                .tint(BoardTheme.accent)
        default:
            Image(systemName: "circle")
                .font(.system(size: 13.5))
                .foregroundStyle(ClaudePalette.placeholderInk)
        }
    }
}

// MARK: - 压缩摘要 / 结构化错误 / MCP 登录提示行（P2-3, P2-4）

struct CodeNoticeRichRow: View {
    let item: CodeTimelineItem
    @State private var showsSummary = false

    var body: some View {
        if item.role == "compaction" {
            VStack(spacing: 8) {
                Button {
                    guard item.compactionSummary != nil else { return }
                    ClaudeHaptics.selection()
                    withAnimation(.snappy(duration: 0.2)) { showsSummary.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        ClaudeDivider()
                        HStack(spacing: 4) {
                            Text(item.text)
                                .font(BoardFont.sans(12))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                            if item.compactionSummary != nil {
                                Image(systemName: showsSummary ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                            }
                        }
                        ClaudeDivider()
                    }
                }
                .buttonStyle(.plain)

                if showsSummary, let summary = item.compactionSummary, !summary.isEmpty {
                    Text(summary)
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(ClaudePalette.mutedInk)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.7)
                        )
                }
            }
            .padding(.vertical, 4)
        } else if let detail = item.errorDetail {
            VStack(alignment: .leading, spacing: 8) {
                Text(item.text)
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.destructive)
                    .textSelection(.enabled)
                HStack(spacing: 8) {
                    if let attempt = detail.retryAttempt {
                        let maxStr = detail.retryMaxAttempts.map { "/\($0)" } ?? ""
                        let delayStr = detail.retryDelayMs.map { " · \(max(1, $0 / 1000))s 后重试" } ?? ""
                        Text("第 \(attempt)\(maxStr) 次重试\(delayStr)")
                            .font(BoardFont.mono(11.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    Spacer(minLength: 4)
                    if let urlStr = detail.verificationUrl, let url = URL(string: urlStr) {
                        Link(destination: url) {
                            Label("前往账号验证", systemImage: "arrow.up.right.square")
                                .font(BoardFont.sans(12.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(BoardTheme.accent, in: Capsule())
                        }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ClaudePalette.destructive.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(ClaudePalette.destructive.opacity(0.28), lineWidth: 0.8)
            )
            .padding(.vertical, 4)
        } else if let signIn = item.mcpSignIn {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "person.badge.key.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(BoardTheme.accent)
                    Text("MCP 服务「\(signIn.server)」需要登录授权")
                        .font(BoardFont.sans(13, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink)
                }
                Text(item.text)
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.mutedInk)
                Text("请在 Mac 端 T3 点击登录按钮完成 OAuth 授权后继续。")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(BoardTheme.accent.opacity(0.35), lineWidth: 0.8)
            )
            .padding(.vertical, 4)
        } else {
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
        }
    }
}
