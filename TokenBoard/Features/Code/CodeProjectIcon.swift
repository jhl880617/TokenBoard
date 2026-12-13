import SwiftUI
import UIKit
import WebKit
import Observation

/// T3 项目图标：favicon 原图优先，其次 emoji / lucide / 文字缩写（颜色与语义和 T3 一致）。
enum CodeProjectIconPalette {
    static let order = [
        "gray", "red", "orange", "amber", "yellow", "lime", "green", "emerald",
        "teal", "cyan", "sky", "blue", "indigo", "violet", "purple", "fuchsia", "pink", "rose",
    ]

    private static let hexValues: [String: String] = [
        "gray": "6E6D68",
        "red": "EF4444",
        "orange": "F97316",
        "amber": "F59E0B",
        "yellow": "EAB308",
        "lime": "84CC16",
        "green": "22C55E",
        "emerald": "10B981",
        "teal": "14B8A6",
        "cyan": "06B6D4",
        "sky": "0EA5E9",
        "blue": "3B82F6",
        "indigo": "6366F1",
        "violet": "8B5CF6",
        "purple": "A855F7",
        "fuchsia": "D946EF",
        "pink": "EC4899",
        "rose": "F43F5E",
    ]

    static func hex(for name: String?) -> String {
        hexValues[name ?? ""] ?? hexValues["gray"]!
    }

    static func color(for name: String?) -> Color {
        Color(codeIconHex: hex(for: name))
    }

    /// T3 的 Kde：小写 + NFKC 后按 31 进制哈希落到调色板。
    static func hashedName(for text: String) -> String {
        let normalized = text.precomposedStringWithCompatibilityMapping.lowercased()
        let source = normalized.isEmpty ? "project" : normalized
        var hash = 0
        for scalar in source.unicodeScalars {
            hash = (hash &* 31 &+ Int(scalar.value)) % order.count
        }
        return order[hash]
    }

    /// T3 的 Wde：首词首字母 + 首词内数字 / 尾词首字母 / 首词末字母。
    static func monogram(for text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "PR" }
        let words = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let firstWord = words.first, let first = firstWord.first else { return "PR" }
        let head = String(first).uppercased()
        if let digit = firstWord.dropFirst().first(where: { $0.isNumber }) {
            return head + String(digit)
        }
        if words.count > 1, let last = words.last?.first {
            return head + String(last).uppercased()
        }
        if firstWord.count > 1, let last = firstWord.last {
            return head + String(last).uppercased()
        }
        return head
    }
}

