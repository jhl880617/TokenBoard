import SwiftUI

/// Code 页面分层连接状态矩阵（综合 iPhone 网络、Mac tbcode 网关可达性、T3 运行态与鉴权状态）。
enum CodeConnectionState: Sendable, Equatable {
    case unconfigured
    case noNetwork
    case connecting
    case reconnecting(attempt: Int)
    case macOffline
    case t3NotInstalled
    case macConnectedT3Stopped(canLaunch: Bool, quarantined: Bool)
    case launchingT3
    case authInvalid(canAutoRepair: Bool, detail: String)
    case connected

    var isConnected: Bool { self == .connected }

    var isBusy: Bool {
        switch self {
        case .connecting, .reconnecting, .launchingT3: return true
        default: return false
        }
    }

    var tint: Color {
        switch self {
        case .connected:
            return ClaudePalette.statusGreen
        case .connecting, .reconnecting, .launchingT3, .macConnectedT3Stopped:
            return BoardTheme.accent
        case .authInvalid, .macOffline:
            return ClaudePalette.destructive
        case .unconfigured, .noNetwork, .t3NotInstalled:
            return ClaudePalette.placeholderInk
        }
    }

    func statusText(hostStatus: CodeHostStatus?, hasCachedSessions: Bool) -> String {
        switch self {
        case .connected:
            if let hostStatus {
                let readyCount = hostStatus.engines.filter(\.ready).count
                return readyCount > 0 ? "\(readyCount) 个引擎就绪" : "主机在线"
            }
            return "已连接"
        case .connecting:
            return "正在连接主机…"
        case .reconnecting(let attempt):
            return attempt <= 1 ? "正在重连…" : "正在重连 · 第 \(attempt) 次"
        case .noNetwork:
            return "当前无网络连接 · 请检查手机网络"
        case .macOffline:
            return hasCachedSessions ? "Mac 离线或未开机 · 展示本地缓存" : "Mac 离线或未开机 · 请检查电脑电源或网络"
        case .t3NotInstalled:
            return "Mac 已连接 · 未检测到 T3 Code"
        case .macConnectedT3Stopped(let canLaunch, _):
            return canLaunch ? "Mac 已连接 · T3 未启动" : "Mac 已连接 · 请在电脑上打开 T3"
        case .launchingT3:
            return "正在启动 Mac 上的 T3…"
        case .authInvalid(let canAutoRepair, _):
            return canAutoRepair ? "T3 凭据已失效 · 可一键重新配对" : "T3 凭据已失效 · 请重新配对"
        case .unconfigured:
            return "未连接 T3 · 点击配置"
        }
    }
}

/// 连接相位的颜色：绿=真的连着，红=连不上，accent=正在连/重连，灰=还没配置或无网。
extension CodeLinkPhase {
    var tint: Color {
        switch self {
        case .connected:
            return ClaudePalette.statusGreen
        case .connecting, .reconnecting:
            return BoardTheme.accent
        case .failed:
            return ClaudePalette.destructive
        case .offline, .noNetwork:
            return ClaudePalette.placeholderInk
        }
    }
}

/// 状态点：连着/失败/未启动是静态圆点，正在连接/重连/启动 T3 是转圈——用户一眼能看出「在动」。
struct CodeLinkDot: View {
    let phase: CodeLinkPhase
    var connectionState: CodeConnectionState? = nil

    private var isBusy: Bool { connectionState?.isBusy ?? phase.isBusy }
    private var tint: Color { connectionState?.tint ?? phase.tint }

    var body: some View {
        if isBusy {
            ProgressView()
                .controlSize(.mini)
                .tint(tint)
                .frame(width: 11, height: 11)
        } else {
            Circle()
                .fill(tint)
                .frame(width: 7.5, height: 7.5)
        }
    }
}

/// 状态文案（设备行与调试预览共用）。
struct CodeLinkStatusText: View {
    let phase: CodeLinkPhase
    let hostStatus: CodeHostStatus?
    let isConfigured: Bool
    let hasCachedSessions: Bool
    var connectionState: CodeConnectionState? = nil

    private var isHighlighted: Bool {
        if let connectionState {
            switch connectionState {
            case .connecting, .reconnecting, .launchingT3, .macConnectedT3Stopped:
                return true
            default:
                return false
            }
        }
        return phase.isBusy
    }

    private var highlightColor: Color {
        connectionState?.tint ?? phase.tint
    }

    var body: some View {
        Text(text)
            .font(BoardFont.sans(12))
            .foregroundStyle(isHighlighted ? highlightColor : ClaudePalette.secondaryInk)
            .lineLimit(1)
    }

    private var text: String {
        if let connectionState {
            return connectionState.statusText(hostStatus: hostStatus, hasCachedSessions: hasCachedSessions)
        }
        switch phase {
        case .connected:
            if let hostStatus {
                let readyCount = hostStatus.engines.filter(\.ready).count
                return readyCount > 0 ? "\(readyCount) 个引擎就绪" : "主机在线"
            }
            return "已连接"
        case .connecting:
            return "正在连接主机…"
        case .reconnecting(let attempt):
            return attempt <= 1 ? "正在重连…" : "正在重连 · 第 \(attempt) 次"
        case .noNetwork:
            return "当前无网络连接 · 请检查手机网络"
        case .failed(let message):
            return message
        case .offline:
            if !isConfigured { return "未连接 T3 · 点击配置" }
            return hasCachedSessions ? "离线 · 已展示本地缓存 · 点击重连" : "离线 · 点击检查连接"
        }
    }
}
