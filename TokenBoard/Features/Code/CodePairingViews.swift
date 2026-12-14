import AVFoundation
import SwiftUI
import UIKit

/// 共享的链接/JSON 配对导入弹窗（供 Code 空状态与「设置 → 连接」复用）。
struct CodeLinkPairingSheet: View {
    let onPaired: (ConnectionPairingPayload) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var errorMessage: String?

    private var hasDraft: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text("粘贴 Mac 终端 `tbcode link --show-token` 输出的 `tokenboard://pair?...` 链接或 JSON 配置，自动写入局域网、Tailscale、公网隧道与访问令牌。")
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineSpacing(3)

                TextEditor(text: $draft)
                    .font(BoardFont.mono(13))
                    .foregroundStyle(ClaudePalette.ink)
                    .scrollContentBackground(.hidden)
                    .padding(12)
                    .frame(minHeight: 150)
                    .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(ClaudePalette.border, lineWidth: 0.5)
                    )

                if let errorMessage {
                    Text(errorMessage)
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(ClaudePalette.destructive)
                }

                HStack(spacing: 10) {
                    Button {
                        ClaudeHaptics.impact()
                        if let paste = UIPasteboard.general.string {
                            draft = paste
                            errorMessage = nil
                        }
                    } label: {
                        Label("读取剪贴板", image: "ClaudeIconClipboard")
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
                        Text("解析并连接")
                            .font(BoardFont.sans(14.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(
                                hasDraft ? BoardTheme.accent : ClaudePalette.disabledSendFill,
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!hasDraft)
                }

                Spacer(minLength: 0)
            }
            .padding(20)
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .appTitledHeader("链接配对", leadingLabel: "取消配对") { EmptyView() }
        }
    }

    private func submit() {
        errorMessage = nil
        do {
            let payload = try ConnectionSettings.importPairingText(draft)
            ClaudeHaptics.impact()
            dismiss()
            onPaired(payload)
        } catch {
            errorMessage = "无法识别配对内容：请确认包含有效地址与 32 位以上 Bearer Token。"
        }
    }
}

