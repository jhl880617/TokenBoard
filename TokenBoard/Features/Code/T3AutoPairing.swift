import Foundation

/// Mac 端 tbcode 网关返回的 T3 状态快照（GET /api/v1/t3/status）。
struct MacT3GatewayStatus: Decodable, Sendable, Equatable {
    let installed: Bool
    let running: Bool
    let port: Int
    let routes: [String]
    let appPath: String?
    let canLaunch: Bool
    let launching: Bool
    let quarantined: Bool?
}

/// Mac 端远程启动 T3 的返回结果（POST /api/v1/t3/launch）。
struct MacT3LaunchResult: Decodable, Sendable {
    let ok: Bool
    let started: Bool?
    let alreadyRunning: Bool?
    let error: String?
    let status: MacT3GatewayStatus?
}

/// TokenBoard 网关（tbcode）的可达性与 T3 状态。
enum MacT3GatewayReachability: Sendable, Equatable {
    case unknown
    case unconfigured
    case unreachable
    case online(MacT3GatewayStatus)

    var isOnline: Bool {
        if case .online = self { return true }
        return false
    }
}

/// 扫码配对 TokenBoard 网关后，顺手用网关现取的配对码连上本机 T3。
@MainActor
enum T3AutoPairing {
    fileprivate struct GatewayPayload: Decodable {
        let available: Bool
        let code: String?
        let urls: [String]?
    }

    private static var isRunning = false

    /// 仅在 T3 尚未配对时执行，失败时保持网关连接不受影响。
    static func pairFromGatewayIfNeeded() async -> Bool {
        guard !T3Settings.isConfigured else { return false }
        return await pairFromGateway(force: false)
    }

    /// 强制通过 tbcode 网关重新签发 T3 配对码并更新本地凭据（用于 401/403 凭据失效自愈或启动后自动配对）。
    static func pairFromGateway(force: Bool) async -> Bool {
        guard !isRunning else { return false }
        if !force, T3Settings.isConfigured { return false }
        isRunning = true
        defer { isRunning = false }

        guard let token = try? ConnectionSettings.token() else { return false }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        let candidates = await ConnectionRouter.shared.candidates()
        for candidate in candidates {
            guard let base = URL(string: candidate) else { continue }
            var request = URLRequest(url: base.appendingPathComponent("api/v1/t3/pairing"))
            request.timeoutInterval = 8
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse,
                  http.statusCode == 200,
                  let payload = try? JSONDecoder().decode(GatewayPayload.self, from: data)
            else { continue }

            guard payload.available,
                  let code = payload.code?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !code.isEmpty,
                  let urls = payload.urls, !urls.isEmpty else { return false }

            for url in urls {
                do {
                    try await T3Settings.pair(baseURL: url, code: code, routes: urls, session: session)
                    return true
                } catch {
                    continue
                }
            }
            return false
        }
        return false
    }
}

/// 通过已配对的 Mac 端 tbcode 网关探测 T3 状态、远程启动 T3 或刷新配对凭据。
@MainActor
enum MacT3GatewayClient {
    static var isConfigured: Bool {
        guard !ConnectionSettings.resolvedCandidateURLs().isEmpty,
              let token = try? ConnectionSettings.token(),
              !token.isEmpty else {
            return false
        }
        return true
    }

    static func fetchStatus(timeout: TimeInterval = 4) async -> MacT3GatewayReachability {
        guard let token = try? ConnectionSettings.token(),
              !token.isEmpty else {
            return .unconfigured
        }
        let candidates = await ConnectionRouter.shared.candidates()
        guard !candidates.isEmpty else { return .unconfigured }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 2
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        for candidate in candidates {
            guard let base = URL(string: candidate) else { continue }
            var request = URLRequest(url: base.appendingPathComponent("api/v1/t3/status"))
            request.timeoutInterval = timeout
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse,
                  http.statusCode == 200,
                  let status = try? JSONDecoder().decode(MacT3GatewayStatus.self, from: data)
            else { continue }
            return .online(status)
        }
        return .unreachable
    }

    static func launchT3(timeout: TimeInterval = 22) async -> MacT3LaunchResult {
        guard let token = try? ConnectionSettings.token(),
              !token.isEmpty else {
            return MacT3LaunchResult(
                ok: false,
                started: nil,
                alreadyRunning: nil,
                error: "尚未配对 Mac 端 tbcode 网关，无法远程启动 T3。",
                status: nil
            )
        }
        let candidates = await ConnectionRouter.shared.candidates()
        guard !candidates.isEmpty else {
            return MacT3LaunchResult(
                ok: false,
                started: nil,
                alreadyRunning: nil,
                error: "未配置 Mac 网关地址。",
                status: nil
            )
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 3
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        for candidate in candidates {
            guard let base = URL(string: candidate) else { continue }
            var request = URLRequest(url: base.appendingPathComponent("api/v1/t3/launch"))
            request.httpMethod = "POST"
            request.timeoutInterval = timeout
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("{}".utf8)
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse else { continue }
            if http.statusCode == 401 || http.statusCode == 403 {
                return MacT3LaunchResult(
                    ok: false,
                    started: nil,
                    alreadyRunning: nil,
                    error: "Mac 网关访问令牌已失效，请重新扫码配对 tbcode。",
                    status: nil
                )
            }
            if let decoded = try? JSONDecoder().decode(MacT3LaunchResult.self, from: data) {
                return decoded
            }
            if http.statusCode == 404 {
                return MacT3LaunchResult(
                    ok: false,
                    started: nil,
                    alreadyRunning: nil,
                    error: "Mac 端 tbcode 版本过旧，请重启或更新后台服务后重试。",
                    status: nil
                )
            }
        }
        return MacT3LaunchResult(
            ok: false,
            started: nil,
            alreadyRunning: nil,
            error: "无法连接到 Mac 网关（tbcode），请确认 Mac 已开机并在线。",
            status: nil
        )
    }

    static func forcePairFromGateway() async -> Bool {
        await T3AutoPairing.pairFromGateway(force: true)
    }
}
