import ImageIO
import PhotosUI
import SwiftUI
import UIKit

/// 首次启动门禁：必须先扫码连上 tbcode，再完成 Chat 的模型与个人资料设置。
struct TokenBoardOnboardingView: View {
    @Bindable var store: ClaudeChatStore
    @Bindable var codeStore: CodeStore
    let dashboardStore: DashboardStore
    let onGatewayConfigured: () -> Void
    var onT3OnlyPaired: (() -> Void)? = nil
    let onFinished: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var step: Step = .connect
    @State private var showsQRScanner = false
    @State private var showsLinkPairing = false
    @State private var showsT3Pairing = false
    @State private var commandCopied = false
    @State private var didPrepare = false
    @State private var gatewayState = ServiceState.waiting
    @State private var usageState = ServiceState.waiting
    @State private var chatState = ServiceState.waiting
    @State private var t3State = ServiceState.waiting

    @State private var catalogLoading = true
    @State private var catalogError: String?
    @State private var catalog: [ClaudeGatewayModel] = []
    @State private var selectedProvider = ""
    @State private var selectedModel = ChatGatewayModelSettings.model
    @State private var name = ""
    @State private var avatar: Data?
    @State private var selectedAvatarPresetID: String?
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var loadingPhoto = false
    @State private var saving = false
    @State private var setupError: String?
    @FocusState private var nameFocused: Bool

    private enum Step {
        case connect
        case preparing
        case chat
    }

    private enum ServiceState {
        case waiting
        case running
        case done
        case warning
    }

    private var providerNames: [String] {
        Array(Set(catalog.map(\.provider))).sorted()
    }

