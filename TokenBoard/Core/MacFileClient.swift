import Foundation

struct MacFileEntry: Decodable, Identifiable, Hashable, Sendable {
    let name: String
    let path: String
    let isDir: Bool
    let size: Int

    var id: String { path }
}

struct MacFileListing: Decodable, Sendable {
    let path: String
    let parent: String?
    let entries: [MacFileEntry]
}

struct MacFileContent: Decodable, Sendable {
    let path: String
    var name: String?
    var size: Int?
    var mime: String?
    var kind: String?
    var etag: String?
    var text: String?
    var base64: String?
    var directData: Data?
    var entries: [MacFileEntry]?
    var parent: String?

    enum CodingKeys: String, CodingKey {
        case path, name, size, mime, kind, etag, text, base64, entries, parent
    }

    var rawData: Data? {
        if let directData { return directData }
        guard let base64 else { return nil }
        return Data(base64Encoded: base64, options: .ignoreUnknownCharacters)
    }

    var imageData: Data? {
        guard kind == "image" else { return nil }
        return rawData
    }
}

enum MacFileError: LocalizedError {
    case notConfigured
    case missingToken
    case server(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "尚未配置 Mac 网关地址，请在「设置 → 连接」完成配对。"
        case .missingToken:
            return "缺少访问令牌，请在「设置 → 连接」中填写 Bearer Token。"
        case .server(let message):
            return message
        case .invalidResponse:
            return "网关返回格式异常"
        }
    }
}

