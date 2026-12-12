import SwiftUI

#if DEBUG
/// 图标审计页：把全 App 在用的图标摆在一起，暴露「同语义不同图标 / 尺寸字重杂乱」。
/// 用 `--icon-audit` 启动直达。
struct IconAuditView: View {
    private let cellWidth: CGFloat = 82

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("图标审计")
                    .font(.system(size: 22, weight: .semibold))

                if shows(1) { section("① 已统一：每个语义只留一个图标（灰字＝已停用）") {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Self.conflicts, id: \.0) { semantic, items in
                            HStack(alignment: .center, spacing: 12) {
                                VStack(spacing: 4) {
                                    icon(items[0]).frame(width: 30, height: 30)
                                    label(items[0])
                                }
                                .frame(width: 92)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(semantic).font(.system(size: 12, weight: .semibold))
                                    Text(items.count > 1 ? "已停用：" + items.dropFirst().joined(separator: "  ") : "仅此一个")
                                        .font(.system(size: 9))
                                        .foregroundStyle(ClaudePalette.secondaryInk)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                            }
                        }
                    }
                } }

                if shows(2) {
                    section("ClaudeIcon 自制线性（\(Self.claudeIcons.count)）") {
                        grid(Self.claudeIcons.map { ("ClaudeIcon" + $0, $0) })
                    }
                }

                if shows(3) {
                    section("CodeMenu 菜单图（\(Self.codeMenus.count)）") {
                        grid(Self.codeMenus.map { ("CodeMenu" + $0, $0) })
                    }
                }

                if shows(4) {
                    section("SF Symbols 实际在用（\(Self.sfSymbols.count)）") {
                        grid(Self.sfSymbols.map { ("SF:" + $0, $0) })
                    }
                }

                if shows(5) { section("CodeHarness 品牌（彩色，\(Self.harness.count)）") {
                    LazyVGrid(columns: columns(4), alignment: .leading, spacing: 10) {
                        ForEach(Self.harness, id: \.self) { name in
                            VStack(spacing: 4) {
                                Image("CodeHarness" + name)
                                    .resizable().scaledToFit()
                                    .frame(width: 30, height: 30)
                                label(name)
                            }
                        }
                    }
                } }

                if shows(7) { section("连接状态：绿点 / 转圈 / 红点（设备行实样）") {
                    VStack(alignment: .leading, spacing: 10) {
                        linkRow(.connected, host: Self.onlineHost, note: "已连接")
                        linkRow(.connecting, host: nil, note: "正在连接主机")
                        linkRow(.reconnecting(attempt: 3), host: nil, note: "正在重连（第 3 次，2/3/5/8/13/21/30 秒退避）")
                        linkRow(.failed("connect timeout: 192.168.1.9:8787"), host: nil, note: "连接失败")
                        linkRow(.offline, host: nil, note: "未连接 / 未配置")
                    }
                } }

                if shows(8) { section("路径链接：裸路径 / 相对路径 / 行内代码里的路径都变可点（点开看 Mac 上的文件）") {
                    ClaudeMarkdownView(text: """
                    单张原图都在 /tmp/shots2/ 里，例如 /tmp/shots2/live-12s.png 与 /tmp/shots2/proof-status.png。
                    相对路径 TokenBoard/Features/Code/CodeSessionView.swift:54 按会话项目根解析。
                    行内代码 `TokenBoard/App/App.swift:12` 也能点；`curl /tmp/x.png` 这种命令不处理。
                    已有链接 [T3](https://t3.chat) 与省略路径 …/foo/bar.swift 不会被改写。
                    """, fileRoot: "/Users/tao-xu/Documents/T3 Code/TokenBoard")
                } }

                if shows(6) { section("现状：尺寸 / 字重 / 线宽都不统一") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Glyph .sized(): 已收敛到 11 / 13 / 15 / 17 / 20 / 25 六档")
                        Text("墨色: iconInk = composeInk = moreInk（原来是三个近黑）")
                        Text("SF .font(size:): 12 13 14 15 16 17 18 19 20 31 32 42 46（多为文字旁的小图标）")
                        Text("来源: ClaudeIcon PNG / CodeMenu PNG / CodeHarness PNG / SF Symbols 四套并存")
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                } }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .background(BoardTheme.background)
    }

    private static let onlineHost = CodeHostStatus(
        ok: true,
        deviceName: "Mac mini M4",
        lanIp: "192.168.1.9",
        tailscale: nil,
        engines: [
            CodeEngineStatus(engine: "pi", label: "pi", installed: true, ready: true, version: "1.2.0", binaryPath: nil, note: ""),
            CodeEngineStatus(engine: "claude", label: "Claude Code", installed: true, ready: true, version: "2.0.1", binaryPath: nil, note: ""),
            CodeEngineStatus(engine: "codex", label: "Codex", installed: true, ready: false, version: nil, binaryPath: nil, note: "未登录")
        ],
        runningSessions: 0,
        pendingApprovals: 0
    )

    private func linkRow(_ phase: CodeLinkPhase, host: CodeHostStatus?, note: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 18, weight: .regular))
                        .foregroundStyle(ClaudePalette.mutedInk)
                        .frame(width: 24, height: 24)
                    CodeLinkDot(phase: phase)
                        .offset(x: 2, y: 1)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(host?.deviceName ?? "Mac mini").font(.system(size: 17))
                    CodeLinkStatusText(
                        phase: phase,
                        hostStatus: host,
                        isConfigured: phase != .offline,
                        hasCachedSessions: true
                    )
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .frame(height: 54)
            .background(RoundedRectangle(cornerRadius: 16).fill(ClaudePalette.surface))
            Text(note).font(.system(size: 10)).foregroundStyle(ClaudePalette.secondaryInk)
        }
    }

    /// `AUDIT_SECTION=1..7` 只渲染某一区，便于逐段截图做对比图。
    private func shows(_ index: Int) -> Bool {
        let raw = ProcessInfo.processInfo.environment["AUDIT_SECTION"] ?? "0"
        let value = Int(raw) ?? 0
        return value == 0 || value == index
    }

    private func columns(_ n: Int) -> [GridItem] {
        Array(repeating: GridItem(.fixed(cellWidth), spacing: 8), count: n)
    }

    private func section<C: View>(_ title: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 13, weight: .semibold))
            content()
        }
    }

    private func grid(_ items: [(String, String)]) -> some View {
        LazyVGrid(columns: columns(4), alignment: .leading, spacing: 10) {
            ForEach(items, id: \.1) { asset, name in cell(asset, title: name) }
        }
    }

    private func cell(_ asset: String, title: String? = nil) -> some View {
        VStack(spacing: 4) {
            icon(asset)
                .frame(width: 30, height: 30)
            label(title ?? asset)
        }
        .frame(width: cellWidth)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 7.5))
            .foregroundStyle(ClaudePalette.secondaryInk)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(width: cellWidth)
    }

    @ViewBuilder
    private func icon(_ name: String) -> some View {
        if name.hasPrefix("SF:") {
            Image(systemName: String(name.dropFirst(3)))
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(ClaudePalette.ink)
        } else {
            Image(name)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .foregroundStyle(ClaudePalette.ink)
        }
    }

    static let conflicts: [(String, [String])] = [
        ("关闭", ["ClaudeIconClose", "SF:xmark", "SF:xmark.circle", "SF:xmark.circle.fill"]),
        ("勾 / 完成", ["ClaudeIconCheck", "SF:checkmark", "SF:checkmark.circle", "SF:checkmark.circle.fill"]),
        ("代码 / 文件", ["ClaudeIconCode", "ClaudeIconCodeBlock", "SF:doc.text", "SF:doc.text.magnifyingglass"]),
        ("终端", ["ClaudeIconTerminal", "SF:terminal"]),
        ("链接", ["ClaudeIconLink", "CodeMenuLink", "SF:link"]),
        ("二维码", ["CodeMenuQR", "SF:qrcode.viewfinder"]),
        ("文件夹", ["ClaudeIconFolder", "CodeMenuFolder"]),
        ("历史", ["ClaudeIconHistory"]),
        ("剪贴板", ["ClaudeIconClipboard", "SF:doc.on.clipboard"]),
        ("刷新", ["ClaudeIconRegenerate", "CodeMenuRefresh", "SF:arrow.clockwise"]),
        ("删除", ["ClaudeIconTrash"]),
        ("停止 / 中断", ["CodeMenuStop", "SF:xmark.circle.fill"]),
        ("上移", ["ClaudeIconUp", "CodeMenuUp", "SF:chevron.up"]),
        ("下移", ["ClaudeIconDown", "CodeMenuDown", "SF:chevron.down"]),
        ("相机", ["CodeMenuCamera"]),
        ("照片", ["CodeMenuPhoto", "SF:photo"]),
        ("加号", ["ClaudeIconPlus", "SF:plus", "SF:plus.circle", "SF:plus.circle.fill"]),
        ("更多 / 菜单", ["ClaudeIconMore", "ClaudeIconMenu", "SF:ellipsis"]),
        ("警告", ["ClaudeIconWarning", "SF:exclamationmark.triangle", "SF:exclamationmark.triangle.fill"])
    ]

    static let claudeIcons: [String] = [
        "Archive", "Artifacts", "Back", "Bill", "Chat", "Chats", "Check", "Chevron", "Circle",
        "Clipboard", "Close", "Code", "CodeBlock", "Compose", "Connectors", "Copy", "Down", "File",
        "Filter", "Folder", "Forward", "Globe", "Haptics", "History", "Incognito", "IncognitoHero",
        "Info", "Link", "Logout", "Menu", "MenuArchive", "MenuPin", "MessageForward", "MessageSelection",
        "More", "Note", "Notifications", "Palette", "Pin", "PinFilled", "PinOutline", "PinSlash", "Plus",
        "Privacy", "Profile", "Projects", "Regenerate", "Rename", "Search", "SelectedCircle",
        "SelectSession", "Shapes", "Share", "Sliders", "Slides", "Sort", "Steer", "Terminal", "Trash",
        "Up", "User", "Users", "Voice", "Warning"
    ]

    static let codeMenus: [String] = [
        "Bell", "Camera", "Down", "Folder", "Fork", "Link", "Merge", "Photo", "QR", "Queue",
        "Refresh", "Shield", "Sliders", "Steer", "Stop", "Up"
    ]

    static let harness: [String] = [
        "ACP", "Antigravity", "Claude", "Codex", "Cursor", "Fx", "Grok", "Kiro", "Muse", "OpenCode", "Pi"
    ]

    static let sfSymbols: [String] = [
        "arrow.clockwise", "arrow.triangle.2.circlepath", "arrow.triangle.branch", "calendar",
        "chart.bar.xaxis", "checkmark", "checkmark.circle", "checkmark.circle.fill", "checkmark.seal.fill",
        "chevron.down", "chevron.left", "chevron.right", "chevron.up", "chevron.up.chevron.down",
        "creditcard", "doc.on.clipboard", "doc.text", "exclamationmark.circle.fill",
        "exclamationmark.triangle", "exclamationmark.triangle.fill", "hand.raised", "internaldrive",
        "laptopcomputer", "link", "lock.open", "number", "paperclip", "photo",
        "photo.badge.exclamationmark", "plus", "plus.circle", "plus.circle.fill", "qrcode.viewfinder",
        "questionmark.bubble", "server.rack", "square.dashed", "square.grid.2x2", "terminal",
        "wifi.exclamationmark", "xmark", "xmark.circle", "xmark.circle.fill"
    ]
}
#endif
