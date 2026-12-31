import AVKit
import ImageIO
import PDFKit
import QuickLook
import SwiftUI
import UIKit
import WebKit

struct IdentifiableMacFilePath: Identifiable, Hashable {
    let path: String
    var id: String { path }
}

/// 对话里点开 Mac 上的文件路径时弹出：
/// - 目录可继续点进去
/// - PNG/JPG/WebP/HEIC 支持缩放预览 + 官方 QuickLook（原生下拉手势、标记、保存/分享）
/// - SVG 用 WKWebView 矢量渲染（支持棋盘格底纹、双指缩放、源码切换）
/// - PDF 用 PDFKit 原生渲染 + QuickLook
/// - Markdown 默认渲染富文本（可切换源码，文中相对路径链接可直接点击跳转）
struct MacFilePreviewSheet: View {
    let path: String
    let quoteRoot: String?
    let onQuote: ((CodeFileQuote) -> Bool)?

    @Environment(\.dismiss) private var dismiss
    @State private var currentPath: String
    @State private var history: [String] = []
    @State private var listing: MacFileListing?
    @State private var content: MacFileContent?
    @State private var image: UIImage?
    @State private var svgSource: String?
    @State private var pdfData: Data?
    @State private var mediaPlayer: AVPlayer?
    @State private var mediaFileURL: URL?
    @State private var isAudioMedia = false
    @State private var isStreamingVideo = false
    @State private var usesPreviewVideo = true
    @State private var isDownloadingOriginal = false
    @State private var rawBinaryData: Data?
    @State private var showsRawSource = false
    @State private var findTrigger = 0
    @State private var quickLookURL: URL?
    @State private var errorText: String?
    @State private var isLoading = false
    @State private var downloadProgress: FileDownloadProgress?
    @State private var showsQuoteError = false
    @State private var isSavingToPhotos = false
    @State private var saveToast: (message: String, isError: Bool)?

    init(path: String, quoteRoot: String? = nil, onQuote: ((CodeFileQuote) -> Bool)? = nil) {
        self.path = path
        self.quoteRoot = quoteRoot
        self.onQuote = onQuote
        _currentPath = State(initialValue: path)
    }

    private var title: String {
        let name = (currentPath as NSString).lastPathComponent
        return name.isEmpty ? "文件" : name
    }

    private var fileExtension: String {
        (currentPath as NSString).pathExtension.lowercased()
    }

    private var parentDirectory: String {
        (currentPath as NSString).deletingLastPathComponent
    }

    private var isMarkdownFile: Bool {
        ["md", "markdown", "mdx"].contains(fileExtension)
    }

    private var isVideoFile: Bool {
        ["mp4", "mov", "m4v", "webm", "mkv"].contains(fileExtension)
    }

    private var canToggleSource: Bool {
        (isMarkdownFile && content?.text != nil) || svgSource != nil
    }

    private var canQuickLook: Bool {
        rawBinaryData != nil || svgSource != nil || content?.text != nil || isStreamingVideo
    }

    private var canSaveToPhotos: Bool {
        image != nil || (mediaFileURL != nil && !isAudioMedia) || isStreamingVideo
    }

    private var isShowingFindableText: Bool {
        if listing != nil || errorText != nil || isLoading { return false }
        if svgSource != nil { return showsRawSource }
        if pdfData != nil || image != nil || mediaPlayer != nil { return false }
        if content?.text != nil { return !isMarkdownFile || showsRawSource }
        return false
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ClaudePalette.canvas.ignoresSafeArea()
                contentBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let toast = saveToast {
                    VStack {
                        Spacer()
                        MediaSaveToastView(message: toast.message, isError: toast.isError)
                            .padding(.bottom, 34)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .appTitledHeader(
                title,
                onLeading: {
                    if let previous = history.popLast() {
                        currentPath = previous
                    } else {
                        dismiss()
                    }
                },
                leadingLabel: history.isEmpty ? "关闭" : "返回",
                leadingGlyph: history.isEmpty ? .close : .back,
                showsTrailing: hasHeaderTrailingControls,
                trailing: {
                    headerTrailingControls
                }
            )
        }
        .background {
            Color.clear
                .quickLookPreview($quickLookURL)
        }
        .task(id: "\(currentPath)|\(usesPreviewVideo)") { await load() }
        .alert("没有加到草稿", isPresented: $showsQuoteError) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请确认仍在原会话，或移除一些已有引用后再试。")
        }
    }