/// 通过本机 Python 网关读写 Mac 上的文件，用于对话里点开路径看图/看文件。
/// 优先走 `/api/v1/fs/raw` 二进制直传 + gzip + ETag 304 + 内存缓存 + 活跃线路优先，避免反复转圈。
actor MacFileClient {
    static let shared = MacFileClient()

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 30
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config)
    }()

    private var cache: [String: MacFileContent] = [:]
    private var cacheOrder: [String] = []
    private let maxCachedItems = 24
    private var lastWorkingBase: String?
    private var gatewayScope: [String] = []

    private func currentGatewayScope() -> [String] {
        [ConnectionSettings.urlText, ConnectionSettings.lanURLText, ConnectionSettings.tailscaleURLText,
         ConnectionSettings.tunnelURLText, T3Settings.environmentId]
    }

    private func refreshGatewayScope() {
        let current = currentGatewayScope()
        if gatewayScope != current {
            gatewayScope = current
            lastWorkingBase = nil
            cache.removeAll()
            cacheOrder.removeAll()
        }
    }

    func cached(path: String) -> MacFileContent? {
        refreshGatewayScope()
        guard ConnectionSettings.configured else { return nil }
        return cache[path]
    }

    private func storeInCache(_ content: MacFileContent, forKey key: String) {
        // 不缓存目录（目录内容变化频繁），仅缓存文件
        guard content.entries == nil else { return }
        cache[key] = content
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
        while cacheOrder.count > maxCachedItems {
            let evicted = cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }

    func list(path: String) async throws -> MacFileListing {
        if T3Settings.isConfigured {
            if let listing = try? await T3CodeBackend.shared.browseDirectory(path: path) {
                return listing
            }
            if !ConnectionSettings.configured {
                return try await T3CodeBackend.shared.browseDirectory(path: path)
            }
        }
        return try await performJSON(path: "api/v1/fs/list", query: path, as: MacFileListing.self)
    }

    func read(path: String) async throws -> MacFileContent {
        if !ConnectionSettings.configured && T3Settings.isConfigured {
            switch try await T3CodeBackend.shared.readWorkspaceFile(path: path) {
            case .directory(let listing):
                return MacFileContent(path: listing.path, name: (listing.path as NSString).lastPathComponent,
                                      kind: "dir", entries: listing.entries, parent: listing.parent)
            case .bytes(let path, let data, let mime, let etag):
                return Self.preview(path: path, name: (path as NSString).lastPathComponent,
                                    data: data, size: data.count, mime: mime, etag: etag)
            case .text(let path, let text, let byteLength):
                let name = (path as NSString).lastPathComponent
                return MacFileContent(path: path, name: name, size: byteLength,
                                      mime: "text/plain", kind: "text", text: text, directData: Data(text.utf8))
            }
        }

        refreshGatewayScope()
        let scope = gatewayScope
        let cachedEntry = cache[path]
        func checkScope() throws {
            guard scope == currentGatewayScope() else { throw CancellationError() }
        }
        do {
            let content = try await performRawRead(query: path, cached: cachedEntry)
            try checkScope()
            storeInCache(content, forKey: path)
            return content
        } catch MacFileError.invalidResponse {
            // 兼容旧版未支持 /api/v1/fs/raw 的网关，自动回退 JSON 接口
            let content = try await performJSON(path: "api/v1/fs/read", query: path, as: MacFileContent.self)
            try checkScope()
            storeInCache(content, forKey: path)
            return content
        }
    }

    private func orderedCandidates() async throws -> ([String], String) {
        var candidates = await ConnectionRouter.shared.candidates()
        #if DEBUG
        if let debugURL = ProcessInfo.processInfo.environment["TB_CHAT_DEBUG_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !debugURL.isEmpty {
            candidates = [debugURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))]
        }
        #endif
        guard !candidates.isEmpty else { throw MacFileError.notConfigured }
        if let last = lastWorkingBase, let idx = candidates.firstIndex(of: last), idx > 0 {
            candidates.remove(at: idx)
            candidates.insert(last, at: 0)
        }
        let token: String
        #if DEBUG
        if let envToken = ProcessInfo.processInfo.environment["TB_CHAT_DEBUG_TOKEN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !envToken.isEmpty {
            token = envToken
        } else {
            token = try Self.storedToken()
        }
        #else
        token = try Self.storedToken()
        #endif
        return (candidates, token)
    }

    private func performRawRead(query: String, cached: MacFileContent?) async throws -> MacFileContent {
        let (candidates, token) = try await orderedCandidates()
        var lastError: Error = MacFileError.invalidResponse
        for (index, base) in candidates.enumerated() {
            guard var components = URLComponents(string: base) else { continue }
            let cleanBase = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            components.path = cleanBase.isEmpty ? "/api/v1/fs/raw" : "/\(cleanBase)/api/v1/fs/raw"
            components.queryItems = [URLQueryItem(name: "path", value: query)]
            guard let url = components.url else { continue }

            let hasMoreCandidates = index + 1 < candidates.count
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            // 有备用线路时，首条线路用 3 秒快速失败，避免死局域网 IP 长时间卡死转圈
            request.timeoutInterval = hasMoreCandidates ? 3.5 : 30
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("TokenBoard/1.0", forHTTPHeaderField: "User-Agent")
            request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
            if let etag = cached?.etag, !etag.isEmpty {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw MacFileError.invalidResponse }
                lastWorkingBase = base
                if http.statusCode == 304, let cached {
                    return cached
                }
                if http.statusCode == 404 {
                    let message = Self.errorMessage(from: data)
                    if message.isEmpty {
                        // 旧版网关不认识 /api/v1/fs/raw，返回空 {} 404，回退 /api/v1/fs/read
                        throw MacFileError.invalidResponse
                    }
                    throw MacFileError.server(message)
                }
                guard (200..<300).contains(http.statusCode) else {
                    let message = Self.errorMessage(from: data)
                    throw MacFileError.server(message.isEmpty ? "请求失败（HTTP \(http.statusCode)）" : message)
                }

                let fileKindHeader = http.value(forHTTPHeaderField: "X-TB-File-Kind")?.lowercased()
                if fileKindHeader == "dir" {
                    let listing = try JSONDecoder().decode(MacFileListing.self, from: data)
                    return MacFileContent(
                        path: listing.path,
                        name: (listing.path as NSString).lastPathComponent,
                        kind: "dir",
                        entries: listing.entries,
                        parent: listing.parent
                    )
                }

                let resolvedPath = Self.decodeHeaderBase64(http.value(forHTTPHeaderField: "X-TB-File-Path")) ?? query
                let resolvedName = Self.decodeHeaderBase64(http.value(forHTTPHeaderField: "X-TB-File-Name"))
                    ?? (resolvedPath as NSString).lastPathComponent
                let size = http.value(forHTTPHeaderField: "X-TB-File-Size").flatMap(Int.init) ?? data.count
                let rawMime = (http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream")
                    .split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces).lowercased() }
                    ?? "application/octet-stream"
                let etag = http.value(forHTTPHeaderField: "ETag")
                return Self.preview(path: resolvedPath, name: resolvedName, data: data,
                                    size: size, mime: rawMime, etag: etag)
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastError = error
                if let macError = error as? MacFileError {
                    switch macError {
                    case .server, .invalidResponse:
                        throw macError
                    default:
                        break
                    }
                }
            }
        }
        throw lastError
    }

    private func performJSON<T: Decodable>(path: String, query: String, as type: T.Type) async throws -> T {
        let (candidates, token) = try await orderedCandidates()
        var lastError: Error = MacFileError.invalidResponse
        for (index, base) in candidates.enumerated() {
            guard var components = URLComponents(string: base) else { continue }
            let cleanBase = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            components.path = cleanBase.isEmpty ? "/\(path)" : "/\(cleanBase)/\(path)"
            components.queryItems = [URLQueryItem(name: "path", value: query)]
            guard let url = components.url else { continue }
            let hasMoreCandidates = index + 1 < candidates.count
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.timeoutInterval = hasMoreCandidates ? 3.5 : 30
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("TokenBoard/1.0", forHTTPHeaderField: "User-Agent")
            request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw MacFileError.invalidResponse }
                lastWorkingBase = base
                guard (200..<300).contains(http.statusCode) else {
                    let message = Self.errorMessage(from: data)
                    throw MacFileError.server(message.isEmpty ? "请求失败（HTTP \(http.statusCode)）" : message)
                }
                return try JSONDecoder().decode(T.self, from: data)
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastError = error
                if let macError = error as? MacFileError, case .server = macError { throw macError }
            }
        }
        throw lastError
    }

    private static func decodeHeaderBase64(_ value: String?) -> String? {
        guard let value, let data = Data(base64Encoded: value, options: .ignoreUnknownCharacters) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func preview(path: String, name: String, data: Data, size: Int,
                                mime: String, etag: String?) -> MacFileContent {
        let ext = (name as NSString).pathExtension.lowercased()
        let mime = mime.lowercased()
        let kind: String
        let format: String
        if mime.contains("svg") || ext == "svg" { kind = "svg"; format = "image/svg+xml" }
        else if mime == "application/pdf" || ext == "pdf" { kind = "pdf"; format = "application/pdf" }
        else if mime.hasPrefix("image/") { kind = "image"; format = mime }
        else if isTextLike(mime: mime, ext: ext) { kind = "text"; format = mime }
        else { kind = "binary"; format = mime }
        let text = kind == "svg" || kind == "text" ? String(decoding: data, as: UTF8.self) : nil
        return MacFileContent(path: path, name: name, size: size, mime: format, kind: kind,
                              etag: etag, text: text, directData: data)
    }

    private static func isTextLike(mime: String, ext: String) -> Bool {
        if mime.hasPrefix("text/") || mime == "application/json" || mime == "application/xml" {
            return true
        }
        return [
            "swift", "py", "md", "markdown", "mdx", "txt", "log", "json", "yml", "yaml",
            "toml", "sh", "ts", "js", "tsx", "jsx", "html", "css", "sql", "plist",
            "entitlements", "csv", "ini", "conf", "xml",
        ].contains(ext)
    }

    private static func storedToken() throws -> String {
        do {
            return try ConnectionSettings.token()
        } catch {
            throw MacFileError.missingToken
        }
    }

    private static func errorMessage(from data: Data) -> String {
        struct Payload: Decodable { let error: String? }
        return (try? JSONDecoder().decode(Payload.self, from: data))?.error ?? ""
    }
}
