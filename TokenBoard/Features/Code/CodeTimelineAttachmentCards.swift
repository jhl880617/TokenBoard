import AVKit
import ImageIO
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
    @State private var mediaFileURL: URL?
    @State private var isLoading = true
    @State private var downloadProgress: FileDownloadProgress?
    @State private var errorText: String?
    @State private var isSavingVideo = false
    @State private var saveToast: (message: String, isError: Bool)?
    @State private var showsShareSheet = false

    private var displayName: String {
        let base = (attachment.name as NSString).lastPathComponent
        return base.isEmpty ? (isAudioOnly ? "音频附件" : "视频录屏") : base
    }

    var body: some View {
        Group {
            if let player {
                if isAudioOnly {
                    VStack(alignment: .leading, spacing: 6) {
                        ClaudeInlineAudioBar(player: player, title: displayName)
                        if mediaFileURL != nil {
                            HStack(spacing: 12) {
                                Button {
                                    ClaudeHaptics.impact()
                                    showsShareSheet = true
                                } label: {
                                    HStack(spacing: 4) {
                                        ClaudeGlyph.share.sized(ClaudeGlyph.Size.inline)
                                        Text("保存 / 分享")
                                            .font(BoardFont.sans(12, weight: .medium))
                                    }
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                                }
                                .buttonStyle(.plain)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 4)
                        }
                    }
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
                            Spacer(minLength: 8)
                            if let url = mediaFileURL {
                                Button {
                                    guard !isSavingVideo else { return }
                                    ClaudeHaptics.impact()
                                    saveVideo(url)
                                } label: {
                                    Group {
                                        if isSavingVideo {
                                            ProgressView().controlSize(.mini)
                                        } else {
                                            ClaudeGlyph.download.sized(ClaudeGlyph.Size.inline)
                                        }
                                    }
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("保存视频到照片")

                                Button {
                                    ClaudeHaptics.impact()
                                    showsShareSheet = true
                                } label: {
                                    ClaudeGlyph.share.sized(ClaudeGlyph.Size.inline)
                                        .foregroundStyle(ClaudePalette.secondaryInk)
                                        .frame(width: 28, height: 28)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("分享或保存视频文件")
                            }
                        }
                        if let toast = saveToast {
                            Text(toast.message)
                                .font(BoardFont.sans(11.5, weight: .medium))
                                .foregroundStyle(toast.isError ? ClaudePalette.destructive : BoardTheme.accent)
                        }
                    }
                }
            } else if isLoading {
                VStack(alignment: .leading, spacing: 8) {
                    if let progress = downloadProgress {
                        HStack(spacing: 8) {
                            Text(displayName)
                                .font(BoardFont.sans(12.5, weight: .medium))
                                .foregroundStyle(ClaudePalette.ink)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            if let percent = progress.percentText {
                                Text(percent)
                                    .font(BoardFont.sans(12.5, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(BoardTheme.accent)
                            }
                        }
                        if let fraction = progress.fraction {
                            ProgressView(value: fraction)
                                .progressViewStyle(.linear)
                                .tint(BoardTheme.accent)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .tint(BoardTheme.accent)
                        }
                        HStack(spacing: 8) {
                            Text(progress.speedText)
                                .font(BoardFont.sans(11.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(ClaudePalette.ink)
                            Spacer(minLength: 8)
                            Text(progress.sizeText)
                                .font(BoardFont.sans(11.5).monospacedDigit())
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在加载 \(displayName)…")
                                .font(BoardFont.sans(13))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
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
        .sheet(isPresented: $showsShareSheet) {
            if let mediaFileURL {
                FileShareActivitySheet(url: mediaFileURL)
                    .presentationDetents([.medium, .large])
                    .presentationCornerRadius(ClaudeRadius.sheet)
            }
        }
    }

    private func saveVideo(_ url: URL) {
        isSavingVideo = true
        Task {
            do {
                try await PhotoLibrarySaver.saveVideo(at: url)
                ClaudeHaptics.success()
                withAnimation(ClaudeMotion.snappy) {
                    saveToast = ("已保存到照片", false)
                }
            } catch {
                ClaudeHaptics.error()
                withAnimation(ClaudeMotion.snappy) {
                    saveToast = (error.localizedDescription, true)
                }
            }
            isSavingVideo = false
            try? await Task.sleep(for: .seconds(2.2))
            withAnimation(ClaudeMotion.quick) {
                saveToast = nil
            }
        }
    }

    private func load() async {
        isLoading = true
        downloadProgress = nil
        errorText = nil
        defer {
            isLoading = false
            downloadProgress = nil
        }
        let ext = (displayName as NSString).pathExtension.lowercased()
        let fallbackExt = isAudioOnly ? "m4a" : "mp4"
        do {
            let data: Data
            if let id = attachment.id, !id.isEmpty {
                data = try await T3CodeBackend.shared.attachmentData(
                    attachmentId: id,
                    fileName: displayName,
                    mimeType: attachment.mimeType
                ) { progress in
                    Task { @MainActor in
                        downloadProgress = progress
                    }
                }
            } else if attachment.name.hasPrefix("/") {
                let payload = try await MacFileClient.shared.read(path: attachment.name) { progress in
                    Task { @MainActor in
                        downloadProgress = progress
                    }
                }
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
            mediaFileURL = url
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
                        withAnimation(ClaudeMotion.snappy) {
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

/// 共享缩略图缓存 + 并发去重 + ImageIO 后台降采样，避免每次展开重复拉取原图或在主线程解码大图。
private actor CodeViewedImageCache {
    static let shared = CodeViewedImageCache()

    private let thumbCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 240
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()
    private let fullCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 60
        c.totalCostLimit = 128 * 1024 * 1024
        return c
    }()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    nonisolated static func cacheKey(for item: CodeToolOutputImage) -> String {
        if let attId = item.attachmentId, !attId.isEmpty { return "att:\(attId)" }
        if let path = item.path, !path.isEmpty { return "path:\(path)" }
        return "id:\(item.id)"
    }

    func cachedThumb(for key: String) -> UIImage? {
        if let hit = thumbCache.object(forKey: key as NSString) { return hit }
        if let data = MediaDiskCache.shared.loadData(forKey: "code-thumb:\(key)"),
           let decoded = UIImage(data: data) {
            let cost = Int(decoded.size.width * decoded.size.height * decoded.scale * decoded.scale * 4)
            thumbCache.setObject(decoded, forKey: key as NSString, cost: max(1, cost))
            return decoded
        }
        return nil
    }

    func cachedFull(for key: String) -> UIImage? {
        if let hit = fullCache.object(forKey: key as NSString) { return hit }
        if let data = MediaDiskCache.shared.loadData(forKey: "code-full:\(key)")
            ?? MediaDiskCache.shared.loadData(forKey: "code-raw:\(key)"),
           let decoded = MediaDiskCache.downsample(data: data, maxPixelSize: 1600) ?? UIImage(data: data) {
            let cost = Int(decoded.size.width * decoded.size.height * decoded.scale * decoded.scale * 4)
            fullCache.setObject(decoded, forKey: key as NSString, cost: max(1, cost))
            return decoded
        }
        return nil
    }

    func loadThumbnail(for item: CodeToolOutputImage) async -> UIImage? {
        let key = Self.cacheKey(for: item)
        if let hit = cachedThumb(for: key) { return hit }
        if let existing = inFlight[key] { return await existing.value }

        let task = Task<UIImage?, Never> {
            guard let rawData = await Self.fetchRawData(for: item), !rawData.isEmpty else { return nil }
            let compressed = await Task.detached(priority: .userInitiated) {
                MediaDiskCache.compressedImageData(from: rawData, maxPixelSize: 320, jpegQuality: 0.76)
            }.value
            if let compressed {
                let cost = Int(compressed.image.size.width * compressed.image.size.height * compressed.image.scale * compressed.image.scale * 4)
                self.storeThumb(compressed.image, cost: cost, for: key)
                MediaDiskCache.shared.saveData(compressed.data, forKey: "code-thumb:\(key)")
            }
            return compressed?.image
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        return result
    }

    func loadFullImage(for item: CodeToolOutputImage) async -> UIImage? {
        let key = Self.cacheKey(for: item)
        if let hit = cachedFull(for: key) { return hit }
        guard let rawData = await Self.fetchRawData(for: item), !rawData.isEmpty else {
            return cachedThumb(for: key)
        }
        let compressed = await Task.detached(priority: .userInitiated) {
            MediaDiskCache.compressedImageData(from: rawData, maxPixelSize: 1600, jpegQuality: 0.85)
        }.value
        if let compressed {
            let cost = Int(compressed.image.size.width * compressed.image.size.height * compressed.image.scale * compressed.image.scale * 4)
            fullCache.setObject(compressed.image, forKey: key as NSString, cost: max(1, cost))
            MediaDiskCache.shared.saveData(compressed.data, forKey: "code-full:\(key)")
        }
        return compressed?.image ?? cachedThumb(for: key)
    }

    private func storeThumb(_ img: UIImage, cost: Int, for key: String) {
        thumbCache.setObject(img, forKey: key as NSString, cost: max(1, cost))
    }

    private nonisolated static func fetchRawData(for item: CodeToolOutputImage) async -> Data? {
        if let b64 = item.dataBase64,
           let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
           !data.isEmpty {
            return data
        }
        if let attId = item.attachmentId, !attId.isEmpty {
            if let data = try? await T3CodeBackend.shared.attachmentData(
                attachmentId: attId,
                fileName: item.label ?? "image.png",
                mimeType: item.mimeType ?? "image/png"
            ), !data.isEmpty {
                return data
            }
        }
        if let path = item.path, !path.isEmpty {
            if let payload = try? await MacFileClient.shared.read(path: path),
               let data = payload.rawData, !data.isEmpty {
                return data
            }
        }
        return nil
    }

    private nonisolated static func downsample(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return UIImage(data: data)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cgImage)
    }
}

struct CodeViewedImagesStrip: View {
    let images: [CodeToolOutputImage]
    let title: String?

    @State private var loaded: [String: UIImage] = [:]
    @State private var failed: Set<String> = []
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
                                let preview = IdentifiablePreviewImage(
                                    image: img,
                                    title: item.label ?? "图片"
                                )
                                fullscreen = preview
                                Task {
                                    if let full = await CodeViewedImageCache.shared.loadFullImage(for: item),
                                       fullscreen === preview {
                                        preview.image = full
                                    }
                                }
                            } else if failed.contains(item.id) {
                                failed.remove(item.id)
                                Task { await loadImage(item) }
                            }
                        } label: {
                            ZStack {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(ClaudePalette.surface)
                                if let img = loaded[item.id] {
                                    Image(uiImage: img)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                } else if failed.contains(item.id) {
                                    VStack(spacing: 3) {
                                        Image(systemName: "photo")
                                            .font(.system(size: 16))
                                            .foregroundStyle(ClaudePalette.tertiaryInk)
                                        Text("重试")
                                            .font(BoardFont.sans(10))
                                            .foregroundStyle(ClaudePalette.tertiaryInk)
                                    }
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
            UpgradableImagePreview(preview: target) {
                fullscreen = nil
            }
        }
    }

    private func loadImage(_ item: CodeToolOutputImage) async {
        guard loaded[item.id] == nil else { return }
        if let thumb = await CodeViewedImageCache.shared.loadThumbnail(for: item) {
            loaded[item.id] = thumb
            failed.remove(item.id)
        } else {
            failed.insert(item.id)
        }
    }
}
