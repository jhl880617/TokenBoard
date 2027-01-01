import SwiftUI
import UIKit
import WebKit

/// 缓存 T3 `html_render` 附件内容（内存 + Caches 目录），避免滑动或重进会话反复下载。
actor CodeHTMLRenderCache {
    static let shared = CodeHTMLRenderCache()

    private var memory: [String: String] = [:]
    private var memoryOrder: [String] = []
    private static let maxMemoryEntries = 24

    private func storeInMemory(_ html: String, for key: String) {
        memory[key] = html
        memoryOrder.removeAll { $0 == key }
        memoryOrder.append(key)
        while memoryOrder.count > Self.maxMemoryEntries {
            let evicted = memoryOrder.removeFirst()
            memory.removeValue(forKey: evicted)
        }
    }

    private static let diskDirectory: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = caches.appendingPathComponent("CodeHTMLRenders", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private static func diskURL(for attachmentId: String) -> URL {
        var hash: UInt64 = 14695981039346656037
        for byte in attachmentId.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return diskDirectory.appendingPathComponent(String(format: "%016llx.html", hash))
    }

    func load(htmlRender: CodeHTMLRender, forceReload: Bool = false) async throws -> String {
        let key = htmlRender.attachmentId
        if !forceReload, let cached = memory[key] {
            storeInMemory(cached, for: key)
            return cached
        }
        let fileURL = Self.diskURL(for: key)
        if !forceReload, let data = try? Data(contentsOf: fileURL),
           let text = String(data: data, encoding: .utf8), !text.isEmpty {
            storeInMemory(text, for: key)
            return text
        }
        let data = try await T3CodeBackend.shared.attachmentData(
            attachmentId: key,
            fileName: htmlRender.fileName,
            mimeType: "text/html",
            disposition: "inline"
        )
        guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .unicode),
              !html.isEmpty else {
            throw T3CodeError.invalidResponse
        }
        storeInMemory(html, for: key)
        try? data.write(to: fileURL, options: .atomic)
        return html
    }
}

/// 对齐 T3 官方对话内嵌 HTML 预览块：支持按实际内容高度展开 + 右上角一键全屏查看。
struct CodeHTMLRenderCard: View {
    let htmlRender: CodeHTMLRender

    @Environment(\.colorScheme) private var colorScheme
    @State private var htmlContent: String?
    @State private var loadError: String?
    @State private var isLoading = false
    @State private var isWebReady = false
    @State private var measuredHeight: CGFloat?
    @State private var containerWidth: CGFloat = 350
    @State private var showsFullscreen = false
    @State private var reloadToken = 0

    private static let minInlineHeight: CGFloat = 140
    private static let maxInlineHeight: CGFloat = 2400

    private var resolvedHeight: CGFloat {
        let raw = measuredHeight ?? CGFloat(htmlRender.estimatedHeight(forWidth: Double(containerWidth)))
        return min(max(raw, Self.minInlineHeight), Self.maxInlineHeight)
    }

    private var isClipped: Bool {
        guard let measuredHeight else { return false }
        return measuredHeight > Self.maxInlineHeight + 24
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            contentView
                .frame(maxWidth: .infinity)
                .frame(height: resolvedHeight)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(ClaudePalette.border.opacity(0.45), lineWidth: 0.5)
                }
                .overlay(alignment: .bottom) {
                    if isClipped, htmlContent != nil {
                        Button {
                            ClaudeHaptics.impact()
                            showsFullscreen = true
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("全屏查看完整页面")
                                    .font(BoardFont.sans(12.5, weight: .medium))
                            }
                            .foregroundStyle(ClaudePalette.ink)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .glassEffect(.regular.interactive(), in: .capsule)
                            .padding(.bottom, 12)
                        }
                        .buttonStyle(.claudePress)
                    }
                }

            if htmlContent != nil {
                Button {
                    ClaudeHaptics.impact()
                    showsFullscreen = true
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                        .frame(width: 34, height: 34)
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                .buttonStyle(.claudePress)
                .padding(10)
                .accessibilityLabel("全屏查看 \(htmlRender.displayTitle)")
            }
        }
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { containerWidth = max(240, geo.size.width) }
                    .onChange(of: geo.size.width) { _, width in
                        containerWidth = max(240, width)
                    }
            }
        }
        .task(id: "\(htmlRender.attachmentId)|\(reloadToken)") {
            if reloadToken == 0 {
                measuredHeight = nil
            }
            isWebReady = false
            await fetchHTML(forceReload: reloadToken > 0)
        }
        .fullScreenCover(isPresented: $showsFullscreen) {
            CodeHTMLRenderFullScreenSheet(
                htmlRender: htmlRender,
                initialHTML: htmlContent
            )
        }
    }

    @ViewBuilder
    private var contentView: some View {
        if let htmlContent {
            ZStack {
                CodeHTMLRenderWebView(
                    html: htmlContent,
                    colorScheme: colorScheme,
                    scrollEnabled: false,
                    topContentInset: 0,
                    onContentHeight: { height in
                        guard height.isFinite, height >= 40 else { return }
                        if abs((measuredHeight ?? 0) - height) > 3 {
                            measuredHeight = height
                        }
                    },
                    onReady: {
                        if !isWebReady {
                            withAnimation(ClaudeMotion.quick) {
                                isWebReady = true
                            }
                        }
                    }
                )
                .opacity(isWebReady ? 1 : 0.01)

                if !isWebReady {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("正在渲染 \(htmlRender.displayTitle)…")
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ClaudePalette.surface)
                }
            }
        } else if let loadError {
            VStack(spacing: 10) {
                Text("无法加载 \(htmlRender.displayTitle)")
                    .font(BoardFont.sans(13.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                Text(loadError)
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Button("重试") {
                    ClaudeHaptics.impact()
                    reloadToken += 1
                }
                .font(BoardFont.sans(13, weight: .medium))
                .foregroundStyle(BoardTheme.accent)
                .buttonStyle(.claudePress)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ClaudePalette.surface)
        } else {
            VStack(spacing: 8) {
                ProgressView()
                Text("正在载入 \(htmlRender.displayTitle)…")
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ClaudePalette.surface)
        }
    }

    private func fetchHTML(forceReload: Bool) async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            htmlContent = try await CodeHTMLRenderCache.shared.load(
                htmlRender: htmlRender,
                forceReload: forceReload
            )
        } catch is CancellationError {
            return
        } catch {
            loadError = error.localizedDescription
        }
    }
}

