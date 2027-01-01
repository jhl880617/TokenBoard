import Foundation

struct MacVideoStreamTarget: Sendable {
    let url: URL
    let headers: [String: String]
    let isPreview: Bool
}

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

struct FileDownloadProgress: Equatable, Sendable {
    let receivedBytes: Int64
    let totalBytes: Int64?
    let bytesPerSecond: Double

    var fraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1, max(0, Double(receivedBytes) / Double(totalBytes)))
    }

    var percentText: String? {
        guard let fraction else { return nil }
        return "\(Int((fraction * 100).rounded()))%"
    }

    var speedText: String {
        Self.formatSpeed(bytesPerSecond)
    }

    var sizeText: String {
        let received = Self.formatByteCount(receivedBytes)
        if let totalBytes, totalBytes > 0 {
            return "\(received)/\(Self.formatByteCount(totalBytes))"
        }
        return received
    }

    static func formatSpeed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return "0 KB/s" }
        let kb = bytesPerSecond / 1024
        if kb < 1 {
            return "\(Int(bytesPerSecond.rounded())) B/s"
        }
        let mb = kb / 1024
        if mb < 1 {
            return kb < 100
                ? "\(trimTrailingZeros(String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), kb))) KB/s"
                : "\(Int(kb.rounded())) KB/s"
        }
        let gb = mb / 1024
        if gb < 1 {
            return "\(trimTrailingZeros(String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), mb))) MB/s"
        }
        return "\(trimTrailingZeros(String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), gb))) GB/s"
    }

    static func formatByteCount(_ bytes: Int64) -> String {
        let value = max(0, bytes)
        if value < 1024 {
            return "\(value) B"
        }
        let kb = Double(value) / 1024
        let mb = kb / 1024
        if mb < 1 {
            return "\(Int(kb.rounded())) KB"
        }
        let gb = mb / 1024
        if gb < 1 {
            let formatted = mb < 10
                ? String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), mb)
                : String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), mb)
            return "\(trimTrailingZeros(formatted)) MB"
        }
        let formatted = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), gb)
        return "\(trimTrailingZeros(formatted)) GB"
    }

    private static func trimTrailingZeros(_ text: String) -> String {
        guard text.contains(".") else { return text }
        var result = text
        while result.last == "0" { result.removeLast() }
        if result.last == "." { result.removeLast() }
        return result
    }
}

enum StreamingHTTPDownloadError: Error {
    case sizeLimitExceeded(Int)
}

