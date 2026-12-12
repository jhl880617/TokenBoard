import SwiftUI

/// 连接相位的颜色：绿=真的连着，红=连不上，accent=正在连/重连，灰=还没配置。
extension CodeLinkPhase {
    var tint: Color {
        switch self {
        case .connected:
            return ClaudePalette.statusGreen
        case .connecting, .reconnecting:
            return BoardTheme.accent
        case .failed:
            return ClaudePalette.destructive
        case .offline:
            return ClaudePalette.placeholderInk
        }
    }
}

/// 状态点：连着/失败是静态圆点，正在连接/重连是转圈——用户一眼能看出「在动」。
struct CodeLinkDot: View {
    let phase: CodeLinkPhase

    var body: some View {
        if phase.isBusy {
            ProgressView()
                .controlSize(.mini)
                .tint(phase.tint)
                .frame(width: 11, height: 11)
        } else {
            Circle()
                .fill(phase.tint)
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

    var body: some View {
        Text(text)
            .font(BoardFont.sans(12))
            .foregroundStyle(phase.isBusy ? phase.tint : ClaudePalette.secondaryInk)
            .lineLimit(1)
    }

    private var text: String {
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
        case .failed(let message):
            return message
        case .offline:
            if !isConfigured { return "未连接 T3 · 点击配置" }
            return hasCachedSessions ? "离线 · 已展示本地缓存 · 点击重连" : "离线 · 点击检查连接"
        }
    }
}