/// 对齐 T3 图 1 的全屏 HTML 附件浏览页：支持自由滚动、双指缩放、导出分享与复制源码。
struct CodeHTMLRenderFullScreenSheet: View {
    let htmlRender: CodeHTMLRender
    var initialHTML: String? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var htmlContent: String?
    @State private var exportFileURL: URL?
    @State private var loadError: String?
    @State private var reloadToken = 0
    @State private var copiedFeedback = false

    var body: some View {
        NavigationStack {
            ZStack {
                ClaudePalette.canvas.ignoresSafeArea()

                if let htmlContent {
                    CodeHTMLRenderWebView(
                        html: htmlContent,
                        colorScheme: colorScheme,
                        scrollEnabled: true,
                        topContentInset: 0
                    )
                    .ignoresSafeArea(edges: .bottom)
                } else if let loadError {
                    VStack(spacing: 12) {
                        Text("无法加载页面")
                            .font(BoardFont.sans(16, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)
                        Text(loadError)
                            .font(BoardFont.sans(13))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .multilineTextAlignment(.center)
                        Button("重试") {
                            ClaudeHaptics.impact()
                            reloadToken += 1
                        }
                        .font(BoardFont.sans(14, weight: .medium))
                        .foregroundStyle(BoardTheme.accent)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(true)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        ClaudeHaptics.impact()
                        dismiss()
                    } label: {
                        ClaudeGlyph.back.sized(18)
                            .foregroundStyle(ClaudePalette.iconInk)
                    }
                    .accessibilityLabel("关闭全屏预览")
                }
                ToolbarItem(placement: .principal) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(htmlRender.fileName)
                            .font(BoardFont.sans(15.5, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(copiedFeedback ? "已复制 HTML" : "附件")
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if let exportFileURL {
                            ShareLink(item: exportFileURL) {
                                Label("分享 HTML 文件", systemImage: "square.and.arrow.up")
                            }
                        }
                        if let htmlContent {
                            Button {
                                UIPasteboard.general.string = htmlContent
                                ClaudeHaptics.impact()
                                copiedFeedback = true
                                Task {
                                    try? await Task.sleep(for: .seconds(1.5))
                                    copiedFeedback = false
                                }
                            } label: {
                                Label("复制 HTML 源码", systemImage: "doc.on.doc")
                            }
                        }
                        Button {
                            ClaudeHaptics.impact()
                            reloadToken += 1
                        } label: {
                            Label("重新加载", systemImage: "arrow.clockwise")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(ClaudePalette.iconInk)
                    }
                    .menuOrder(.fixed)
                    .tint(ClaudePalette.ink)
                    .accessibilityLabel("更多操作")
                }
            }
        }
        .task(id: reloadToken) {
            if reloadToken == 0, let initialHTML {
                htmlContent = initialHTML
                updateExportFileURL(for: initialHTML)
                return
            }
            loadError = nil
            do {
                let loaded = try await CodeHTMLRenderCache.shared.load(
                    htmlRender: htmlRender,
                    forceReload: reloadToken > 0
                )
                htmlContent = loaded
                updateExportFileURL(for: loaded)
            } catch is CancellationError {
                return
            } catch {
                loadError = error.localizedDescription
            }
        }
    }

    private func updateExportFileURL(for html: String) {
        guard let data = html.data(using: .utf8) else {
            exportFileURL = nil
            return
        }
        exportFileURL = QuickLookPreviewCache.write(data: data, name: htmlRender.fileName, defaultExtension: "html")
    }
}

/// 渲染 HTML 的 WKWebView 封装：内嵌模式禁用内部滚动并动态上报实际高度；全屏模式允许自由滚动与缩放。
private struct CodeHTMLRenderWebView: UIViewRepresentable {
    let html: String
    let colorScheme: ColorScheme
    let scrollEnabled: Bool
    let topContentInset: CGFloat
    var onContentHeight: ((CGFloat) -> Void)? = nil
    var onReady: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(onContentHeight: onContentHeight, onReady: onReady)
    }

    func makeUIView(context: Context) -> WKWebView {
        let controller = WKUserContentController()
        if !scrollEnabled {
            controller.add(context.coordinator, name: "tbHeight")
            let script = WKUserScript(
                source: """
                (function() {
                  var lastReported = 0;
                  var timer = null;
                  function measure() {
                    var body = document.body;
                    if (!body) return 0;
                    var rectH = Math.ceil(body.getBoundingClientRect().height);
                    var scrollH = body.scrollHeight || 0;
                    var maxChildBottom = 0;
                    var children = body.children;
                    for (var i = 0; i < children.length; i++) {
                      var r = children[i].getBoundingClientRect();
                      if (r.bottom > maxChildBottom) maxChildBottom = Math.ceil(r.bottom);
                    }
                    return Math.max(rectH, scrollH, maxChildBottom);
                  }
                  function report() {
                    var h = measure();
                    if (h > 0 && Math.abs(h - lastReported) > 2 && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tbHeight) {
                      lastReported = h;
                      window.webkit.messageHandlers.tbHeight.postMessage(h);
                    }
                  }
                  function scheduleReport() {
                    if (timer) clearTimeout(timer);
                    timer = setTimeout(function() {
                      requestAnimationFrame(report);
                    }, 80);
                  }
                  window.addEventListener('load', function() {
                    report();
                    setTimeout(report, 120);
                    setTimeout(report, 400);
                  });
                  if (typeof ResizeObserver !== 'undefined') {
                    window.addEventListener('DOMContentLoaded', function() {
                      if (document.body) {
                        new ResizeObserver(scheduleReport).observe(document.body);
                      }
                      report();
                    });
                  }
                })();
                """,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            controller.addUserScript(script)
        }

        let config = WKWebViewConfiguration()
        config.userContentController = controller
        config.allowsInlineMediaPlayback = true

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.overrideUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = scrollEnabled
        webView.scrollView.bounces = scrollEnabled
        webView.scrollView.showsHorizontalScrollIndicator = false
        webView.scrollView.contentInset = UIEdgeInsets(top: topContentInset, left: 0, bottom: scrollEnabled ? 24 : 0, right: 0)
        webView.scrollView.scrollIndicatorInsets = webView.scrollView.contentInset
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onContentHeight = onContentHeight
        context.coordinator.onReady = onReady
        let targetStyle: UIUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        if webView.overrideUserInterfaceStyle != targetStyle {
            webView.overrideUserInterfaceStyle = targetStyle
        }
        guard context.coordinator.lastHTML != html else { return }
        context.coordinator.lastHTML = html
        webView.loadHTMLString(html, baseURL: nil)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "tbHeight")
        uiView.navigationDelegate = nil
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var lastHTML: String?
        var onContentHeight: ((CGFloat) -> Void)?
        var onReady: (() -> Void)?

        init(onContentHeight: ((CGFloat) -> Void)?, onReady: (() -> Void)?) {
            self.onContentHeight = onContentHeight
            self.onReady = onReady
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "tbHeight" else { return }
            let value: CGFloat?
            if let num = message.body as? NSNumber {
                value = CGFloat(num.doubleValue)
            } else if let dbl = message.body as? Double {
                value = CGFloat(dbl)
            } else {
                value = nil
            }
            if let value {
                DispatchQueue.main.async { [weak self] in
                    self?.onContentHeight?(value)
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard onContentHeight != nil else {
                DispatchQueue.main.async { [weak self] in
                    self?.onReady?()
                }
                return
            }
            webView.evaluateJavaScript("document.body ? Math.max(document.body.scrollHeight, Math.ceil(document.body.getBoundingClientRect().height)) : document.documentElement.scrollHeight") { [weak self] result, _ in
                if let num = result as? NSNumber {
                    DispatchQueue.main.async {
                        self?.onContentHeight?(CGFloat(num.doubleValue))
                        self?.onReady?()
                    }
                } else {
                    DispatchQueue.main.async {
                        self?.onReady?()
                    }
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.navigationType == .linkActivated,
               let url = navigationAction.request.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}
