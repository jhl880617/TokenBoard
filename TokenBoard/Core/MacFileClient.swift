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
    var text: String?
    var base64: String?
    var entries: [MacFileEntry]?
    var parent: String?

    var imageData: Data? {
        guard kind == "image", let base64 else { return nil }
        return Data(base64Encoded: base64)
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
actor MacFileClient {
    static let shared = MacFileClient()

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    func list(path: String) async throws -> MacFileListing {
        if T3Settings.isConfigured {
            if let listing = try? await T3CodeBackend.shared.browseDirectory(path: path) {
                return listing
            }
            if !ConnectionSettings.configured {
                return try await T3CodeBackend.shared.browseDirectory(path: path)
            }
        }
        return try await perform(path: "api/v1/fs/list", query: path, as: MacFileListing.self)
    }

    func read(path: String) async throws -> MacFileContent {
        if !ConnectionSettings.configured && T3Settings.isConfigured {
            if let listing = try? await T3CodeBackend.shared.browseDirectory(path: path),
               !listing.entries.isEmpty || path.hasSuffix("/") {
                return MacFileContent(
                    path: listing.path,
                    name: URL(fileURLWithPath: listing.path).lastPathComponent,
                    kind: "dir",
                    entries: listing.entries,
                    parent: listing.parent
                )
            }
            throw MacFileError.server("仅连接 T3 时支持浏览目录；查看原始文件内容需配置 tbcode 网关。")
        }
        return try await perform(path: "api/v1/fs/read", query: path, as: MacFileContent.self)
    }

    private func perform<T: Decodable>(path: String, query: String, as type: T.Type) async throws -> T {
        var candidates = await ConnectionRouter.shared.candidates()
        #if DEBUG
        if let debugURL = ProcessInfo.processInfo.environment["TB_CHAT_DEBUG_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !debugURL.isEmpty {
            candidates = [debugURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))]
        }
        #endif
        guard !candidates.isEmpty else { throw MacFileError.notConfigured }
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
        var lastError: Error = MacFileError.invalidResponse
        for base in candidates {
            guard var components = URLComponents(string: base) else { continue }
            let cleanBase = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            components.path = cleanBase.isEmpty ? "/\(path)" : "/\(cleanBase)/\(path)"
            components.queryItems = [URLQueryItem(name: "path", value: query)]
            guard let url = components.url else { continue }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("TokenBoard/1.0", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw MacFileError.invalidResponse }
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