/// T3 项目图标选择器里的 lucide 图形（24×24，stroke 2）。
enum CodeProjectGlyphs {
    private static let lucidePaths: [String: String] = [
        "book-open": "<path d=\"M12 7v14\"/><path d=\"M3 18a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1h5a4 4 0 0 1 4 4 4 4 0 0 1 4-4h5a1 1 0 0 1 1 1v13a1 1 0 0 1-1 1h-6a3 3 0 0 0-3 3 3 3 0 0 0-3-3z\"/>",
        "bot": "<path d=\"M12 8V4H8\"/><rect width=\"16\" height=\"12\" x=\"4\" y=\"8\" rx=\"2\"/><path d=\"M2 14h2\"/><path d=\"M20 14h2\"/><path d=\"M15 13v2\"/><path d=\"M9 13v2\"/>",
        "cloud-cog": "<path d=\"m10.852 19.772-.383.924\"/><path d=\"m13.148 14.228.383-.923\"/><path d=\"M13.148 19.772a3 3 0 1 0-2.296-5.544l-.383-.923\"/><path d=\"m13.53 20.696-.382-.924a3 3 0 1 1-2.296-5.544\"/><path d=\"m14.772 15.852.923-.383\"/><path d=\"m14.772 18.148.923.383\"/><path d=\"M4.2 15.1a7 7 0 1 1 9.93-9.858A7 7 0 0 1 15.71 8h1.79a4.5 4.5 0 0 1 2.5 8.2\"/><path d=\"m9.228 15.852-.923-.383\"/><path d=\"m9.228 18.148-.923.383\"/>",
        "code-2": "<path d=\"m18 16 4-4-4-4\"/><path d=\"m6 8-4 4 4 4\"/><path d=\"m14.5 4-5 16\"/>",
        "database": "<ellipse cx=\"12\" cy=\"5\" rx=\"9\" ry=\"3\"/><path d=\"M3 5V19A9 3 0 0 0 21 19V5\"/><path d=\"M3 12A9 3 0 0 0 21 12\"/>",
        "flask-conical": "<path d=\"M14 2v6a2 2 0 0 0 .245.96l5.51 10.08A2 2 0 0 1 18 22H6a2 2 0 0 1-1.755-2.96l5.51-10.08A2 2 0 0 0 10 8V2\"/><path d=\"M6.453 15h11.094\"/><path d=\"M8.5 2h7\"/>",
        "folder-code": "<path d=\"M10 10.5 8 13l2 2.5\"/><path d=\"m14 10.5 2 2.5-2 2.5\"/><path d=\"M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2z\"/>",
        "gamepad-2": "<line x1=\"6\" x2=\"10\" y1=\"11\" y2=\"11\"/><line x1=\"8\" x2=\"8\" y1=\"9\" y2=\"13\"/><line x1=\"15\" x2=\"15.01\" y1=\"12\" y2=\"12\"/><line x1=\"18\" x2=\"18.01\" y1=\"10\" y2=\"10\"/><path d=\"M17.32 5H6.68a4 4 0 0 0-3.978 3.59c-.006.052-.01.101-.017.152C2.604 9.416 2 14.456 2 16a3 3 0 0 0 3 3c1 0 1.5-.5 2-1l1.414-1.414A2 2 0 0 1 9.828 16h4.344a2 2 0 0 1 1.414.586L17 18c.5.5 1 1 2 1a3 3 0 0 0 3-3c0-1.545-.604-6.584-.685-7.258-.007-.05-.011-.1-.017-.151A4 4 0 0 0 17.32 5z\"/>",
        "git-branch": "<path d=\"M15 6a9 9 0 0 0-9 9V3\"/><circle cx=\"18\" cy=\"6\" r=\"3\"/><circle cx=\"6\" cy=\"18\" r=\"3\"/>",
        "globe-2": "<circle cx=\"12\" cy=\"12\" r=\"10\"/><path d=\"M12 2a14.5 14.5 0 0 0 0 20 14.5 14.5 0 0 0 0-20\"/><path d=\"M2 12h20\"/>",
        "image": "<rect width=\"18\" height=\"18\" x=\"3\" y=\"3\" rx=\"2\" ry=\"2\"/><circle cx=\"9\" cy=\"9\" r=\"2\"/><path d=\"m21 15-3.086-3.086a2 2 0 0 0-2.828 0L6 21\"/>",
        "layers-3": "<path d=\"M12.83 2.18a2 2 0 0 0-1.66 0L2.6 6.08a1 1 0 0 0 0 1.83l8.58 3.91a2 2 0 0 0 1.66 0l8.58-3.9a1 1 0 0 0 0-1.83Z\"/><path d=\"m22 17.65-9.17 4.16a2 2 0 0 1-1.66 0L2 17.65\"/><path d=\"m22 12.65-9.17 4.16a2 2 0 0 1-1.66 0L2 12.65\"/>",
        "message-square-dashed": "<path d=\"M14 3h2\"/><path d=\"M16 19h-2\"/><path d=\"M2 12v-2\"/><path d=\"M2 16v5.286a.71.71 0 0 0 1.212.502l1.149-1.149\"/><path d=\"M20 19a2 2 0 0 0 2-2v-1\"/><path d=\"M22 10v2\"/><path d=\"M22 6V5a2 2 0 0 0-2-2\"/><path d=\"M4 3a2 2 0 0 0-2 2v1\"/><path d=\"M8 19h2\"/><path d=\"M8 3h2\"/>",
        "monitor": "<rect width=\"20\" height=\"14\" x=\"2\" y=\"3\" rx=\"2\"/><line x1=\"8\" x2=\"16\" y1=\"21\" y2=\"21\"/><line x1=\"12\" x2=\"12\" y1=\"17\" y2=\"21\"/>",
        "music": "<path d=\"M9 18V5l12-2v13\"/><circle cx=\"6\" cy=\"18\" r=\"3\"/><circle cx=\"18\" cy=\"16\" r=\"3\"/>",
        "package": "<path d=\"M11 21.73a2 2 0 0 0 2 0l7-4A2 2 0 0 0 21 16V8a2 2 0 0 0-1-1.73l-7-4a2 2 0 0 0-2 0l-7 4A2 2 0 0 0 3 8v8a2 2 0 0 0 1 1.73z\"/><path d=\"M12 22V12\"/><polyline points=\"3.29 7 12 12 20.71 7\"/><path d=\"m7.5 4.27 9 5.15\"/>",
        "rocket": "<path d=\"M4.5 16.5c-1.5 1.26-2 5-2 5s3.74-.5 5-2c.71-.84.7-2.13-.09-2.91a2.18 2.18 0 0 0-2.91-.09z\"/><path d=\"m12 15-3-3a22 22 0 0 1 2-3.95A12.88 12.88 0 0 1 22 2c0 2.72-.78 7.5-6 11a22.35 22.35 0 0 1-4 2z\"/><path d=\"M9 12H4s.55-3.03 2-4c1.62-1.08 5 0 5 0\"/><path d=\"M12 15v5s3.03-.55 4-2c1.08-1.62 0-5 0-5\"/>",
        "server": "<rect width=\"20\" height=\"8\" x=\"2\" y=\"2\" rx=\"2\" ry=\"2\"/><rect width=\"20\" height=\"8\" x=\"2\" y=\"14\" rx=\"2\" ry=\"2\"/><line x1=\"6\" x2=\"6.01\" y1=\"6\" y2=\"6\"/><line x1=\"6\" x2=\"6.01\" y1=\"18\" y2=\"18\"/>",
        "shield-check": "<path d=\"M20 13c0 5-3.5 7.5-7.66 8.95a1 1 0 0 1-.67-.01C7.5 20.5 4 18 4 13V6a1 1 0 0 1 1-1c2 0 4.5-1.2 6.24-2.72a1.17 1.17 0 0 1 1.52 0C14.51 3.81 17 5 19 5a1 1 0 0 1 1 1z\"/><path d=\"m9 12 2 2 4-4\"/>",
        "shopping-bag": "<path d=\"M16 10a4 4 0 0 1-8 0\"/><path d=\"M3.103 6.034h17.794\"/><path d=\"M3.4 5.467a2 2 0 0 0-.4 1.2V20a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2V6.667a2 2 0 0 0-.4-1.2l-2-2.667A2 2 0 0 0 17 2H7a2 2 0 0 0-1.6.8z\"/>",
        "smartphone": "<rect width=\"14\" height=\"20\" x=\"5\" y=\"2\" rx=\"2\" ry=\"2\"/><path d=\"M12 18h.01\"/>",
        "sparkles": "<path d=\"M11.017 2.814a1 1 0 0 1 1.966 0l1.051 5.558a2 2 0 0 0 1.594 1.594l5.558 1.051a1 1 0 0 1 0 1.966l-5.558 1.051a2 2 0 0 0-1.594 1.594l-1.051 5.558a1 1 0 0 1-1.966 0l-1.051-5.558a2 2 0 0 0-1.594-1.594l-5.558-1.051a1 1 0 0 1 0-1.966l5.558-1.051a2 2 0 0 0 1.594-1.594z\"/><path d=\"M20 2v4\"/><path d=\"M22 4h-4\"/><circle cx=\"4\" cy=\"20\" r=\"2\"/>",
        "terminal": "<path d=\"M12 19h8\"/><path d=\"m4 17 6-6-6-6\"/>",
        "workflow": "<rect width=\"8\" height=\"8\" x=\"3\" y=\"3\" rx=\"2\"/><path d=\"M7 11v4a2 2 0 0 0 2 2h4\"/><rect width=\"8\" height=\"8\" x=\"13\" y=\"13\" rx=\"2\"/>",
        "wrench": "<path d=\"M14.7 6.3a1 1 0 0 0 0 1.4l1.6 1.6a1 1 0 0 0 1.4 0l3.106-3.105c.32-.322.863-.22.983.218a6 6 0 0 1-8.259 7.057l-7.91 7.91a1 1 0 0 1-2.999-3l7.91-7.91a6 6 0 0 1 7.057-8.259c.438.12.54.662.219.984z\"/>",
    ]

