import Foundation

/// 机场 / VPN 订阅的流量信息。
///
/// 数据来源是订阅服务返回的 `subscription-userinfo` 响应头，例如：
/// `upload=22792422585; download=43445060234; total=1387949889624; expire=`
/// `expire` 为空或 0 表示该订阅没有到期时间。
struct VpnTrafficInfo: Codable, Equatable, Sendable {
    /// nil 表示机场没有给出总流量（不限量订阅）。
    var totalBytes: Int64?
    var uploadBytes: Int64
    var downloadBytes: Int64
    var expiresAt: Date?

    /// 超过 10 PiB 的数字一定是异常响应，直接拒绝，避免界面显示离谱数值。
    static let maximumBytes: Int64 = 10 * 1_125_899_906_842_624

    var usedBytes: Int64 { uploadBytes &+ downloadBytes }
    var remainingBytes: Int64? { totalBytes.map { max(0, $0 - usedBytes) } }
    var unlimited: Bool { totalBytes == nil }
    var remainingGB: Double? { remainingBytes.map { Double($0) / Double(1 << 30) } }
    var totalGB: Double? { totalBytes.map { Double($0) / Double(1 << 30) } }
    var usedGB: Double { Double(usedBytes) / Double(1 << 30) }
    var isExpired: Bool {
        guard let expiresAt else { return false }
        return expiresAt <= Date()
    }

    /// 解析 `subscription-userinfo` 的原始值。
    static func parse(userInfo raw: String) throws -> VpnTrafficInfo {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw VpnTrafficError.missingUserInfo }

        var fields: [String: Int64] = [:]
        for part in trimmed.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = pair[1]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            guard !key.isEmpty, !value.isEmpty else { continue }
            guard let number = Int64(value), number >= 0, number <= Self.maximumBytes else {
                throw VpnTrafficError.invalidNumbers
            }
            fields[key] = number
        }

        guard fields["upload"] != nil || fields["download"] != nil || fields["total"] != nil else {
            throw VpnTrafficError.missingUserInfo
        }
        let upload = fields["upload"] ?? 0
        let download = fields["download"] ?? 0
        // total 为 0 视作不限量；已用超过总量时 remainingBytes 会封顶到 0。
        let total = fields["total"].flatMap { $0 > 0 ? $0 : nil }
        return VpnTrafficInfo(totalBytes: total, uploadBytes: upload, downloadBytes: download,
                              expiresAt: parseExpiration(fields["expire"]))
    }

    private static func parseExpiration(_ raw: Int64?) -> Date? {
        guard let raw, raw > 0 else { return nil }
        // 有的面板返回毫秒时间戳。
        let seconds = raw > 10_000_000_000 ? raw / 1000 : raw
        let date = Date(timeIntervalSince1970: TimeInterval(seconds))
        // 明显不合理的到期时间（早于 2001 或晚于 2100）当作没有。
        guard date.timeIntervalSince1970 > 978_307_200, date.timeIntervalSince1970 < 4_102_444_800 else { return nil }
        return date
    }

    static func gigabytes(_ bytes: Int64) -> Double { Double(bytes) / Double(1 << 30) }

    /// 千分位、两位小数；与 Mac 端 `f"{gb:,.2f}"` 的展示保持一致。
    static func format(gb: Double) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        formatter.usesGroupingSeparator = true
        return formatter.string(from: NSNumber(value: gb)) ?? String(format: "%.2f", gb)
    }
}

enum VpnTrafficError: LocalizedError, Equatable, Sendable {
    case invalidURL
    case httpsRequired
    case missingUserInfo
    case invalidNumbers
    case httpStatus(Int)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "订阅链接格式无效，请粘贴以 https:// 开头的完整链接。"
        case .httpsRequired:
            return "订阅链接必须以 https:// 开头。"
        case .missingUserInfo:
            return "订阅没有返回流量信息（缺少 subscription-userinfo 响应头），请确认这是 Clash / 机场订阅链接。"
        case .invalidNumbers:
            return "订阅返回的流量数据无法解析。"
        case .httpStatus(let status) where status == 401 || status == 403:
            return "订阅链接被拒绝（HTTP \(status)），令牌可能已失效。"
        case .httpStatus(404):
            return "订阅链接不存在（HTTP 404），请检查是否粘贴完整。"
        case .httpStatus(let status):
            return "订阅服务器返回 HTTP \(status)。"
        case .network(let detail):
            return "无法连接订阅服务器：\(detail)"
        }
    }

    /// 把 URLError 转成中文说明，避免界面直接抛英文系统文案。
    static func localizedDetail(for error: URLError) -> String {
        switch error.code {
        case .timedOut: return "连接超时"
        case .cannotFindHost, .dnsLookupFailed: return "域名解析失败"
        case .notConnectedToInternet: return "当前没有网络连接"
        case .cannotConnectToHost: return "无法建立连接"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate:
            return "TLS 证书校验失败"
        case .networkConnectionLost: return "网络中断"
        case .appTransportSecurityRequiresSecureConnection: return "服务器要求 HTTPS 连接"
        default: return "网络错误（\(error.code.rawValue)）"
        }
    }
}