    private var hasHeaderTrailingControls: Bool {
        isShowingFindableText || canToggleSource || isStreamingVideo || canQuickLook || canSaveToPhotos
    }

    @ViewBuilder
    private var headerTrailingControls: some View {
        HStack(spacing: 8) {
            if isStreamingVideo {
                Button {
                    ClaudeHaptics.selection()
                    usesPreviewVideo.toggle()
                } label: {
                    Text(usesPreviewVideo ? "预览版" : "原片")
                        .font(BoardFont.sans(13, weight: .medium))
                        .foregroundStyle(usesPreviewVideo ? BoardTheme.accent : ClaudePalette.ink)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(ClaudePalette.warmSand, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(usesPreviewVideo ? "切换原片" : "切换预览版")
            }
            if isShowingFindableText {
                AppHeaderCircleButton(glyph: .search, label: "页内查找") {
                    findTrigger += 1
                }
            }
            if canToggleSource {
                Button {
                    ClaudeHaptics.selection()
                    withAnimation(ClaudeMotion.snappy) {
                        showsRawSource.toggle()
                    }
                } label: {
                    Text(showsRawSource ? "渲染" : "源码")
                        .font(BoardFont.sans(13, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(ClaudePalette.warmSand, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            if canQuickLook {
                AppHeaderCircleButton(glyph: .share, label: "系统预览与分享") {
                    openInQuickLook()
                }
            }
            if canSaveToPhotos {
                AppHeaderCircleButton(glyph: .download, label: "保存到照片") {
                    guard !isSavingToPhotos else { return }
                    saveCurrentMediaToPhotos()
                }
            }
        }
    }

    private func saveCurrentMediaToPhotos() {
        isSavingToPhotos = true
        Task {
            do {
                if let rawBinaryData, image != nil {
                    try await PhotoLibrarySaver.saveImageData(rawBinaryData)
                } else if let image {
                    try await PhotoLibrarySaver.saveImage(image)
                } else if let mediaFileURL, !isAudioMedia {
                    try await PhotoLibrarySaver.saveVideo(at: mediaFileURL)
                } else if isStreamingVideo {
                    let originalURL = try await downloadOriginalVideoForExport()
                    try await PhotoLibrarySaver.saveVideo(at: originalURL)
                }
                ClaudeHaptics.success()
                showSaveToast("已保存到照片", isError: false)
            } catch {
                ClaudeHaptics.error()
                showSaveToast(error.localizedDescription, isError: true)
            }
            isSavingToPhotos = false
        }
    }

    private func downloadOriginalVideoForExport() async throws -> URL {
        if let mediaFileURL { return mediaFileURL }
        let targetPath = currentPath
        isDownloadingOriginal = true
        downloadProgress = nil
        defer {
            isDownloadingOriginal = false
            downloadProgress = nil
        }
        let payload = try await MacFileClient.shared.read(path: targetPath) { progress in
            Task { @MainActor in
                guard currentPath == targetPath else { return }
                downloadProgress = progress
            }
        }
        guard let data = payload.rawData,
              let fileURL = QuickLookPreviewCache.write(data: data, name: title, defaultExtension: fileExtension.isEmpty ? "mp4" : fileExtension) else {
            throw MacFileError.invalidResponse
        }
        rawBinaryData = data
        mediaFileURL = fileURL
        return fileURL
    }

    private func showSaveToast(_ message: String, isError: Bool) {
        withAnimation(ClaudeMotion.snappy) {
            saveToast = (message, isError)
        }
        Task {
            try? await Task.sleep(for: .seconds(2.0))
            withAnimation(ClaudeMotion.quick) {
                if saveToast?.message == message { saveToast = nil }
            }
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        if isLoading || isDownloadingOriginal {
            downloadLoadingView
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorText {
            ContentUnavailableView {
                Label {
                    Text("无法打开文件")
                        .font(BoardFont.sans(16, weight: .semibold))
                } icon: {
                    ClaudeGlyph.warning.sized(28)
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
            } description: {
                Text(errorText)
                    .font(BoardFont.sans(14))
            } actions: {
                Button("重试") { Task { await load() } }
                    .buttonStyle(.borderedProminent)
                    .tint(BoardTheme.accent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let listing {
            directoryList(listing)
        } else if let svgSource {
            if showsRawSource {
                textView(svgSource)
            } else {
                SVGWebPreviewView(svg: svgSource)
                    .ignoresSafeArea(edges: .bottom)
            }
        } else if let pdfData {
            PDFKitPreviewView(data: pdfData)
                .ignoresSafeArea(edges: .bottom)
        } else if let mediaPlayer {
            if isAudioMedia {
                VStack(spacing: 16) {
                    Spacer()
                    ClaudeInlineAudioBar(player: mediaPlayer, title: title)
                        .padding(.horizontal, 20)
                    Spacer()
                }
                .onDisappear { mediaPlayer.pause() }
            } else {
                VideoPlayer(player: mediaPlayer)
                    .ignoresSafeArea(edges: .bottom)
                    .onDisappear { mediaPlayer.pause() }
            }
        } else if let image {
            imageView(image)
        } else if let content, let text = content.text {
            if isMarkdownFile && !showsRawSource {
                markdownView(text)
            } else {
                textView(text)
            }
        } else if let content {
            ContentUnavailableView {
                Label {
                    Text("暂不支持直接预览")
                        .font(BoardFont.sans(16, weight: .semibold))
                } icon: {
                    ClaudeGlyph.file.sized(28)
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
            } description: {
                if let size = content.size {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                        .font(BoardFont.sans(13))
                }
            } actions: {
                if canQuickLook {
                    Button("用系统预览打开") { openInQuickLook() }
                        .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private var downloadLoadingView: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let progress = downloadProgress {
                HStack(alignment: .firstTextBaseline) {
                    Text("正在下载")
                        .font(BoardFont.sans(13, weight: .medium))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer(minLength: 8)
                    if let percent = progress.percentText {
                        Text(percent)
                            .font(BoardFont.sans(14, weight: .semibold).monospacedDigit())
                            .foregroundStyle(BoardTheme.accent)
                            .contentTransition(.numericText())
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

                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(progress.speedText)
                        .font(BoardFont.sans(12.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(ClaudePalette.ink)
                        .contentTransition(.numericText())
                    Spacer(minLength: 8)
                    Text(progress.sizeText)
                        .font(BoardFont.sans(12.5).monospacedDigit())
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .contentTransition(.numericText())
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在连接…")
                        .font(BoardFont.sans(13.5, weight: .medium))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(maxWidth: 300)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.7), lineWidth: 0.8)
        )
        .animation(FamilySpring.tray, value: downloadProgress != nil)
        .padding(.horizontal, 28)
    }

    private func navigate(to nextPath: String) {
        guard nextPath != currentPath else { return }
        history.append(currentPath)
        currentPath = nextPath
    }

    private func directoryList(_ listing: MacFileListing) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if let parent = listing.parent {
                    row(name: "上一级", icon: .back, subtitle: parent) {
                        navigate(to: parent)
                    }
                    Divider().opacity(0.4)
                }
                ForEach(listing.entries) { entry in
                    row(
                        name: entry.name,
                        icon: entry.isDir ? .folder : .file,
                        subtitle: entry.isDir ? "文件夹" : ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file)
                    ) {
                        navigate(to: entry.path)
                    }
                    if entry.id != listing.entries.last?.id {
                        Divider().opacity(0.4).padding(.leading, 46)
                    }
                }
            }
            .padding(.vertical, 6)
        }
        .refreshable {
            await load(forceRefresh: true)
        }
    }

    private func row(name: String, icon: ClaudeGlyph, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                icon.sized(17).foregroundStyle(ClaudePalette.ink.opacity(0.8))
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(BoardFont.sans(15))
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(subtitle)
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func imageView(_ image: UIImage) -> some View {
        ZoomableImageCanvas(image: image)
            .contextMenu {
                Button {
                    UIPasteboard.general.image = image
                    ClaudeHaptics.success()
                } label: {
                    Label("复制图片", image: "ClaudeIconCopy")
                }
                Button {
                    openInQuickLook()
                } label: {
                    Label("系统预览与保存", image: "ClaudeIconShare")
                }
            }
    }

    private func markdownView(_ text: String) -> some View {
        ScrollView {
            ClaudeMarkdownView(text: text, fileRoot: parentDirectory)
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
                .environment(\.openURL, OpenURLAction { url in
                    if let target = ClaudePathLinker.path(from: url, root: parentDirectory) {
                        navigate(to: target)
                        return .handled
                    }
                    return .systemAction
                })
        }
    }

    private func textView(_ text: String) -> some View {
        let relative = quoteRelativePath
        return FindableSourceTextView(text: text, findTrigger: findTrigger, quoteAction: { range in
            guard let relative, let onQuote,
                  let quote = CodeFileQuote.select(relativePath: relative, source: text, range: range) else { return nil }
            return {
                if onQuote(quote) { dismiss() }
                else { showsQuoteError = true }
            }
        })
        .ignoresSafeArea(edges: .bottom)
    }

    private var quoteRelativePath: String? {
        guard let quoteRoot, let loaded = content?.path, !isLoading,
              let visible = T3WorkspacePath.resolve(currentPath, roots: [quoteRoot]),
              T3WorkspacePath.resolve(loaded, roots: [quoteRoot]) == visible,
              !visible.relativePath.isEmpty else { return nil }
        return visible.relativePath
    }

    private func openInQuickLook() {
        let name = title
        if let rawBinaryData {
            quickLookURL = QuickLookPreviewCache.write(data: rawBinaryData, name: name, defaultExtension: fileExtension.isEmpty ? "bin" : fileExtension)
        } else if isStreamingVideo {
            Task {
                do {
                    quickLookURL = try await downloadOriginalVideoForExport()
                } catch {
                    ClaudeHaptics.error()
                    showSaveToast(error.localizedDescription, isError: true)
                }
            }
        } else if let svgSource, let data = svgSource.data(using: .utf8) {
            quickLookURL = QuickLookPreviewCache.write(data: data, name: name, defaultExtension: "svg")
        } else if let text = content?.text, let data = text.data(using: .utf8) {
            quickLookURL = QuickLookPreviewCache.write(data: data, name: name, defaultExtension: fileExtension.isEmpty ? "txt" : fileExtension)
        }
    }

    private func load(forceRefresh: Bool = false) async {
        errorText = nil
        if !forceRefresh {
            listing = nil
            content = nil
            image = nil
            svgSource = nil
            pdfData = nil
            mediaPlayer?.pause()
            mediaPlayer = nil
            mediaFileURL = nil
            isAudioMedia = false
            isStreamingVideo = false
            rawBinaryData = nil
            showsRawSource = false
        }

        let targetPath = currentPath
        // 视频优先走 Mac 网关 Range 流式边下边播（默认 720p 预览版，秒开验收），无需等整包下载完。
        if !forceRefresh, isVideoFile, ConnectionSettings.configured {
            do {
                let target = try await MacFileClient.shared.videoStreamTarget(path: targetPath, preview: usesPreviewVideo)
                guard currentPath == targetPath else { return }
                let asset = AVURLAsset(url: target.url, options: ["AVURLAssetHTTPHeaderFieldsKey": target.headers])
                let item = AVPlayerItem(asset: asset)
                let player = AVPlayer(playerItem: item)
                player.automaticallyWaitsToMinimizeStalling = true
                isStreamingVideo = true
                isAudioMedia = false
                mediaPlayer = player
                player.play()
                return
            } catch {
                // 流式地址构建失败时回退传统整包下载
            }
        }
        var hadCache = false
        downloadProgress = nil
        if !forceRefresh, let cached = await MacFileClient.shared.cached(path: targetPath) {
            hadCache = true
            await apply(payload: cached)
        } else if !forceRefresh {
            isLoading = true
        }
        defer {
            isLoading = false
            downloadProgress = nil
        }
        do {
            let payload = try await MacFileClient.shared.read(path: targetPath) { progress in
                Task { @MainActor in
                    guard currentPath == targetPath else { return }
                    downloadProgress = progress
                }
            }
            guard currentPath == targetPath else { return }
            if hadCache, let oldEtag = content?.etag, let newEtag = payload.etag, oldEtag == newEtag {
                return
            }
            await apply(payload: payload)
        } catch {
            if !hadCache && !forceRefresh {
                errorText = error.localizedDescription
            }
        }
    }

    private func apply(payload: MacFileContent) async {
        let ext = ((payload.name ?? currentPath) as NSString).pathExtension.lowercased()
        let mime = (payload.mime ?? "").lowercased()
        if let entries = payload.entries {
            listing = MacFileListing(path: payload.path, parent: payload.parent, entries: entries)
        } else if ext == "svg" || mime.contains("svg") || payload.kind == "svg" {
            content = payload
            if let text = payload.text {
                svgSource = text
                rawBinaryData = payload.rawData ?? text.data(using: .utf8)
            } else if let data = payload.rawData, let decoded = String(data: data, encoding: .utf8) {
                svgSource = decoded
                rawBinaryData = data
            } else {
                errorText = "SVG 读取失败"
            }
        } else if ext == "pdf" || mime == "application/pdf" || payload.kind == "pdf" {
            content = payload
            if let data = payload.rawData {
                pdfData = data
                rawBinaryData = data
            } else {
                errorText = "PDF 解码失败"
            }
        } else if ["mp4", "mov", "m4v", "webm", "mp3", "wav", "m4a", "aac", "flac", "ogg"].contains(ext)
                    || mime.hasPrefix("video/") || mime.hasPrefix("audio/") {
            content = payload
            if let data = payload.rawData,
               let fileURL = QuickLookPreviewCache.write(data: data, name: title, defaultExtension: ext.isEmpty ? "mp4" : ext) {
                rawBinaryData = data
                isAudioMedia = ["mp3", "wav", "m4a", "aac", "flac", "ogg"].contains(ext) || mime.hasPrefix("audio/")
                mediaFileURL = fileURL
                mediaPlayer = AVPlayer(url: fileURL)
            } else {
                errorText = "音视频读取失败"
            }
        } else if let data = payload.rawData, let decoded = await Task.detached(priority: .userInitiated, operation: {
            Self.decodeImage(from: data)
        }).value {
            content = payload
            image = decoded
            rawBinaryData = data
        } else if payload.kind == "image" {
            content = payload
            errorText = "图片解码失败"
        } else {
            if ["md", "markdown", "mdx"].contains(ext), let text = payload.text {
                let root = parentDirectory
                await Task.detached(priority: .userInitiated) {
                    ClaudeMarkdownView.prewarm(texts: [text], fileRoot: root)
                }.value
            }
            content = payload
        }
    }

    /// 优先直接解码；若为超大尺寸 PNG（例如 300 DPI 印刷大图）导致整图解码失败，自动按 4096px 上限生成高清缩略图。
    private nonisolated static func decodeImage(from data: Data) -> UIImage? {
        if let direct = UIImage(data: data) {
            return direct
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

/// SVG 矢量预览：使用 WKWebView 居中自适应渲染，带轻柔透明棋盘格底纹并支持双指缩放。
private struct SVGWebPreviewView: UIViewRepresentable {
    let svg: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var lastSVG: String?
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.suppressesIncrementalRendering = false
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.minimumZoomScale = 0.5
        webView.scrollView.maximumZoomScale = 8.0
        webView.scrollView.bouncesZoom = true
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        guard context.coordinator.lastSVG != svg else { return }
        context.coordinator.lastSVG = svg
        let html = """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=8.0, user-scalable=yes">
        <style>
          * { box-sizing: border-box; margin: 0; padding: 0; }
          html, body {
            width: 100%;
            height: 100%;
            background-color: transparent;
            display: flex;
            align-items: center;
            justify-content: center;
            padding: 20px;
          }
          .stage {
            max-width: 100%;
            max-height: 100%;
            padding: 16px;
            border-radius: 14px;
            background-color: #f6f6f4;
            background-image:
              linear-gradient(45deg, rgba(0,0,0,0.045) 25%, transparent 25%),
              linear-gradient(-45deg, rgba(0,0,0,0.045) 25%, transparent 25%),
              linear-gradient(45deg, transparent 75%, rgba(0,0,0,0.045) 75%),
              linear-gradient(-45deg, transparent 75%, rgba(0,0,0,0.045) 75%);
            background-size: 16px 16px;
            background-position: 0 0, 0 8px, 8px -8px, -8px 0;
            box-shadow: 0 1px 4px rgba(0,0,0,0.06);
            display: flex;
            align-items: center;
            justify-content: center;
          }
          .stage svg {
            display: block;
            max-width: 100%;
            max-height: calc(100vh - 96px);
            width: auto;
            height: auto;
          }
        </style>
        </head>
        <body>
          <div class="stage">\(svg)</div>
        </body>
        </html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }
}

/// PDF 原生预览。
private struct PDFKitPreviewView: UIViewRepresentable {
    let data: Data

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        if uiView.document == nil {
            uiView.document = PDFDocument(data: data)
        }
    }
}

/// 复用 iOS 16+ 原生 UITextView + UIFindInteraction（支持系统级页内查找、高亮与上下跳转）。
private struct FindableSourceTextView: UIViewRepresentable {
    let text: String
    let findTrigger: Int
    let quoteAction: (NSRange) -> (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UITextViewDelegate {
        var lastText: String?
        var lastTrigger = 0
        var quoteAction: ((NSRange) -> (() -> Void)?)?

        func textView(
            _ textView: UITextView, editMenuForTextInRanges ranges: [NSValue],
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            // No union of disjoint selections: the lines in between were never selected.
            guard ranges.count == 1, let range = ranges.first?.rangeValue else { return nil }
            return menu(range: range, suggested: suggestedActions)
        }

        func textView(
            _ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            menu(range: range, suggested: suggestedActions)
        }

        private func menu(range: NSRange, suggested: [UIMenuElement]) -> UIMenu? {
            guard let action = quoteAction?(range) else { return nil }
            let quote = UIAction(title: "引用所选行", image: UIImage(systemName: "text.quote")) { _ in action() }
            return UIMenu(children: suggested + [quote])
        }
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isFindInteractionEnabled = true
        tv.delegate = context.coordinator
        tv.backgroundColor = .clear
        tv.font = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        tv.textColor = UIColor(ClaudePalette.ink)
        tv.textContainerInset = UIEdgeInsets(top: 16, left: 14, bottom: 24, right: 14)
        tv.alwaysBounceVertical = true
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.quoteAction = quoteAction
        if context.coordinator.lastText != text {
            context.coordinator.lastText = text
            uiView.text = text
        }
        if context.coordinator.lastTrigger != findTrigger {
            context.coordinator.lastTrigger = findTrigger
            uiView.findInteraction?.presentFindNavigator(showingReplace: false)
        }
    }
}