    static func svg(name: String, colorHex: String) -> String? {
        guard let body = lucidePaths[name] else { return nil }
        let head = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"24\" height=\"24\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"#\(colorHex)\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\">"
        return head + body + "</svg>"
    }
}

/// 离屏把图片 / SVG 画成 PNG：位图直接用 UIImage 原生缩放（零 WKWebView），SVG 复用单个共享 WKWebView 串行渲染并落盘缓存。
@MainActor
enum CodeProjectIconRenderer {
    private final class NavigationWaiter: NSObject, WKNavigationDelegate {
        var continuation: CheckedContinuation<Void, Never>?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish() }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish() }

        private func finish() {
            continuation?.resume()
            continuation = nil
        }
    }

    private static let pixelSize: CGFloat = 96
    private static var sharedWebView: WKWebView?
    private static var isWebViewBusy = false
    private static var waiters: [CheckedContinuation<Void, Never>] = []

    private static func acquireWebViewSlot() async {
        if !isWebViewBusy {
            isWebViewBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private static func releaseWebViewSlot() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else {
            isWebViewBusy = false
        }
    }

    private static func webViewInstance() -> WKWebView {
        if let existing = sharedWebView { return existing }
        let side = pixelSize
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: side, height: side),
            configuration: WKWebViewConfiguration()
        )
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        sharedWebView = webView
        return webView
    }

    static func render(data: Data) async -> UIImage? {
        guard !data.isEmpty else { return nil }
        let mime = mimeType(for: data)
        guard mime != "application/octet-stream" else { return nil }
        // 位图格式直接离屏原生解码并缩放，避免启动 WKWebView 造成主线程卡顿。
        if mime != "image/svg+xml" {
            let side = pixelSize
            return await Task.detached(priority: .utility) {
                Self.decodeRaster(data: data, side: side)
            }.value
        }
        return await renderSVG(source: "data:\(mime);base64,\(data.base64EncodedString())")
    }

    static func render(svg: String) async -> UIImage? {
        guard let data = svg.data(using: .utf8) else { return nil }
        return await render(data: data)
    }

    nonisolated private static func decodeRaster(data: Data, side: CGFloat) -> UIImage? {
        guard let source = UIImage(data: data), source.size.width > 0, source.size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        return renderer.image { _ in
            let scale = max(side / source.size.width, side / source.size.height)
            let w = source.size.width * scale
            let h = source.size.height * scale
            source.draw(in: CGRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h))
        }
    }

    static func mimeType(for data: Data) -> String {
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if data.starts(with: [0x47, 0x49, 0x46]) { return "image/gif" }
        if data.starts(with: [0x52, 0x49, 0x46, 0x46]) { return "image/webp" }
        if let head = String(data: data.prefix(512), encoding: .utf8),
           head.contains("<svg") || head.hasPrefix("<?xml") {
            return "image/svg+xml"
        }
        return "application/octet-stream"
    }

    private static func renderSVG(source: String) async -> UIImage? {
        await acquireWebViewSlot()
        defer { releaseWebViewSlot() }

        let side = pixelSize
        let webView = webViewInstance()
        let waiter = NavigationWaiter()
        webView.navigationDelegate = waiter
        defer {
            webView.navigationDelegate = nil
            webView.stopLoading()
        }
        let html = """
        <!DOCTYPE html><html><head><meta name="viewport" content="width=device-width, initial-scale=1"></head>
        <body style="margin:0;padding:0;background:transparent;overflow:hidden;">
        <img id="icon" src="\(source)" style="position:absolute;left:-9999px;top:0;width:\(Int(side))px;height:\(Int(side))px;" />
        </body></html>
        """
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiter.continuation = continuation
            webView.loadHTMLString(html, baseURL: nil)
        }
        let result = try? await webView.callAsyncJavaScript(
            """
            return await new Promise((resolve) => {
              const img = document.getElementById('icon');
              const size = S;
              function finish() {
                try {
                  const iw = img.naturalWidth || size;
                  const ih = img.naturalHeight || size;
                  const scale = Math.max(size / iw, size / ih);
                  const w = iw * scale;
                  const h = ih * scale;
                  const canvas = document.createElement('canvas');
                  canvas.width = size;
                  canvas.height = size;
                  const ctx = canvas.getContext('2d');
                  ctx.clearRect(0, 0, size, size);
                  ctx.drawImage(img, (size - w) / 2, (size - h) / 2, w, h);
                  resolve(canvas.toDataURL('image/png'));
                } catch (error) {
                  resolve('');
                }
              }
              if (img.complete && img.naturalWidth) {
                finish();
              } else {
                img.onload = finish;
                img.onerror = () => resolve('');
                setTimeout(() => resolve(''), 4000);
              }
            });
            """,
            arguments: ["S": side],
            contentWorld: .page
        )
        guard let dataURL = result as? String,
              let comma = dataURL.firstIndex(of: ","),
              let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])),
              let image = UIImage(data: data) else { return nil }
        return image
    }
}