    private var visibleModels: [ClaudeGatewayModel] {
        catalog.filter { $0.provider == selectedProvider }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canEnter: Bool {
        !trimmedName.isEmpty && !saving && !loadingPhoto
    }

    private var profilePreview: ClaudePersonalProfile {
        ClaudePersonalProfile(fullName: trimmedName, nickname: trimmedName, instructions: "", avatar: avatar)
    }

    var body: some View {
        Group {
            switch step {
            case .connect:
                connectStep
            case .preparing:
                preparingStep
            case .chat:
                chatSetupStep
            }
        }
        .background(ClaudePalette.canvas.ignoresSafeArea())
        .fullScreenCover(isPresented: $showsQRScanner) {
            CodeQRScannerSheet(
                onPaired: { _ in handleGatewayPaired() },
                onSwitchToLink: { showsLinkPairing = true }
            )
        }
        .sheet(isPresented: $showsLinkPairing) {
            CodeLinkPairingSheet { _ in handleGatewayPaired() }
                .environment(\.colorScheme, colorScheme)
                .presentationDetents([.medium, .large])
                .presentationCornerRadius(ClaudeRadius.sheet)
                .presentationDragIndicator(.hidden)
                .presentationBackground(ClaudePalette.canvas)
        }
        .sheet(isPresented: $showsT3Pairing) {
            T3PairingSheet {
                onT3OnlyPaired?()
            }
            .environment(\.colorScheme, colorScheme)
            .presentationDetents([.medium, .large])
            .presentationCornerRadius(ClaudeRadius.sheet)
            .presentationDragIndicator(.hidden)
            .presentationBackground(ClaudePalette.canvas)
        }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--debug-auto-pair") {
                try? ConnectionSettings.importProvisionIfPresent()
            }
            #endif
            if ConnectionSettings.configured {
                onGatewayConfigured()
                await prepare()
            } else if T3Settings.isConfigured {
                onT3OnlyPaired?()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .tokenboardGatewayPairingCompleted)) { _ in
            guard step == .connect, ConnectionSettings.configured else { return }
            onGatewayConfigured()
            Task { await prepare() }
        }
        .task(id: selectedPhoto) {
            guard let item = selectedPhoto else { return }
            loadingPhoto = true
            defer {
                if selectedPhoto == item {
                    loadingPhoto = false
                    selectedPhoto = nil
                }
            }
            do {
                guard let data = try await item.loadTransferable(type: Data.self),
                      let image = await Self.thumbnail(data) else {
                    if !Task.isCancelled { setupError = "这张照片无法读取，请换一张。" }
                    return
                }
                if !Task.isCancelled {
                    avatar = image
                    selectedAvatarPresetID = nil
                }
            } catch {
                if !Task.isCancelled { setupError = "无法读取照片。\(error.localizedDescription)" }
            }
        }
    }

    // MARK: - Step 1 · Connect

    private var connectStep: some View {
        GeometryReader { geo in
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    brandBar
                        .padding(.top, 12)

                    Spacer(minLength: 26)

                    VStack(spacing: 14) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 22, style: .continuous)
                                .fill(BoardTheme.accent.opacity(0.12))
                                .frame(width: 68, height: 68)
                            ClaudeGlyph.code.sized(25)
                                .foregroundStyle(BoardTheme.accent)
                        }
                        .accessibilityHidden(true)

                        Text("一次连接，全部打开")
                            .font(BoardFont.sans(24, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)

                        Text("在 Mac 的「终端」运行一条命令，\n用 TokenBoard 扫一下终端里的二维码。")
                            .font(BoardFont.sans(14.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .multilineTextAlignment(.center)
                            .lineSpacing(3.5)
                            .padding(.horizontal, 8)
                    }

                    VStack(alignment: .leading, spacing: 14) {
                        stepRow(
                            number: 1,
                            title: "在 Mac 打开「终端」",
                            detail: "输入下面这行命令，终端会显示配对二维码"
                        )
                        commandPill
                        stepRow(
                            number: 2,
                            title: "用 TokenBoard 扫描二维码",
                            detail: "用量、Chat 与 Code 一次性连上，不用再单独配对 T3"
                        )
                    }
                    .padding(18)
                    .frame(maxWidth: 320)
                    .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(ClaudePalette.border, lineWidth: 0.6)
                    )
                    .padding(.top, 26)

                    CodePairingActions(
                        scanTitle: "扫码连接 Mac",
                        linkTitle: "粘贴链接配对",
                        onScan: { showsQRScanner = true },
                        onPaste: { showsLinkPairing = true }
                    )
                    .frame(maxWidth: 300)
                    .padding(.top, 24)

                    Button {
                        ClaudeHaptics.impact()
                        showsT3Pairing = true
                    } label: {
                        Text("仅连接 T3（无需 tbcode）")
                            .font(BoardFont.sans(14, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .frame(maxWidth: 300, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.claudePress)
                    .padding(.top, 6)

                    Text("配对 Mac 可同时开启用量、Chat 与 Code；仅连 T3 也可独立使用 Code 与原生用量。")
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                        .padding(.top, 18)

                    Spacer(minLength: 32)
                }
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
                .padding(.horizontal, 24)
            }
        }
    }

    private var brandBar: some View {
        HStack(spacing: 10) {
            Image("BrandTokenBoard")
                .resizable()
                .scaledToFit()
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            Text("TokenBoard")
                .font(BoardFont.sans(17, weight: .semibold))
                .foregroundStyle(ClaudePalette.ink)
            Spacer()
            Text("首次设置")
                .font(BoardFont.sans(12.5, weight: .medium))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(ClaudePalette.composerPlusFill, in: Capsule())
        }
    }

    private func stepRow(number: Int, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(BoardFont.sans(12.5, weight: .semibold))
                .foregroundStyle(BoardTheme.accent)
                .frame(width: 24, height: 24)
                .background(BoardTheme.accent.opacity(0.12), in: Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(BoardFont.sans(14.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                Text(detail)
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineSpacing(2)
            }
            Spacer(minLength: 0)
        }
    }

    private var commandPill: some View {
        Button {
            UIPasteboard.general.string = "tbcode link"
            ClaudeHaptics.impact()
            commandCopied = true
            Task {
                try? await Task.sleep(for: .seconds(1.6))
                commandCopied = false
            }
        } label: {
            HStack(spacing: 9) {
                ClaudeGlyph.terminal.sized(13)
                Text("tbcode link")
                    .font(.system(size: 14, weight: .medium, design: .monospaced))
                Spacer(minLength: 0)
                Text(commandCopied ? "已复制" : "复制")
                    .font(BoardFont.sans(12.5, weight: .medium))
                    .foregroundStyle(commandCopied ? ClaudePalette.statusGreen : ClaudePalette.secondaryInk)
            }
            .foregroundStyle(ClaudePalette.ink)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(ClaudePalette.composerPlusFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.claudePress)
    }

    // MARK: - Step 2 · Prepare services

    private var preparingStep: some View {
        VStack(spacing: 0) {
            brandBar
                .padding(.top, 12)

            Spacer()

            VStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(BoardTheme.accent.opacity(0.12))
                        .frame(width: 64, height: 64)
                    ProgressView()
                        .controlSize(.regular)
                        .tint(BoardTheme.accent)
                }
                Text("正在打通所有服务")
                    .font(BoardFont.sans(22, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                Text("正在连接 Mac 与 T3，通常几秒钟。")
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }

            VStack(spacing: 0) {
                serviceRow(title: "TokenBoard 网关", detail: "地址与访问令牌", state: gatewayState)
                ClaudeDivider(leading: 20, trailing: 20)
                serviceRow(title: "用量", detail: "额度、余额与订阅", state: usageState)
                ClaudeDivider(leading: 20, trailing: 20)
                serviceRow(title: "Chat", detail: "Mac 上的对话模型", state: chatState)
                ClaudeDivider(leading: 20, trailing: 20)
                serviceRow(title: "Code", detail: "T3 会话与项目", state: t3State)
            }
            .claudeCard()
            .padding(.top, 30)

            Spacer()
        }
        .padding(.horizontal, 24)
    }

    private func serviceRow(title: String, detail: String, state: ServiceState) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(BoardFont.sans(15.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                Text(detail)
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            Spacer(minLength: 8)
            serviceStateView(state)
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 58)
    }

    @ViewBuilder
    private func serviceStateView(_ state: ServiceState) -> some View {
        switch state {
        case .waiting:
            Circle()
                .strokeBorder(ClaudePalette.border, lineWidth: 1.4)
                .frame(width: 18, height: 18)
        case .running:
            ProgressView().controlSize(.small)
        case .done:
            ClaudeGlyph.seal.sized(18)
                .font(.system(size: 19))
                .foregroundStyle(ClaudePalette.statusGreen)
        case .warning:
            ClaudeGlyph.warning.sized(18)
                .font(.system(size: 17))
                .foregroundStyle(ClaudePalette.claudeCoral)
        }
    }

    // MARK: - Step 3 · Chat setup

    private var chatSetupStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                brandBar
                    .padding(.top, 8)

                Label { Text("网关已连接") } icon: { ClaudeGlyph.seal.sized(15) }
                    .font(BoardFont.sans(12.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.statusGreen)
                    .padding(.top, 28)

                Text("把你的 Chat 准备好")
                    .font(BoardFont.sans(28, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                    .padding(.top, 8)
                Text("选好提供方与模型，写个称呼和头像，就可以开始使用。")
                    .font(BoardFont.sans(14))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineSpacing(3)
                    .padding(.top, 8)

                sectionHeader("提供方")
                providerSection

                sectionHeader("模型")
                modelSection

                sectionHeader("称呼")
                nameSection

                sectionHeader("头像")
                avatarSection

                if let setupError {
                    Text(setupError)
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(ClaudePalette.destructive)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 16)
                }

                Button {
                    Task { await enter(skipProfile: false) }
                } label: {
                    HStack(spacing: 8) {
                        if saving {
                            ProgressView().controlSize(.small).tint(.white)
                        }
                        Text(saving ? "正在保存…" : "进入 TokenBoard")
                            .font(BoardFont.sans(16, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(canEnter ? BoardTheme.accent : ClaudePalette.disabledSendFill, in: Capsule())
                }
                .buttonStyle(.claudePress)
                .disabled(!canEnter)
                .padding(.top, 26)

                Button {
                    Task { await enter(skipProfile: true) }
                } label: {
                    Text("暂时跳过，稍后在设置里补充")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.claudePress)
                .disabled(saving)
                .padding(.top, 6)

                Text("模型选择保存在本机，个人资料保存在你的 Mac 上。")
                    .font(BoardFont.sans(11.5))
                    .foregroundStyle(ClaudePalette.tertiaryInk)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .padding(.top, 2)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 36)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(BoardFont.sans(13.5, weight: .medium))
            .foregroundStyle(ClaudePalette.secondaryInk)
            .padding(.top, 24)
            .padding(.bottom, 9)
            .padding(.leading, 4)
    }

    @ViewBuilder
    private var providerSection: some View {
        if catalogLoading {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在读取 Mac 上的模型…")
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            .frame(maxWidth: .infinity, minHeight: 64)
            .claudeCard()
        } else if providerNames.isEmpty {
            HStack(spacing: 14) {
                providerBadge(title: providerTitle(fallbackProvider), selected: true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(providerTitle(fallbackProvider))
                        .font(BoardFont.sans(15.5, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                    Text(fallbackModel.isEmpty ? "使用 Mac 当前配置的默认模型" : fallbackModel)
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                ClaudeGlyph.seal.sized(18)
                    .foregroundStyle(BoardTheme.accent)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 72)
            .claudeCard()
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(providerNames, id: \.self) { provider in
                        Button {
                            ClaudeHaptics.impact()
                            selectedProvider = provider
                            if let first = catalog.first(where: { $0.provider == provider }) {
                                selectedModel = first.id
                            }
                        } label: {
                            HStack(spacing: 11) {
                                providerBadge(title: providerTitle(provider), selected: provider == selectedProvider)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(providerTitle(provider))
                                        .font(BoardFont.sans(14.5, weight: .medium))
                                        .foregroundStyle(ClaudePalette.ink)
                                        .lineLimit(1)
                                    Text("\(catalog.filter { $0.provider == provider }.count) 个模型")
                                        .font(BoardFont.sans(11.5))
                                        .foregroundStyle(ClaudePalette.secondaryInk)
                                }
                                Spacer(minLength: 8)
                            }
                            .padding(.horizontal, 14)
                            .frame(width: 180, height: 62)
                            .background(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .fill(ClaudePalette.surface)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .strokeBorder(
                                        provider == selectedProvider ? BoardTheme.accent : ClaudePalette.border,
                                        lineWidth: provider == selectedProvider ? 1.4 : 0.6
                                    )
                            )
                        }
                        .buttonStyle(.claudePress)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func providerBadge(title: String, selected: Bool) -> some View {
        Text(String(title.prefix(1)).uppercased())
            .font(BoardFont.sans(16, weight: .semibold))
            .foregroundStyle(selected ? .white : ClaudePalette.secondaryInk)
            .frame(width: 38, height: 38)
            .background(
                selected ? BoardTheme.accent : ClaudePalette.composerPlusFill,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
    }

    private var fallbackProvider: String {
        let raw = fallbackModel
        guard let slash = raw.firstIndex(of: "/") else { return "Mac" }
        return String(raw[..<slash])
    }

    private var fallbackModel: String {
        let saved = ChatGatewayModelSettings.model
        if !saved.isEmpty { return saved }
        return store.healthStatus?.model ?? ""
    }

    @ViewBuilder
    private var modelSection: some View {
        if catalogLoading {
            HStack {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            }
            .frame(minHeight: 72)
            .claudeCard()
        } else if visibleModels.isEmpty {
            Button {
                ClaudeHaptics.impact()
                selectedModel = fallbackModel
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(fallbackModel.isEmpty ? "Mac 默认模型" : fallbackModel)
                            .font(BoardFont.sans(15))
                            .foregroundStyle(ClaudePalette.ink)
                            .lineLimit(1)
                        Text(fallbackModel.isEmpty ? "由 Mac 自动选择" : "当前配置")
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    Spacer(minLength: 8)
                    if selectedModel == fallbackModel || selectedModel.isEmpty {
                        ClaudeGlyph.check.sized(13)
                            .foregroundStyle(BoardTheme.accent)
                    }
                }
                .padding(.horizontal, 20)
                .frame(minHeight: 62)
                .contentShape(Rectangle())
            }
            .buttonStyle(.claudePress)
            .claudeCard()
        } else {
            VStack(spacing: 0) {
                ForEach(Array(visibleModels.enumerated()), id: \.element.id) { index, model in
                    Button {
                        ClaudeHaptics.impact()
                        selectedModel = model.id
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(model.model)
                                    .font(BoardFont.sans(15))
                                    .foregroundStyle(ClaudePalette.ink)
                                    .lineLimit(1)
                                if let context = contextLabel(model.contextWindow) {
                                    Text(context)
                                        .font(BoardFont.sans(12))
                                        .foregroundStyle(ClaudePalette.secondaryInk)
                                }
                            }
                            Spacer(minLength: 8)
                            if selectedModel == model.id {
                                ClaudeGlyph.check.sized(13)
                                    .foregroundStyle(BoardTheme.accent)
                            }
                        }
                        .padding(.horizontal, 20)
                        .frame(minHeight: 58)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.claudePress)
                    if index + 1 < visibleModels.count {
                        ClaudeDivider(leading: 20, trailing: 20)
                    }
                }
            }
            .claudeCard()
        }

        if let catalogError {
            Text(catalogError)
                .font(BoardFont.sans(12))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .padding(.horizontal, 4)
                .padding(.top, 8)
        }
    }

    private func contextLabel(_ value: Int?) -> String? {
        guard let value, value > 0 else { return nil }
        if value >= 1_000_000 {
            let millions = Double(value) / 1_000_000
            return millions == millions.rounded()
                ? "\(Int(millions))M 上下文"
                : String(format: "%.1fM 上下文", millions)
        }
        if value >= 1_000 { return "\(value / 1_000)K 上下文" }
        return "\(value) 上下文"
    }

    private var nameSection: some View {
        HStack(spacing: 12) {
            Text("称呼")
                .font(BoardFont.sans(15.5))
                .foregroundStyle(ClaudePalette.ink)
                .frame(width: 52, alignment: .leading)
            TextField("比如：小许", text: $name)
                .font(BoardFont.sans(15.5))
                .foregroundStyle(ClaudePalette.ink)
                .textContentType(.nickname)
                .focused($nameFocused)
                .submitLabel(.done)
                .onSubmit { nameFocused = false }
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 56)
        .claudeCard()
    }

    private var avatarSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                ClaudeProfileAvatar(size: 72, profile: profilePreview)
                VStack(alignment: .leading, spacing: 4) {
                    Text(trimmedName.isEmpty ? "你的头像" : trimmedName)
                        .font(BoardFont.sans(16, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                    Text("选一个头像，或从照片库上传。")
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
                Spacer(minLength: 0)
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                ForEach(Self.avatarPresets) { preset in
                    Button {
                        ClaudeHaptics.impact()
                        avatar = Self.renderAvatar(preset)
                        selectedAvatarPresetID = preset.id
                    } label: {
                        ZStack {
                            Circle()
                                .fill(
                                    LinearGradient(
                                        colors: [Color(uiColor: preset.top), Color(uiColor: preset.bottom)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                                .frame(width: 60, height: 60)
                            Text(preset.emoji)
                                .font(.system(size: 31))
                            if selectedAvatarPresetID == preset.id {
                                Circle()
                                    .strokeBorder(BoardTheme.accent, lineWidth: 3)
                                    .frame(width: 66, height: 66)
                            }
                        }
                        .frame(width: 70, height: 70)
                    }
                    .buttonStyle(.claudePress)
                    .accessibilityLabel("选择头像 \(preset.emoji)")
                }

                PhotosPicker(selection: $selectedPhoto, matching: .images, photoLibrary: .shared()) {
                    ZStack {
                        Circle()
                            .fill(ClaudePalette.surface)
                            .frame(width: 60, height: 60)
                            .overlay(Circle().strokeBorder(ClaudePalette.border, lineWidth: 0.8))
                        if loadingPhoto {
                            ProgressView().controlSize(.small)
                        } else {
                            Image("CodeMenuPhoto")
                                .renderingMode(.template)
                                .resizable().scaledToFit()
                                .frame(width: 21, height: 21)
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                    }
                    .frame(width: 70, height: 70)
                }
                .buttonStyle(.claudePress)
                .accessibilityLabel("从照片库选择头像")
            }
        }
        .padding(18)
        .claudeCard()
    }

    // MARK: - Actions

    private func handleGatewayPaired() {
        guard ConnectionSettings.configured else { return }
        ClaudeHaptics.impact()
        onGatewayConfigured()
        Task { await prepare() }
    }

    private func prepare() async {
        guard !didPrepare else { return }
        guard ConnectionSettings.configured else { return }
        didPrepare = true
        withAnimation(ClaudeMotion.snappy) {
            step = .preparing
        }
        gatewayState = .done
        usageState = .running
        chatState = .running
        t3State = .running
        onGatewayConfigured()

        await ConnectionRouter.shared.invalidate()

        async let t3Pairing = T3AutoPairing.pairFromGatewayIfNeeded()
        async let usageRefresh: Void = dashboardStore.refresh()
        async let chatConnect: Void = connectChat()

        var t3ok = await t3Pairing
        _ = await (usageRefresh, chatConnect)

        if !t3ok, !codeStore.isConfigured {
            t3ok = await T3AutoPairing.pairFromGatewayIfNeeded()
        }
        codeStore.notifyConfigurationChanged()

        t3State = codeStore.isConfigured ? .done : .warning
        usageState = dashboardStore.hasRemoteSnapshot ? .done : .warning
        chatState = store.healthStatus?.ok == true ? .done : .warning

        await loadChatSetup()
        try? await Task.sleep(for: .milliseconds(480))
        withAnimation(ClaudeMotion.snappy) {
            step = .chat
        }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--debug-onboarding-autoenter") {
            try? await Task.sleep(for: .milliseconds(800))
            await enter(skipProfile: false)
        }
        #endif
    }

    private func connectChat() async {
        DirectChatSettings.channelMode = .gateway
        await store.reloadChannelConfiguration(dashboardStore: dashboardStore)
    }

    private func loadChatSetup() async {
        if name.isEmpty {
            try? await store.loadProfile()
            let profile = store.personalProfile
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                name = profile.nickname.isEmpty ? profile.fullName : profile.nickname
            }
            if avatar == nil {
                avatar = profile.avatar
            }
        }
        await loadModels()
    }

    private func loadModels() async {
        catalogLoading = true
        catalogError = nil
        defer { catalogLoading = false }
        do {
            let result = try await ClaudeChatClient.gatewayModels()
            catalog = result.models
            applyDefaultSelection(preferred: ChatGatewayModelSettings.model, current: result.current ?? store.healthStatus?.model)
        } catch {
            catalog = []
            catalogError = "暂时读不到模型清单，将使用 Mac 当前默认模型。"
            applyFallbackSelection()
        }
    }

    private func applyDefaultSelection(preferred: String?, current: String?) {
        for candidate in [preferred, current].compactMap({ $0 }) where !candidate.isEmpty {
            if let match = catalog.first(where: { $0.id == candidate }) {
                selectedProvider = match.provider
                selectedModel = match.id
                return
            }
        }
        if let first = catalog.first {
            selectedProvider = first.provider
            selectedModel = first.id
        } else {
            applyFallbackSelection()
        }
    }

    private func applyFallbackSelection() {
        let raw = ChatGatewayModelSettings.model.isEmpty
            ? (store.healthStatus?.model ?? "")
            : ChatGatewayModelSettings.model
        selectedModel = raw
        if let slash = raw.firstIndex(of: "/") {
            selectedProvider = String(raw[..<slash])
        } else {
            selectedProvider = ""
        }
    }

    private func providerTitle(_ raw: String) -> String {
        guard !raw.isEmpty else { return "Mac" }
        switch raw.lowercased() {
        case "workbuddy": return "WorkBuddy"
        case "openai": return "OpenAI"
        case "anthropic": return "Anthropic"
        case "google", "gemini": return "Google Gemini"
        case "deepseek": return "DeepSeek"
        case "openrouter": return "OpenRouter"
        default:
            return raw.prefix(1).uppercased() + raw.dropFirst()
        }
    }

    private func enter(skipProfile: Bool) async {
        guard !saving else { return }
        guard skipProfile || canEnter else { return }
        saving = true
        setupError = nil

        DirectChatSettings.channelMode = .gateway
        ChatGatewayModelSettings.model = selectedModel

        if !skipProfile {
            if !store.hasLoadedProfile {
                try? await store.loadProfile()
            }
            var profile = store.personalProfile
            profile.fullName = trimmedName
            profile.nickname = trimmedName
            profile.avatar = avatar
            do {
                try await store.saveProfile(profile)
            } catch {
                setupError = "资料保存失败：\(error.localizedDescription)。你可以重试，或暂时跳过。"
                saving = false
                return
            }
        }

        saving = false
        onFinished()
    }

    private static func thumbnail(_ data: Data) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 512
                  ] as CFDictionary) else { return nil }
            let photo = UIImage(cgImage: image)
            for quality in [0.85, 0.60, 0.35] {
                if let jpeg = photo.jpegData(compressionQuality: quality), jpeg.count <= 256 * 1024 {
                    return jpeg
                }
            }
            return nil
        }.value
    }

    private struct AvatarPreset: Identifiable {
        let id: String
        let emoji: String
        let top: UIColor
        let bottom: UIColor
    }

    private static let avatarPresets: [AvatarPreset] = [
        AvatarPreset(id: "fox", emoji: "🦊",
                     top: UIColor(red: 1.0, green: 0.72, blue: 0.52, alpha: 1),
                     bottom: UIColor(red: 0.90, green: 0.42, blue: 0.29, alpha: 1)),
        AvatarPreset(id: "panda", emoji: "🐼",
                     top: UIColor(red: 0.86, green: 0.90, blue: 0.94, alpha: 1),
                     bottom: UIColor(red: 0.58, green: 0.65, blue: 0.74, alpha: 1)),
        AvatarPreset(id: "rocket", emoji: "🚀",
                     top: UIColor(red: 0.62, green: 0.78, blue: 1.0, alpha: 1),
                     bottom: UIColor(red: 0.22, green: 0.40, blue: 0.86, alpha: 1)),
        AvatarPreset(id: "leaf", emoji: "🌿",
                     top: UIColor(red: 0.72, green: 0.90, blue: 0.68, alpha: 1),
                     bottom: UIColor(red: 0.24, green: 0.58, blue: 0.40, alpha: 1)),
        AvatarPreset(id: "moon", emoji: "🌙",
                     top: UIColor(red: 0.74, green: 0.68, blue: 0.96, alpha: 1),
                     bottom: UIColor(red: 0.37, green: 0.28, blue: 0.74, alpha: 1)),
        AvatarPreset(id: "coffee", emoji: "☕️",
                     top: UIColor(red: 0.88, green: 0.78, blue: 0.66, alpha: 1),
                     bottom: UIColor(red: 0.55, green: 0.36, blue: 0.24, alpha: 1)),
        AvatarPreset(id: "cat", emoji: "🐱",
                     top: UIColor(red: 1.0, green: 0.85, blue: 0.65, alpha: 1),
                     bottom: UIColor(red: 0.92, green: 0.56, blue: 0.38, alpha: 1)),
        AvatarPreset(id: "wave", emoji: "🌊",
                     top: UIColor(red: 0.58, green: 0.86, blue: 0.94, alpha: 1),
                     bottom: UIColor(red: 0.13, green: 0.46, blue: 0.72, alpha: 1)),
    ]

    private static func renderAvatar(_ preset: AvatarPreset) -> Data? {
        let size = CGSize(width: 512, height: 512)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            let cg = context.cgContext
            guard let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: [preset.top.cgColor, preset.bottom.cgColor] as CFArray,
                locations: [0, 1]
            ) else { return }
            cg.drawLinearGradient(
                gradient,
                start: .zero,
                end: CGPoint(x: size.width, y: size.height),
                options: []
            )
            let text = NSAttributedString(
                string: preset.emoji,
                attributes: [.font: UIFont.systemFont(ofSize: 300)]
            )
            let bounds = text.size()
            text.draw(at: CGPoint(
                x: (size.width - bounds.width) / 2,
                y: (size.height - bounds.height) / 2
            ))
        }
        return image.jpegData(compressionQuality: 0.9)
    }
}
