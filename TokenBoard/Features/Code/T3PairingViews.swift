import SwiftUI

/// 解析 T3 配对内容：`http://host:3773/pair#token=<CODE>` 二维码，或纯配对码。
enum T3PairingLink {
    static func parse(_ raw: String) -> (address: String?, code: String)? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        guard let components = URLComponents(string: value),
              let host = components.host, !host.isEmpty else {
            return (nil, value)
        }
        var address = "\(components.scheme ?? "http")://\(host)"
        if let port = components.port { address += ":\(port)" }
        let items = (components.fragment ?? "").split(separator: "&")
            + (components.query ?? "").split(separator: "&")
        for item in items {
            let parts = item.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0] == "token" else { continue }
            let code = String(parts[1]).removingPercentEncoding ?? String(parts[1])
            return code.isEmpty ? nil : (address, code)
        }
        return nil
    }
}

/// T3 配对弹窗：Mac 地址 + 一次性配对码，或直接扫 T3 的配对二维码。
struct T3PairingSheet: View {
    let onPaired: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var address = T3Settings.baseURLText
    @State private var code = ""
    @State private var errorMessage: String?
    @State private var isPairing = false
    @State private var showsScanner = false

    private var canSubmit: Bool {
        !isPairing
            && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text("在 Mac 的 T3 里生成一次性配对码，填入 Mac 地址和配对码即可同步会话与审批。")
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineSpacing(3)

                field(title: "Mac 地址", placeholder: "http://192.168.1.10:3773", text: $address)
                field(title: "配对码", placeholder: "一次性配对码", text: $code)

                if let errorMessage {
                    Text(errorMessage)
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(ClaudePalette.destructive)
                }

                HStack(spacing: 10) {
                    Button {
                        ClaudeHaptics.impact()
                        showsScanner = true
                    } label: {
                        Label("扫码", image: "CodeMenuQR")
                            .font(BoardFont.sans(14.5, weight: .medium))
                            .foregroundStyle(ClaudePalette.ink)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(ClaudePalette.border, lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(.plain)

                    Button {
                        submit()
                    } label: {
                        Text(isPairing ? "连接中…" : "连接")
                            .font(BoardFont.sans(14.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(
                                canSubmit ? BoardTheme.accent : ClaudePalette.disabledSendFill,
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSubmit)
                }

                Spacer(minLength: 0)
            }
            .padding(20)
            .background(ClaudePalette.groupedBackground.ignoresSafeArea())
            .appTitledHeader("连接 T3", leadingLabel: "取消配对") { EmptyView() }
            .fullScreenCover(isPresented: $showsScanner) {
                GenericQRScannerSheet(
                    title: "对准 T3 的配对二维码",
                    subtitle: "扫码后自动填入地址与配对码"
                ) { scanned in
                    handleScanned(scanned)
                }
            }
        }
    }

    private func field(title: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(BoardFont.sans(12.5))
                .foregroundStyle(ClaudePalette.secondaryInk)
            TextField(placeholder, text: text)
                .font(BoardFont.mono(14))
                .foregroundStyle(ClaudePalette.ink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .padding(.horizontal, 12)
                .frame(minHeight: 46)
                .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(ClaudePalette.border, lineWidth: 0.5)
                )
        }
    }

    private func handleScanned(_ raw: String) {
        guard let parsed = T3PairingLink.parse(raw) else {
            errorMessage = "无法识别这个二维码，请对准 T3 的配对二维码。"
            return
        }
        if let address = parsed.address { self.address = address }
        code = parsed.code
        submit()
    }

    private func submit() {
        guard canSubmit else { return }
        errorMessage = nil
        isPairing = true
        Task {
            do {
                try await T3Settings.pair(baseURL: address, code: code)
                isPairing = false
                ClaudeHaptics.impact()
                dismiss()
                onPaired()
            } catch {
                isPairing = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// 权限范围的中文说法。
enum T3ScopeLabel {
    static let required = ["orchestration:read", "orchestration:operate"]

    static func text(_ scope: String) -> String {
        switch scope {
        case "orchestration:read": return "读取对话"
        case "orchestration:operate": return "发消息与处理审批"
        case "settings:write": return "修改 T3 设置"
        case "providers:manage": return "管理模型与供应商"
        case "environment:maintain": return "维护运行环境"
        case "preview:operate": return "操作预览页面"
        case "diagnostics:read": return "查看诊断信息"
        case "terminal:read": return "查看终端"
        case "terminal:operate": return "操作终端"
        case "source-control:write": return "操作代码仓库"
        case "filesystem:read": return "读取文件"
        case "filesystem:write": return "写入文件"
        case "relay:read": return "查看中继连接"
        case "relay:write": return "修改中继连接"
        case "access:read": return "查看访问控制"
        case "access:write": return "修改访问控制"
        default: return scope
        }
    }
}

private struct T3RouteDraft: Identifiable {
    let id: String
    let original: String?

    static let new = T3RouteDraft(id: "new", original: nil)
}

/// 添加 / 修改一条线路：先确认这个地址真的是 T3，再存。
struct T3RouteEditorSheet: View {
    let original: String?
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var address: String
    @State private var errorMessage: String?
    @State private var isSaving = false

    init(original: String?, onSaved: @escaping () -> Void) {
        self.original = original
        self.onSaved = onSaved
        _address = State(initialValue: original ?? "")
    }

    private var canSubmit: Bool {
        !isSaving && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text(original == nil
                     ? "填一条能连到 T3 的地址，比如局域网地址或你的隧道域名。"
                     : "改这条线路的地址，会先确认它连得上 T3。")
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineSpacing(3)

                TextField("http://192.168.1.10:3773", text: $address)
                    .font(BoardFont.mono(14))
                    .foregroundStyle(ClaudePalette.ink)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 46)
                    .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(ClaudePalette.border, lineWidth: 0.5)
                    )

                if let errorMessage {
                    Text(errorMessage)
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(ClaudePalette.destructive)
                }

                Button {
                    ClaudeHaptics.impact()
                    save()
                } label: {
                    Text(isSaving ? "正在确认…" : "保存")
                        .font(BoardFont.sans(14.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(
                            canSubmit ? BoardTheme.accent : ClaudePalette.disabledSendFill,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)

                if let original {
                    Button {
                        ClaudeHaptics.impact()
                        T3Settings.removeRoute(original)
                        onSaved()
                        dismiss()
                    } label: {
                        Text("删除这条线路")
                            .font(BoardFont.sans(14.5, weight: .medium))
                            .foregroundStyle(ClaudePalette.destructive)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(ClaudePalette.border, lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                }

                Spacer(minLength: 0)
            }
            .padding(20)
            .background(ClaudePalette.groupedBackground.ignoresSafeArea())
            .navigationTitle(original == nil ? "添加线路" : "编辑线路")
            .navigationBarTitleDisplayMode(.inline)
            .appSheetNavigationInset()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ClaudeToolbarCloseButton(accessibilityLabel: "取消") { dismiss() }
                }
            }
        }
    }

    private func save() {
        guard canSubmit else { return }
        errorMessage = nil
        isSaving = true
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                let normalized = try T3Settings.normalizedURL(raw)
                guard let url = URL(string: normalized) else { throw T3SettingsError.invalidURL }
                let descriptor = try await T3Client.fetchDescriptor(baseURL: url)
                guard descriptor.orchestrationProtocolVersion == T3Client.protocolVersion else {
                    throw T3ClientError.unsupportedProtocol(descriptor.orchestrationProtocolVersion)
                }
                if let original {
                    try T3Settings.replaceRoute(original, with: normalized)
                } else {
                    try T3Settings.addRoute(normalized)
                }
                isSaving = false
                ClaudeHaptics.impact()
                onSaved()
                dismiss()
            } catch let error as T3SettingsError {
                isSaving = false
                errorMessage = error.localizedDescription
            } catch {
                isSaving = false
                errorMessage = "这个地址连不上 T3：\(error.localizedDescription)"
            }
        }
    }
}

/// 「设置 → 连接」里的 T3 主机连接分组：主机状态与权限、连接线路、配对方式。
struct T3ConnectionCard: View {
    let onChanged: () -> Void

    @State private var snapshot: T3ConnectionSnapshot?
    @State private var isReconnecting = false
    @State private var showsPairing = false
    @State private var showsScanner = false
    @State private var showsScopes = false
    @State private var showsRoutes = false
    @State private var draft: T3RouteDraft?
    @State private var errorMessage: String?

    private let rowIconSize: CGFloat = 18

    private var isConfigured: Bool { T3Settings.isConfigured }

    private var routes: [T3RouteState] {
        snapshot?.routes ?? T3Settings.routes.map {
            T3RouteState(route: $0, isActive: false, failure: nil)
        }
    }

    private var isConnected: Bool { snapshot?.isConnected ?? false }

    private var activeRoute: T3RouteState? {
        routes.first(where: \.isActive)
    }

    private var activeRouteURL: String? {
        activeRoute?.route.url ?? snapshot?.activeURL
    }

    private var compactServerVersion: String? {
        let raw = T3Settings.serverVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if let range = raw.range(of: #"-nightly\.\d+\.\d+"#, options: .regularExpression) {
            return "v" + raw.replacingCharacters(in: range, with: "-nightly")
        }
        return raw.hasPrefix("v") ? raw : "v\(raw)"
    }

    private var statusText: String {
        if !isConfigured { return "尚未配对" }
        if isReconnecting { return "连接中" }
        return isConnected ? "已连接" : "未连接"
    }

    private var statusColor: Color {
        if !isConfigured { return ClaudePalette.placeholderInk }
        if isReconnecting { return BoardTheme.accent }
        return isConnected ? ClaudePalette.statusGreen : ClaudePalette.destructive
    }

    private var subtitle: String {
        if !isConfigured { return "扫码或输入 T3 配对码连接你的 Mac" }
        if isReconnecting { return "正在自动检测可用线路…" }
        if isConnected {
            let routeKind = activeRoute?.route.kindText ?? "已连通"
            if let version = compactServerVersion {
                return "\(routeKind) · \(version)"
            }
            return activeRouteURL ?? routeKind
        }
        let reason: String
        if let rawError = snapshot?.lastError {
            let cleaned = T3ClientError.sanitizeText(rawError)
            reason = cleaned.isEmpty ? "T3 未启动或暂无法连接" : cleaned
        } else {
            reason = "T3 未启动或暂无法连接"
        }
        if let version = compactServerVersion {
            return "\(reason) · \(version)"
        }
        return reason
    }

    private var routeSummarySubtitle: String {
        if isConnected, let active = activeRoute {
            return "当前走\(active.route.kindText) · 共 \(routes.count) 条"
        }
        return routes.isEmpty ? "暂无线路 · 点击添加" : "已配置 \(routes.count) 条 · 点击查看与编辑"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 1. 主机状态 + 线路折叠 + 权限 + 重连/断开
            VStack(spacing: 0) {
                header

                if isConfigured {
                    ClaudeDivider(leading: 56, trailing: 20)
                    routesDisclosureRow
                    ClaudeDivider(leading: 56, trailing: 20)
                    scopesRow
                    ClaudeDivider(leading: 56, trailing: 20)
                    actionRow(
                        title: isReconnecting ? "正在重连…" : "重新连接",
                        image: "ClaudeIconRegenerate"
                    ) {
                        reconnect()
                    }
                    .disabled(isReconnecting)
                    ClaudeDivider(leading: 56, trailing: 20)
                    actionRow(title: "断开连接", image: "ClaudeIconClose", isDestructive: true) {
                        T3Settings.clear()
                        snapshot = nil
                        onChanged()
                    }
                }
            }
            .claudeCard()

            if let errorMessage {
                Text(errorMessage)
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.destructive)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
            }

            // 2. T3 配对方式（明确标注对象为 T3，避免与下方 tbcode 配对混淆）
            VStack(spacing: 0) {
                actionRow(
                    title: isConfigured ? "重新扫码配对 T3" : "扫码配对 T3",
                    subtitle: "扫描 Mac 端 T3 Code 里的配对二维码",
                    image: "CodeMenuQR"
                ) { showsScanner = true }
                ClaudeDivider(leading: 56, trailing: 20)
                actionRow(
                    title: "输入 T3 配对码",
                    subtitle: "手动输入一次性配对码",
                    image: "ClaudeIconKeypad"
                ) { showsPairing = true }
            }
            .claudeCard()
            .padding(.top, 12)
        }
        .task {
            reload()
            // 相位一变就刷新，别让「已连接」靠旧快照撑着。
            for await _ in T3CodeBackend.shared.observeLinkPhase() { reload() }
        }
        .sheet(isPresented: $showsPairing) {
            T3PairingSheet {
                reload()
                onChanged()
            }
            .presentationDetents([.medium, .large])
            .presentationCornerRadius(ClaudeRadius.sheet)
            .presentationDragIndicator(.hidden)
            .presentationBackground(ClaudePalette.groupedBackground)
        }
        .sheet(item: $draft) { item in
            T3RouteEditorSheet(original: item.original) {
                reload()
                onChanged()
            }
            .presentationDetents([.medium])
            .presentationCornerRadius(ClaudeRadius.sheet)
            .presentationDragIndicator(.hidden)
            .presentationBackground(ClaudePalette.groupedBackground)
        }
        .fullScreenCover(isPresented: $showsScanner) {
            GenericQRScannerSheet(
                title: "对准 T3 的配对二维码",
                subtitle: "扫码后自动连接"
            ) { scanned in
                pair(scanned: scanned)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            ClaudeGlyph.server.sized(rowIconSize)
                .foregroundStyle(statusColor)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(isConfigured ? (T3Settings.label.isEmpty ? "T3 主机" : T3Settings.label) : "尚未连接 T3")
                    .font(BoardFont.sans(16, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(subtitle)
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 5) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                Text(statusText)
                    .font(BoardFont.sans(12, weight: .medium))
                    .foregroundStyle(statusColor)
            }
            .fixedSize()
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(statusColor.opacity(0.12), in: Capsule())
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var routesDisclosureRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                ClaudeHaptics.impact()
                withAnimation(ClaudeMotion.snappy) { showsRoutes.toggle() }
            } label: {
                HStack(spacing: 12) {
                    ClaudeGlyph.sliders.sized(rowIconSize)
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .frame(width: 24, height: 24)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("连接线路")
                            .font(BoardFont.sans(16, weight: .medium))
                            .foregroundStyle(ClaudePalette.ink)
                        Text(routeSummarySubtitle)
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(isConnected ? ClaudePalette.statusGreen : ClaudePalette.secondaryInk)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 8)
                    ClaudeGlyph.chevron.sized(ClaudeGlyph.Size.inline)
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .rotationEffect(.degrees(showsRoutes ? 90 : 0))
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showsRoutes {
                VStack(spacing: 0) {
                    ForEach(routes) { state in
                        ClaudeDivider(leading: 56, trailing: 20)
                        routeRow(state)
                    }
                    ClaudeDivider(leading: 56, trailing: 20)
                    actionRow(title: "添加线路", image: "ClaudeIconPlus") {
                        draft = .new
                    }
                }
            }
        }
    }

    private func sanitizedFailureText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = T3ClientError.sanitizeText(raw)
        return cleaned.isEmpty ? "无法连接服务" : cleaned
    }

    private func routeRow(_ state: T3RouteState) -> some View {
        let editable = state.route.origin != .paired
        return Button {
            guard editable else { return }
            ClaudeHaptics.impact()
            errorMessage = nil
            draft = T3RouteDraft(id: state.route.url, original: state.route.url)
        } label: {
            HStack(alignment: .top, spacing: 12) {
                (state.route.isLAN ? ClaudeGlyph.wifi : ClaudeGlyph.globe).sized(rowIconSize)
                    .foregroundStyle(state.isActive ? ClaudePalette.statusGreen : ClaudePalette.secondaryInk)
                    .frame(width: 24, height: 24)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 5) {
                    Text(state.route.url)
                        .font(BoardFont.mono(13))
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 6) {
                        chip(state.route.kindText)
                        if state.isActive {
                            chip("当前使用", tint: ClaudePalette.statusGreen)
                        }
                        chip(originText(state.route.origin))
                    }
                    if let failure = sanitizedFailureText(state.failure), !state.isActive {
                        Text(failure)
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.destructive)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 8)
                if editable {
                    ClaudeGlyph.chevron.sized(ClaudeGlyph.Size.inline)
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .padding(.top, 4)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var scopesRow: some View {
        let scopes = T3Settings.scopes
        let missing = T3ScopeLabel.required.filter { !scopes.contains($0) }
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                ClaudeHaptics.impact()
                withAnimation(ClaudeMotion.snappy) { showsScopes.toggle() }
            } label: {
                HStack(spacing: 12) {
                    ClaudeGlyph.lockOpen.sized(rowIconSize)
                        .foregroundStyle(BoardTheme.accent)
                        .frame(width: 24, height: 24)
                    Text("设备权限")
                        .font(BoardFont.sans(16, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                    Spacer(minLength: 8)
                    Text(scopes.isEmpty ? "未记录" : "\(scopes.count) 项")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    ClaudeGlyph.chevron.sized(ClaudeGlyph.Size.inline)
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .rotationEffect(.degrees(showsScopes ? 90 : 0))
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showsScopes {
                VStack(alignment: .leading, spacing: 8) {
                    if scopes.isEmpty {
                        Text("重新配对一次后，这里会列出 T3 给这台手机的权限。")
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    } else {
                        ForEach(scopes, id: \.self) { scope in
                            HStack(spacing: 8) {
                                ClaudeGlyph.check.sized(12)
                                    .foregroundStyle(ClaudePalette.statusGreen)
                                    .frame(width: 14)
                                Text(T3ScopeLabel.text(scope))
                                    .font(BoardFont.sans(13))
                                    .foregroundStyle(ClaudePalette.ink)
                            }
                        }
                        if !missing.isEmpty {
                            Text("缺少「\(missing.map(T3ScopeLabel.text).joined(separator: "、"))」，Code 页会不能用，请重新配对。")
                                .font(BoardFont.sans(12.5))
                                .foregroundStyle(ClaudePalette.destructive)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 56)
                .padding(.trailing, 20)
                .padding(.bottom, 14)
            }
        }
    }

    private func chip(_ text: String, tint: Color = ClaudePalette.secondaryInk) -> some View {
        Text(text)
            .font(BoardFont.sans(11, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.12), in: Capsule())
    }

    private func originText(_ origin: T3Route.Origin) -> String {
        switch origin {
        case .paired: return "配对地址"
        case .discovered: return "自动发现"
        case .manual: return "手动添加"
        }
    }

    private func actionRow(
        title: String,
        subtitle: String? = nil,
        image: String,
        isDestructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        actionRow(title: title, subtitle: subtitle, icon: AnyView(
            Image(image).renderingMode(.template).resizable().scaledToFit()
                .frame(width: rowIconSize, height: rowIconSize)
        ), isDestructive: isDestructive, action: action)
    }

    private func actionRow(
        title: String,
        subtitle: String? = nil,
        icon: AnyView,
        isDestructive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            ClaudeHaptics.impact()
            errorMessage = nil
            action()
        } label: {
            HStack(spacing: 12) {
                icon
                    .foregroundStyle(isDestructive ? ClaudePalette.destructive : BoardTheme.accent)
                    .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(BoardFont.sans(16, weight: .medium))
                        .foregroundStyle(isDestructive ? ClaudePalette.destructive : ClaudePalette.ink)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                }
                Spacer(minLength: 8)
                if subtitle != nil {
                    ClaudeGlyph.chevron.sized(ClaudeGlyph.Size.inline)
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func reload() {
        Task { snapshot = await T3CodeBackend.shared.connectionSnapshot() }
    }

    private func reconnect() {
        guard !isReconnecting else { return }
        isReconnecting = true
        errorMessage = nil
        Task {
            let result = await T3CodeBackend.shared.reconnect()
            snapshot = result
            isReconnecting = false
            onChanged()
        }
    }

    private func pair(scanned: String) {
        guard let parsed = T3PairingLink.parse(scanned) else {
            errorMessage = "无法识别这个二维码，请对准 T3 的配对二维码。"
            return
        }
        let address = parsed.address ?? T3Settings.baseURLText
        guard !address.isEmpty else {
            errorMessage = "二维码里没有 Mac 地址，请先手动填写一次。"
            return
        }
        Task {
            do {
                try await T3Settings.pair(baseURL: address, code: parsed.code)
                ClaudeHaptics.impact()
                reload()
                onChanged()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