/// 项目图标缓存：favicon 字节与 lucide 渲染结果同时做内存与磁盘 PNG 缓存，冷启动不再重复起 WebKit。
@MainActor
@Observable
final class CodeProjectIconCache {
    static let shared = CodeProjectIconCache()

    private(set) var projectImages: [String: UIImage] = [:]
    private(set) var glyphImages: [String: UIImage] = [:]
    @ObservationIgnored private var loadingProjects: Set<String> = []
    @ObservationIgnored private var loadingGlyphs: Set<String> = []
    @ObservationIgnored private var failedProjects: Set<String> = []
    @ObservationIgnored private var failedGlyphs: Set<String> = []

    nonisolated private static let diskDirectory: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = caches.appendingPathComponent("CodeProjectIcons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    nonisolated private static func diskURL(for cacheKey: String) -> URL {
        // 稳定 FNV-1a 64-bit 哈希，避免特殊字符和超长文件名。
        var hash: UInt64 = 14695981039346656037
        for byte in cacheKey.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return diskDirectory.appendingPathComponent(String(format: "%016llx.png", hash))
    }

    nonisolated private static func loadFromDisk(cacheKey: String) -> UIImage? {
        let url = diskURL(for: cacheKey)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    nonisolated private static func saveToDisk(_ image: UIImage, cacheKey: String) {
        guard let data = image.pngData() else { return }
        try? data.write(to: diskURL(for: cacheKey), options: .atomic)
    }

    private func scopedKey(_ project: CodeProject) -> String {
        let host = T3Settings.environmentId
        return (host.isEmpty ? T3Settings.baseURLText : host) + "|" + project.iconCacheKey
    }

    func image(for project: CodeProject) -> UIImage? {
        projectImages[scopedKey(project)]
    }

    func glyph(named name: String, color: String?) -> UIImage? {
        glyphImages[glyphKey(name: name, color: color)]
    }

    func loadIfNeeded(project: CodeProject) {
        let key = scopedKey(project)
        guard projectImages[key] == nil, !loadingProjects.contains(key), !failedProjects.contains(key) else { return }
        if let faviconPath = project.faviconPath, !faviconPath.isEmpty {
            loadingProjects.insert(key)
            let diskKey = "project|\(key)"
            Task {
                defer { loadingProjects.remove(key) }
                if let cached = await Task.detached(priority: .utility, operation: {
                    Self.loadFromDisk(cacheKey: diskKey)
                }).value {
                    projectImages[key] = cached
                    return
                }
                do {
                    guard key == scopedKey(project) else { return }
                    let data = try await T3CodeBackend.shared.projectFaviconData(
                        workspaceRoot: project.workspaceRoot,
                        faviconPath: faviconPath
                    )
                    if let image = await CodeProjectIconRenderer.render(data: data) {
                        projectImages[key] = image
                        Task.detached(priority: .utility) { Self.saveToDisk(image, cacheKey: diskKey) }
                    } else {
                        failedProjects.insert(key)
                    }
                } catch {
                    failedProjects.insert(key)
                }
            }
        } else if let icon = project.icon, icon.kind == .lucide {
            loadGlyphIfNeeded(name: icon.name ?? "folder-code", color: icon.color)
        }
    }

    func loadGlyphIfNeeded(name: String, color: String?) {
        let key = glyphKey(name: name, color: color)
        guard glyphImages[key] == nil, !loadingGlyphs.contains(key), !failedGlyphs.contains(key) else { return }
        guard let svg = CodeProjectGlyphs.svg(name: name, colorHex: CodeProjectIconPalette.hex(for: color)) else {
            failedGlyphs.insert(key)
            return
        }
        loadingGlyphs.insert(key)
        let diskKey = "glyph|\(key)"
        Task {
            defer { loadingGlyphs.remove(key) }
            if let cached = await Task.detached(priority: .utility, operation: {
                Self.loadFromDisk(cacheKey: diskKey)
            }).value {
                glyphImages[key] = cached
                return
            }
            if let image = await CodeProjectIconRenderer.render(svg: svg) {
                glyphImages[key] = image
                Task.detached(priority: .utility) { Self.saveToDisk(image, cacheKey: diskKey) }
            } else {
                failedGlyphs.insert(key)
            }
        }
    }

    private func glyphKey(name: String, color: String?) -> String {
        "\(name)|\(color ?? "gray")"
    }
}

/// 与 T3 一致的项目图标视图：真实 favicon 优先，否则按 icon 类型回落。
struct CodeProjectIconView: View {
    var project: CodeProject? = nil
    var fallbackName: String = ""
    var size: CGFloat = 14