/// 全屏相机二维码配对弹窗（扫描 `tbcode link` 终端二维码并自动写入连接凭据）。
struct CodeQRScannerSheet: View {
    let onPaired: (ConnectionPairingPayload) -> Void
    let onSwitchToLink: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var authStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var hasCamera = AVCaptureDevice.default(for: .video) != nil
    @State private var torchOn = false
    @State private var scanError: String?
    @State private var isCoolingDown = false
    @State private var topDeficit: CGFloat = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if !hasCamera {
                fallbackView(
                    title: "当前设备无可用相机",
                    subtitle: "若在模拟器或未授权硬件相机的环境，可在 Mac 终端运行 `tbcode link --show-token` 后改用链接配对。"
                )
            } else {
                switch authStatus {
                case .authorized:
                    cameraLayer
                case .notDetermined:
                    VStack(spacing: 14) {
                        ProgressView().tint(.white)
                        Text("正在请求相机权限…")
                            .font(BoardFont.sans(14))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .task {
                        let granted = await AVCaptureDevice.requestAccess(for: .video)
                        authStatus = granted ? .authorized : .denied
                    }
                default:
                    fallbackView(
                        title: "需要相机权限以扫码配对",
                        subtitle: "请在系统设置允许 TokenBoard 使用相机，或直接粘贴 Mac 配对链接完成配置。",
                        showsSettingsButton: true
                    )
                }
            }

            topBar
        }
        .preferredColorScheme(.dark)
    }

    private var cameraLayer: some View {
        ZStack {
            CodeQRScannerPreview(torchOn: torchOn) { scanned in
                handleScannedString(scanned)
            }
            .ignoresSafeArea()

            // 四周压暗遮罩 + 中央 256×256 扫描透明窗口
            ZStack {
                Color.black.opacity(0.56).ignoresSafeArea()
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .frame(width: 256, height: 256)
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
            .allowsHitTesting(false)

            VStack(spacing: 20) {
                Spacer(minLength: 90)

                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(.white.opacity(0.85), lineWidth: 2)
                    .frame(width: 256, height: 256)

                VStack(spacing: 8) {
                    Text("对准 Mac 终端 `tbcode link` 二维码")
                        .font(BoardFont.sans(15.5, weight: .medium))
                        .foregroundStyle(.white)
                    Text("自动写入局域网、Tailscale、隧道与访问令牌")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(.white.opacity(0.72))

                    if let scanError {
                        Text(scanError)
                            .font(BoardFont.sans(12.5, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(ClaudePalette.destructive.opacity(0.92), in: Capsule())
                            .padding(.top, 4)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

                Spacer()

                Button {
                    ClaudeHaptics.impact()
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        onSwitchToLink()
                    }
                } label: {
                    Label("改用链接配对", image: "ClaudeIconLink")
                        .font(BoardFont.sans(14.5, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .frame(height: 44)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 34)
            }
        }
    }

    private var topBar: some View {
        let resolvedTopPadding = topDeficit > 0.5 ? max(14, topDeficit + 4) : 14
        return ZStack(alignment: .top) {
            ClaudeTopClearanceProbe { deficit in
                if abs(topDeficit - deficit) > 0.5 {
                    topDeficit = deficit
                }
            }
            .frame(height: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            VStack {
                HStack {
                    Button {
                        ClaudeHaptics.impact()
                        dismiss()
                    } label: {
                        ClaudeGlyph.close.sized(ClaudeGlyph.Size.text)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .glassEffect(.regular.interactive(), in: .circle)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭扫码")

                    Spacer()

                    if hasCamera && authStatus == .authorized && AVCaptureDevice.default(for: .video)?.hasTorch == true {
                        Button {
                            ClaudeHaptics.impact()
                            torchOn.toggle()
                        } label: {
                            (torchOn ? ClaudeGlyph.flash : ClaudeGlyph.flashOff).sized(20)
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(torchOn ? BoardTheme.accent : .white)
                                .frame(width: 44, height: 44)
                                .glassEffect(.regular.interactive(), in: .circle)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(torchOn ? "关闭手电筒" : "打开手电筒")
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, resolvedTopPadding)

                Spacer()
            }
        }
    }

    private func fallbackView(title: String, subtitle: String, showsSettingsButton: Bool = false) -> some View {
        VStack(spacing: 16) {
            Image("CodeMenuQR").renderingMode(.template).resizable().scaledToFit().frame(width: 48, height: 48)
                .foregroundStyle(BoardTheme.accent)

            Text(title)
                .font(BoardFont.sans(19, weight: .semibold))
                .foregroundStyle(.white)

            Text(subtitle)
                .font(BoardFont.sans(14))
                .foregroundStyle(.white.opacity(0.72))
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.horizontal, 32)

            VStack(spacing: 10) {
                Button {
                    ClaudeHaptics.impact()
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        onSwitchToLink()
                    }
                } label: {
                    Label("改用链接配对", image: "ClaudeIconLink")
                        .font(BoardFont.sans(15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 220, height: 46)
                        .background(BoardTheme.accent, in: Capsule())
                }
                .buttonStyle(.plain)

                if showsSettingsButton, let url = URL(string: UIApplication.openSettingsURLString) {
                    Button("前往系统设置开启权限") {
                        openURL(url)
                    }
                    .font(BoardFont.sans(14))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.top, 4)
                }
            }
            .padding(.top, 6)
        }
    }

    private func handleScannedString(_ code: String) {
        guard !isCoolingDown else { return }
        do {
            let payload = try ConnectionSettings.importPairingText(code)
            isCoolingDown = true
            ClaudeHaptics.impact()
            dismiss()
            onPaired(payload)
        } catch {
            isCoolingDown = true
            scanError = "非 TokenBoard 配对二维码，请对准 tbcode link 终端二维码"
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1600))
                scanError = nil
                isCoolingDown = false
            }
        }
    }
}

/// 通用全屏二维码扫描弹窗（供订阅链接等输入复用）。
struct GenericQRScannerSheet: View {
    let title: String
    let subtitle: String
    let onScanned: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var authStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var hasCamera = AVCaptureDevice.default(for: .video) != nil
    @State private var torchOn = false
    @State private var handled = false
    @State private var topDeficit: CGFloat = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if !hasCamera {
                VStack(spacing: 12) {
                    Image("CodeMenuQR").renderingMode(.template).resizable().scaledToFit().frame(width: 44, height: 44)
                        .foregroundStyle(.white.opacity(0.6))
                    Text("当前设备无可用相机")
                        .font(BoardFont.sans(17, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("模拟器环境下请关闭扫码框后直接粘贴订阅链接。")
                        .font(BoardFont.sans(13.5))
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 32)
            } else if authStatus == .authorized {
                CodeQRScannerPreview(torchOn: torchOn) { scanned in
                    guard !handled else { return }
                    handled = true
                    ClaudeHaptics.impact()
                    dismiss()
                    onScanned(scanned)
                }
                .ignoresSafeArea()
            } else if authStatus == .notDetermined {
                ProgressView().tint(.white)
                    .task {
                        let granted = await AVCaptureDevice.requestAccess(for: .video)
                        authStatus = granted ? .authorized : .denied
                    }
            } else {
                Text("请在系统设置中允许 TokenBoard 使用相机以扫码识别。")
                    .font(BoardFont.sans(14))
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .padding(32)
            }

            ZStack(alignment: .top) {
                ClaudeTopClearanceProbe { deficit in
                    if abs(topDeficit - deficit) > 0.5 {
                        topDeficit = deficit
                    }
                }
                .frame(height: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

                VStack {
                    HStack {
                        Button {
                            ClaudeHaptics.impact()
                            dismiss()
                        } label: {
                            ClaudeGlyph.close.sized(ClaudeGlyph.Size.text)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .glassEffect(.regular.interactive(), in: .circle)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("关闭扫码")

                        Spacer()

                        if hasCamera && authStatus == .authorized && AVCaptureDevice.default(for: .video)?.hasTorch == true {
                            Button {
                                ClaudeHaptics.impact()
                                torchOn.toggle()
                            } label: {
                                (torchOn ? ClaudeGlyph.flash : ClaudeGlyph.flashOff).sized(20)
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(torchOn ? BoardTheme.accent : .white)
                                    .frame(width: 44, height: 44)
                                    .glassEffect(.regular.interactive(), in: .circle)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(torchOn ? "关闭手电筒" : "打开手电筒")
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, topDeficit > 0.5 ? max(14, topDeficit + 4) : 14)

                    Spacer()

                    VStack(spacing: 6) {
                        Text(title)
                            .font(BoardFont.sans(15.5, weight: .medium))
                            .foregroundStyle(.white)
                        Text(subtitle)
                            .font(BoardFont.sans(13))
                            .foregroundStyle(.white.opacity(0.74))
                    }
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
                    .padding(.bottom, 44)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

struct CodeQRScannerPreview: UIViewRepresentable {
    var torchOn: Bool
    let onDetected: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onDetected: onDetected)
    }

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {
        context.coordinator.onDetected = onDetected
        context.coordinator.setTorch(torchOn)
    }

    static func dismantleUIView(_ uiView: PreviewContainerView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class PreviewContainerView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        var onDetected: (String) -> Void
        private let session = AVCaptureSession()
        private let sessionQueue = DispatchQueue(label: "local.tokenboard.qr.capture")
        private var configured = false

        init(onDetected: @escaping (String) -> Void) {
            self.onDetected = onDetected
        }

        func attach(to view: PreviewContainerView) {
            view.previewLayer.session = session
            view.previewLayer.videoGravity = .resizeAspectFill
            sessionQueue.async { [weak self] in
                self?.configureAndStart()
            }
        }

        private func configureAndStart() {
            if !configured {
                session.beginConfiguration()
                if let device = AVCaptureDevice.default(for: .video),
                   let input = try? AVCaptureDeviceInput(device: device),
                   session.canAddInput(input) {
                    session.addInput(input)
                }
                let output = AVCaptureMetadataOutput()
                if session.canAddOutput(output) {
                    session.addOutput(output)
                    output.setMetadataObjectsDelegate(self, queue: .main)
                    if output.availableMetadataObjectTypes.contains(.qr) {
                        output.metadataObjectTypes = [.qr]
                    }
                }
                session.commitConfiguration()
                configured = true
            }
            if !session.isRunning {
                session.startRunning()
            }
        }

        func setTorch(_ enabled: Bool) {
            sessionQueue.async {
                guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
                do {
                    try device.lockForConfiguration()
                    device.torchMode = enabled ? .on : .off
                    device.unlockForConfiguration()
                } catch {}
            }
        }

        func stop() {
            let captureSession = self.session
            sessionQueue.async {
                if let device = AVCaptureDevice.default(for: .video), device.hasTorch, device.torchMode != .off {
                    try? device.lockForConfiguration()
                    device.torchMode = .off
                    device.unlockForConfiguration()
                }
                if captureSession.isRunning {
                    captureSession.stopRunning()
                }
            }
        }

        nonisolated func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            for obj in metadataObjects {
                if let readable = obj as? AVMetadataMachineReadableCodeObject,
                   readable.type == .qr,
                   let value = readable.stringValue,
                   !value.isEmpty {
                    Task { @MainActor [weak self] in
                        self?.onDetected(value)
                    }
                    break
                }
            }
        }
    }
}

struct CodePairingActions: View {
    let scanTitle: String
    let linkTitle: String
    let onScan: () -> Void
    let onPaste: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Button {
                ClaudeHaptics.impact()
                onScan()
            } label: {
                HStack(spacing: 9) {
                    Image("CodeMenuQR").renderingMode(.template).resizable().scaledToFit().frame(width: 18, height: 18)
                    Text(scanTitle)
                        .font(BoardFont.sans(16, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(BoardTheme.accent, in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                ClaudeHaptics.impact()
                onPaste()
            } label: {
                HStack(spacing: 9) {
                    ClaudeGlyph.link.sized(ClaudeGlyph.Size.text)
                        .font(.system(size: 16, weight: .medium))
                    Text(linkTitle)
                        .font(BoardFont.sans(16, weight: .medium))
                }
                .foregroundStyle(ClaudePalette.ink)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(ClaudePalette.surface, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(ClaudePalette.border, lineWidth: 0.6)
                )
            }
            .buttonStyle(.plain)
        }
    }
}
