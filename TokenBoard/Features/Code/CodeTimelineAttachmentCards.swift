import AVKit
import SwiftUI
import UIKit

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