    private let cache = CodeProjectIconCache.shared
    private static let looseGlyph = "message-square-dashed"

    var body: some View {
        Group {
            if let project, let image = cache.image(for: project) {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else if let project, let icon = project.icon, icon.kind == .emoji {
                Text(icon.emoji ?? "📁")
                    .font(.system(size: size * 0.82))
            } else if let project, let icon = project.icon, icon.kind == .lucide {
                lucideView(name: icon.name ?? "folder-code", color: icon.color)
            } else if let project, let icon = project.icon, icon.kind == .monogram {
                monogramBadge(icon.text ?? initials(for: project), colorName: icon.color)
            } else if let project {
                monogramBadge(initials(for: project), colorName: nil)
            } else if fallbackName == "无项目" || fallbackName.isEmpty {
                lucideView(name: Self.looseGlyph, color: "gray")
            } else {
                monogramBadge(CodeProjectIconPalette.monogram(for: fallbackName), colorName: nil)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
        .accessibilityHidden(true)
        .task(id: project?.iconCacheKey ?? "loose") {
            if let project {
                cache.loadIfNeeded(project: project)
            } else {
                cache.loadGlyphIfNeeded(name: Self.looseGlyph, color: "gray")
            }
        }
    }

    @ViewBuilder
    private func lucideView(name: String, color: String?) -> some View {
        if let image = cache.glyph(named: name, color: color) {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
        } else {
            ClaudeGlyph.squareDashed.sized(size * 0.86)
                .foregroundStyle(CodeProjectIconPalette.color(for: color))
        }
    }

    private func monogramBadge(_ text: String, colorName: String?) -> some View {
        let color = CodeProjectIconPalette.color(
            for: colorName ?? CodeProjectIconPalette.hashedName(for: initialsSource)
        )
        return RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(color.opacity(0.16))
            .overlay {
                Text(text)
                    .font(.system(size: size * 0.44, weight: .semibold, design: .rounded))
                    .foregroundStyle(color)
                    .minimumScaleFactor(0.55)
                    .lineLimit(1)
                    .padding(1)
            }
    }

    private var initialsSource: String {
        if let project { return project.displayTitle }
        return fallbackName.isEmpty ? "project" : fallbackName
    }

    private func initials(for project: CodeProject) -> String {
        CodeProjectIconPalette.monogram(for: project.displayTitle)
    }
}

private extension Color {
    init(codeIconHex hex: String) {
        var value: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&value)
        self.init(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            opacity: 1
        )
    }
}
