import Foundation

/// 扫码配对 TokenBoard 网关后，顺手用网关现取的配对码连上本机 T3。
@MainActor
enum T3AutoPairing {
    private struct GatewayPayload: Decodable {
        let available: Bool
        let code: String?
        let urls: [String]?
    }

    private static var isRunning = false

    /// 仅在 T3 尚未配对时执行，失败时保持网关连接不受影响。
    static func pairFromGatewayIfNeeded() async -> Bool {
        guard !isRunning, !T3Settings.isConfigured else { return false }
        isRunning = true
        defer { isRunning = false }

        guard let token = try? ConnectionSettings.token() else { return false }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        for candidate in ConnectionSettings.resolvedCandidateURLs() {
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