/// 共享流式 HTTP 下载器：通过 URLSessionDataDelegate 按数据块累积字节并计算平滑瞬时网速。
final class StreamingHTTPDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = StreamingHTTPDownloader(configuration: .default)

    private final class Transfer: @unchecked Sendable {
        var response: URLResponse?
        var data = Data()
        var receivedBytes: Int64 = 0
        var totalBytes: Int64?
        var reportsProgress = false
        let maxBytes: Int?
        let onProgress: (@Sendable (FileDownloadProgress) -> Void)?
        var continuation: CheckedContinuation<(Data, URLResponse), Error>?
        var lastReportedAt: CFAbsoluteTime = 0
        var samples: [(time: CFAbsoluteTime, bytes: Int64)]
        var customError: Error?

        init(maxBytes: Int?, onProgress: (@Sendable (FileDownloadProgress) -> Void)?) {
            self.maxBytes = maxBytes
            self.onProgress = onProgress
            self.samples = [(CFAbsoluteTimeGetCurrent(), 0)]
        }

        func currentSpeed(now: CFAbsoluteTime) -> Double {
            let window: CFAbsoluteTime = 0.8
            while samples.count > 2, now - samples[0].time > window {
                samples.removeFirst()
            }
            guard let anchor = samples.first else { return 0 }
            let deltaBytes = receivedBytes - anchor.bytes
            guard deltaBytes > 0 else { return 0 }
            let deltaTime = max(now - anchor.time, 0.05)
            return Double(deltaBytes) / deltaTime
        }

        func emitProgress(now: CFAbsoluteTime, force: Bool) {
            guard reportsProgress, let onProgress else { return }
            guard force || now - lastReportedAt >= 0.08 else { return }
            lastReportedAt = now
            let reportedTotal: Int64? = totalBytes.map { max($0, receivedBytes) }
            onProgress(FileDownloadProgress(
                receivedBytes: receivedBytes,
                totalBytes: reportedTotal,
                bytesPerSecond: currentSpeed(now: now)
            ))
        }
    }

    private let lock = NSLock()
    private var transfers: [ObjectIdentifier: Transfer] = [:]
    // 单例发布前完成初始化，避免首次并发请求各自建立会话并复用相同任务编号。
    private var session: URLSession!

    init(configuration config: URLSessionConfiguration) {
        super.init()
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 30
        config.httpMaximumConnectionsPerHost = 6
        let queue = OperationQueue()
        queue.name = "TokenBoard.StreamingHTTPDownloader"
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }

    func fetch(
        request: URLRequest,
        maxBytes: Int? = nil,
        onProgress: (@Sendable (FileDownloadProgress) -> Void)? = nil
    ) async throws -> (Data, URLResponse) {
        let task = session.dataTask(with: request)
        let taskId = ObjectIdentifier(task)
        let transfer = Transfer(maxBytes: maxBytes, onProgress: onProgress)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                transfer.continuation = continuation
                transfers[taskId] = transfer
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.finishTransfer(taskId: taskId, task: task, result: .failure(CancellationError()))
        }
    }

    private func finishTransfer(
        taskId: ObjectIdentifier,
        task: URLSessionTask? = nil,
        result: Result<(Data, URLResponse), Error>
    ) {
        lock.lock()
        let transfer = transfers.removeValue(forKey: taskId)
        let continuation = transfer?.continuation
        transfer?.continuation = nil
        lock.unlock()
        task?.cancel()
        continuation?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        let transfer = transfers[ObjectIdentifier(dataTask)]
        lock.unlock()
        guard let transfer else {
            completionHandler(.cancel)
            return
        }
        transfer.response = response
        let http = response as? HTTPURLResponse
        let isSuccess = http.map { (200..<300).contains($0.statusCode) } ?? true
        let isDir = http?.value(forHTTPHeaderField: "X-TB-File-Kind")?.lowercased() == "dir"
        transfer.reportsProgress = isSuccess && !isDir

        let headerSize = http?.value(forHTTPHeaderField: "X-TB-File-Size").flatMap(Int64.init)
        let hasContentEncoding = (http?.value(forHTTPHeaderField: "Content-Encoding") ?? "").isEmpty == false
        let expected: Int64?
        if hasContentEncoding, let headerSize, headerSize > 0 {
            expected = headerSize
        } else if response.expectedContentLength > 0 {
            expected = response.expectedContentLength
        } else if let headerSize, headerSize > 0 {
            expected = headerSize
        } else {
            expected = nil
        }
        transfer.totalBytes = expected

        if isSuccess, let maxBytes = transfer.maxBytes, let expected, expected > Int64(maxBytes) {
            transfer.customError = StreamingHTTPDownloadError.sizeLimitExceeded(maxBytes)
            completionHandler(.cancel)
            return
        }
        if isSuccess, let expected, expected > 0, expected <= 64 * 1024 * 1024 {
            transfer.data.reserveCapacity(Int(expected))
        }
        let now = CFAbsoluteTimeGetCurrent()
        transfer.samples = [(now, 0)]
        transfer.emitProgress(now: now, force: true)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let transfer = transfers[ObjectIdentifier(dataTask)]
        lock.unlock()
        guard let transfer else { return }
        if let maxBytes = transfer.maxBytes, transfer.data.count + data.count > maxBytes {
            transfer.customError = StreamingHTTPDownloadError.sizeLimitExceeded(maxBytes)
            dataTask.cancel()
            return
        }
        transfer.data.append(data)
        transfer.receivedBytes += Int64(data.count)
        let now = CFAbsoluteTimeGetCurrent()
        transfer.samples.append((now, transfer.receivedBytes))
        transfer.emitProgress(now: now, force: false)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let transfer = transfers.removeValue(forKey: ObjectIdentifier(task))
        let continuation = transfer?.continuation
        transfer?.continuation = nil
        lock.unlock()
        guard let transfer, let continuation else { return }
        if let customError = transfer.customError {
            continuation.resume(throwing: customError)
            return
        }
        if let error {
            continuation.resume(throwing: error)
            return
        }
        guard let response = transfer.response ?? task.response else {
            continuation.resume(throwing: MacFileError.invalidResponse)
            return
        }
        transfer.emitProgress(now: CFAbsoluteTimeGetCurrent(), force: true)
        continuation.resume(returning: (transfer.data, response))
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

    func read(
        path: String,
        onProgress: (@Sendable (FileDownloadProgress) -> Void)? = nil
    ) async throws -> MacFileContent {
        if !ConnectionSettings.configured && T3Settings.isConfigured {
            switch try await T3CodeBackend.shared.readWorkspaceFile(path: path, onProgress: onProgress) {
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
            let content = try await performRawRead(query: path, cached: cachedEntry, onProgress: onProgress)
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

    func videoStreamTarget(path: String, preview: Bool) async throws -> MacVideoStreamTarget {
        let (candidates, token) = try await orderedCandidates()
        guard let base = candidates.first, var components = URLComponents(string: base) else {
            throw MacFileError.notConfigured
        }
        let cleanBase = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = cleanBase.isEmpty ? "/api/v1/fs/raw" : "/\(cleanBase)/api/v1/fs/raw"
        var items = [URLQueryItem(name: "path", value: path)]
        if preview {
            items.append(URLQueryItem(name: "preview", value: "1"))
        }
        components.queryItems = items
        guard let url = components.url else { throw MacFileError.invalidResponse }
        return MacVideoStreamTarget(
            url: url,
            headers: [
                "Authorization": "Bearer " + token,
                "User-Agent": "TokenBoard/1.0",
            ],
            isPreview: preview
        )
    }

    private func performRawRead(
        query: String,
        cached: MacFileContent?,
        onProgress: (@Sendable (FileDownloadProgress) -> Void)? = nil
    ) async throws -> MacFileContent {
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
            // 有备用线路时，首条线路用 5 秒快速失败，避免死局域网 IP 长时间卡死转圈；最终线路放宽到 120 秒避免原片保存超时
            request.timeoutInterval = hasMoreCandidates ? 5 : 120
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("TokenBoard/1.0", forHTTPHeaderField: "User-Agent")
            request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
            if let etag = cached?.etag, !etag.isEmpty {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }

            do {
                let (data, response) = try await StreamingHTTPDownloader.shared.fetch(
                    request: request,
                    onProgress: onProgress
                )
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
