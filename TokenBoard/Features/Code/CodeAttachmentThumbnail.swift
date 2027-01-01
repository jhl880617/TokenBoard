import QuickLook
import SwiftUI
import UIKit

/// 将图片或字节流写入临时目录，交给 iOS 官方 QuickLook（QLPreviewController）预览/标记/保存。
enum QuickLookPreviewCache {
    private static var directory: URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokenBoardQuickLook", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func write(data: Data, name: String, defaultExtension: String = "png") -> URL? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var safe = (trimmed.isEmpty ? "preview.\(defaultExtension)" : trimmed)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        if (safe as NSString).pathExtension.isEmpty {
            safe += ".\(defaultExtension)"
        }
        let target = directory.appendingPathComponent(safe)
        do {
            try data.write(to: target, options: .atomic)
            return target
        } catch {
            return nil
        }
    }

    static func write(image: UIImage, title: String?) -> URL? {
        let baseName = (title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "image"
        let ext = (baseName as NSString).pathExtension.lowercased()
        let data: Data?
        let finalExt: String
        if ext == "jpg" || ext == "jpeg" {
            data = image.jpegData(compressionQuality: 0.95)
            finalExt = ext
        } else {
            data = image.pngData() ?? image.jpegData(compressionQuality: 0.95)
            finalExt = ext.isEmpty ? "png" : ext
        }
        guard let data else { return nil }
        return write(data: data, name: baseName, defaultExtension: finalExt)
    }

    static func currentSizeBytes() -> Int64 {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokenBoardQuickLook", isDirectory: true)
        return MediaDiskCache.directorySizeBytes(at: url)
    }

    static func clearAll() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokenBoardQuickLook", isDirectory: true)
        try? FileManager.default.removeItem(at: url)
    }
}

// 一次打开只创建一个预览，高清图就绪后原位更新，避免全屏窗口重新弹出。
@Observable
final class IdentifiablePreviewImage: Identifiable {
    let id = UUID()
    var image: UIImage
    let title: String?
    var isUpgradingHD = false

    init(image: UIImage, title: String?) {
        self.image = image
        self.title = title
    }
}

struct UpgradableImagePreview: View {
    let preview: IdentifiablePreviewImage
    let onDismiss: () -> Void

    var body: some View {
        FullscreenImageViewer(
            image: preview.image,
            title: preview.title,
            isUpgradingHD: preview.isUpgradingHD,
            onDismiss: onDismiss
        )
    }
}

/// 基于 UIKit 原生 UIScrollView 的标准图片画布：
/// - 官方 UIScrollView 惯性双指缩放、橡皮筋回弹与双击定点缩放（zoom(to:animated:)）
/// - 传入 `onSwipeDismiss` 时启用 iOS「照片」级交互式下滑取消手势（仅在 1x 缩放且向下拖动时触发，图片随手势缩小并实时回调背景透明度）
/// - 不传 `onSwipeDismiss`（如在 .sheet 内）时，1x 缩放下不拦截纵向滑动，自动交还给系统 UISheetPresentationController 下拉关闭
struct NativeZoomableImageView: UIViewRepresentable {
    let image: UIImage
    var onSingleTap: (() -> Void)? = nil
    var onDismissProgress: ((CGFloat) -> Void)? = nil
    var onSwipeDismiss: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onSingleTap: onSingleTap,
            onDismissProgress: onDismissProgress,
            onSwipeDismiss: onSwipeDismiss
        )
    }

    func makeUIView(context: Context) -> ZoomContainerView {
        let container = ZoomContainerView()
        container.backgroundColor = .clear

        let scrollView = container.scrollView
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .clear
        scrollView.alwaysBounceVertical = false
        scrollView.alwaysBounceHorizontal = false

        container.imageView.image = image
        context.coordinator.container = container

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        if onSwipeDismiss != nil {
            let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDismissPan(_:)))
            pan.delegate = context.coordinator
            container.addGestureRecognizer(pan)
            context.coordinator.dismissPan = pan
        }

        return container
    }

    func updateUIView(_ uiView: ZoomContainerView, context: Context) {
        context.coordinator.onSingleTap = onSingleTap
        context.coordinator.onDismissProgress = onDismissProgress
        context.coordinator.onSwipeDismiss = onSwipeDismiss
        if uiView.imageView.image !== image {
            uiView.imageView.image = image
            // 同一张图升级清晰度时保留当前缩放和滚动位置。
        }
    }

    final class ZoomContainerView: UIView {
        let scrollView = UIScrollView()
        let imageView = UIImageView()
        private var lastBoundsSize: CGSize = .zero

        override init(frame: CGRect) {
            super.init(frame: frame)
            scrollView.frame = bounds
            scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            imageView.contentMode = .scaleAspectFit
            imageView.isUserInteractionEnabled = true
            scrollView.addSubview(imageView)
            addSubview(scrollView)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.size.width > 0, bounds.size.height > 0 else { return }
            if bounds.size != lastBoundsSize || imageView.frame.isEmpty {
                lastBoundsSize = bounds.size
                scrollView.setZoomScale(1.0, animated: false)
                let fitted = fittedFrame(for: imageView.image?.size ?? bounds.size, in: bounds.size)
                imageView.frame = fitted
                scrollView.contentSize = fitted.size
                centerImage()
            }
        }

        func fittedFrame(for imageSize: CGSize, in containerSize: CGSize) -> CGRect {
            guard imageSize.width > 0, imageSize.height > 0 else {
                return CGRect(origin: .zero, size: containerSize)
            }
            let scale = min(containerSize.width / imageSize.width, containerSize.height / imageSize.height)
            let w = imageSize.width * scale
            let h = imageSize.height * scale
            return CGRect(x: 0, y: 0, width: w, height: h)
        }

        func centerImage() {
            let boundsSize = scrollView.bounds.size
            let frameSize = imageView.frame.size
            let horizontal = max(0, (boundsSize.width - frameSize.width) * 0.5)
            let vertical = max(0, (boundsSize.height - frameSize.height) * 0.5)
            scrollView.contentInset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        weak var container: ZoomContainerView?
        weak var dismissPan: UIPanGestureRecognizer?
        var onSingleTap: (() -> Void)?
        var onDismissProgress: ((CGFloat) -> Void)?
        var onSwipeDismiss: (() -> Void)?

        init(
            onSingleTap: (() -> Void)?,
            onDismissProgress: ((CGFloat) -> Void)?,
            onSwipeDismiss: (() -> Void)?
        ) {
            self.onSingleTap = onSingleTap
            self.onDismissProgress = onDismissProgress
            self.onSwipeDismiss = onSwipeDismiss
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            container?.imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            container?.centerImage()
        }

        @objc func handleSingleTap(_ gesture: UITapGestureRecognizer) {
            onSingleTap?()
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let container else { return }
            let scrollView = container.scrollView
            if scrollView.zoomScale > 1.05 {
                scrollView.setZoomScale(1.0, animated: true)
            } else {
                let targetScale: CGFloat = 2.6
                let tapPoint = gesture.location(in: container.imageView)
                let width = scrollView.bounds.width / targetScale
                let height = scrollView.bounds.height / targetScale
                let zoomRect = CGRect(
                    x: tapPoint.x - width * 0.5,
                    y: tapPoint.y - height * 0.5,
                    width: width,
                    height: height
                )
                scrollView.zoom(to: zoomRect, animated: true)
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === dismissPan,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let container else { return true }
            guard container.scrollView.zoomScale <= 1.01 else { return false }
            let velocity = pan.velocity(in: container)
            // 仅在明显向下拖动时接管交互式关闭
            return velocity.y > 0 && abs(velocity.y) > abs(velocity.x) * 1.1
        }

        @objc func handleDismissPan(_ gesture: UIPanGestureRecognizer) {
            guard let container else { return }
            let translation = gesture.translation(in: container)
            let velocity = gesture.velocity(in: container)

            switch gesture.state {
            case .began, .changed:
                let dy = max(0, translation.y)
                let progress = min(1.0, dy / 260.0)
                let scale = max(0.76, 1.0 - progress * 0.24)
                container.scrollView.transform = CGAffineTransform(translationX: translation.x * 0.45, y: dy)
                    .scaledBy(x: scale, y: scale)
                onDismissProgress?(progress)
            case .ended, .cancelled:
                let shouldDismiss = translation.y > 96 || velocity.y > 620
                if shouldDismiss {
                    UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut]) {
                        container.scrollView.transform = CGAffineTransform(
                            translationX: translation.x * 0.6,
                            y: container.bounds.height * 0.45
                        ).scaledBy(x: 0.72, y: 0.72)
                        container.scrollView.alpha = 0
                    } completion: { _ in
                        self.onSwipeDismiss?()
                    }
                    onDismissProgress?(1.0)
                } else {
                    UIView.animate(
                        withDuration: 0.32,
                        delay: 0,
                        usingSpringWithDamping: 0.84,
                        initialSpringVelocity: 0.4,
                        options: [.allowUserInteraction]
                    ) {
                        container.scrollView.transform = .identity
                    }
                    onDismissProgress?(0)
                }
            default:
                break
            }
        }
    }
}

/// 兼容旧调用名的别名，统一复用原生 UIScrollView 画布。
typealias ZoomableImageCanvas = NativeZoomableImageView

private extension View {
    // 玻璃的亮度会随照片变化，在玻璃上方保留固定衬底以保证白色前景可读。
    func imageViewerControl() -> some View {
        frame(width: 40, height: 40)
            .background(.black.opacity(0.62), in: Circle())
            .glassEffect(.regular.interactive(), in: .circle)
            .frame(width: 44, height: 44)
            .contentShape(Circle())
    }

    func imageViewerCaption() -> some View {
        background(.black.opacity(0.62), in: Capsule())
            .glassEffect(.regular, in: .capsule)
    }
}

/// 全屏图片灯箱：UIKit 原生 UIScrollView 缩放 + iOS「照片」级下拉缩放淡出取消 + 分享/保存 + QuickLook 标记。
struct FullscreenImageViewer: View {
    let image: UIImage
    let title: String?
    var isUpgradingHD: Bool = false
    let onDismiss: () -> Void

    @State private var showsChrome = true
    @State private var dismissProgress: CGFloat = 0
    @State private var showsShareSheet = false
    @State private var quickLookURL: URL?
    @State private var isSavingPhoto = false
    @State private var saveToast: (message: String, isError: Bool)?
    @State private var hasAppeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var backdropOpacity: Double {
        guard hasAppeared else { return 0 }
        return max(0, 1.0 - Double(dismissProgress) * 1.15)
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(backdropOpacity)
                .ignoresSafeArea()
                .onTapGesture { onDismiss() }

            NativeZoomableImageView(
                image: image,
                onSingleTap: {
                    withAnimation(ClaudeMotion.resolve(ClaudeMotion.quick, reduceMotion: reduceMotion)) {
                        showsChrome.toggle()
                    }
                },
                onDismissProgress: { progress in
                    dismissProgress = progress
                },
                onSwipeDismiss: onDismiss
            )
            .scaleEffect(hasAppeared || reduceMotion ? 1 : 0.94)
            .opacity(hasAppeared ? 1 : 0)
            .ignoresSafeArea()

            if showsChrome && dismissProgress < 0.03 {
                VStack {
                    HStack(spacing: 6) {
                        Button {
                            guard !isSavingPhoto else { return }
                            ClaudeHaptics.soft()
                            saveToPhotos()
                        } label: {
                            Group {
                                if isSavingPhoto {
                                    ProgressView()
                                        .tint(.white)
                                        .controlSize(.small)
                                } else {
                                    ClaudeGlyph.download.sized(ClaudeGlyph.Size.control)
                                        .foregroundStyle(.white)
                                }
                            }
                            .imageViewerControl()
                        }
                        .buttonStyle(.claudePressIcon)
                        .accessibilityLabel("保存到照片")

                        Button {
                            ClaudeHaptics.soft()
                            showsShareSheet = true
                        } label: {
                            ClaudeGlyph.share.sized(17)
                                .foregroundStyle(.white)
                                .imageViewerControl()
                        }
                        .buttonStyle(.claudePressIcon)
                        .accessibilityLabel("分享或保存图片")

                        Button {
                            ClaudeHaptics.soft()
                            quickLookURL = QuickLookPreviewCache.write(image: image, title: title)
                        } label: {
                            ClaudeGlyph.compose.sized(17)
                                .foregroundStyle(.white)
                                .imageViewerControl()
                        }
                        .buttonStyle(.claudePressIcon)
                        .accessibilityLabel("系统快速查看与标记")

                        if let title, !title.isEmpty {
                            Text(title)
                                .font(BoardFont.sans(13.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.9))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .padding(.horizontal, 10)
                                .frame(height: 40)
                                .imageViewerCaption()
                        }

                        Spacer(minLength: 0)

                        Button {
                            ClaudeHaptics.soft()
                            onDismiss()
                        } label: {
                            ClaudeGlyph.close.sized(16)
                                .foregroundStyle(.white)
                                .imageViewerControl()
                        }
                        .buttonStyle(.claudePressIcon)
                        .accessibilityLabel("关闭预览")
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)

                    Spacer()
                }
                .transition(.opacity)
            }

            if let toast = saveToast {
                VStack {
                    Spacer()
                    MediaSaveToastView(message: toast.message, isError: toast.isError)
                        .padding(.bottom, 42)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if isUpgradingHD && showsChrome && dismissProgress < 0.03 {
                VStack {
                    Spacer()
                    HStack(spacing: 7) {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                        Text("正在加载高清原图…")
                            .font(BoardFont.sans(12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .imageViewerCaption()
                    .padding(.bottom, 34)
                }
                .transition(.opacity)
            }
        }
        .presentationBackground(.clear)
        .statusBarHidden(!showsChrome)
        .onAppear {
            withAnimation(ClaudeMotion.resolve(ClaudeMotion.standard, reduceMotion: reduceMotion)) {
                hasAppeared = true
            }
        }
        .background {
            Color.clear
                .quickLookPreview($quickLookURL)
        }
        .sheet(isPresented: $showsShareSheet) {
            ImageShareActivitySheet(image: image)
                .presentationDetents([.medium, .large])
                .presentationCornerRadius(ClaudeRadius.sheet)
        }
    }

    private func saveToPhotos() {
        isSavingPhoto = true
        Task {
            do {
                try await PhotoLibrarySaver.saveImage(image)
                ClaudeHaptics.success()
                showToast("已保存到照片", isError: false)
            } catch {
                ClaudeHaptics.error()
                showToast(error.localizedDescription, isError: true)
            }
            isSavingPhoto = false
        }
    }

    private func showToast(_ message: String, isError: Bool) {
        withAnimation(ClaudeMotion.snappy) {
            saveToast = (message, isError)
        }
        Task {
            try? await Task.sleep(for: .seconds(2.0))
            withAnimation(ClaudeMotion.quick) {
                if saveToast?.message == message { saveToast = nil }
            }
        }
    }
}

private struct ImageShareActivitySheet: UIViewControllerRepresentable {
    let image: UIImage

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [image], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// 用户消息里的附件：图片先拉字节再显示缩略图，点开看大图；其他类型只显示文件名。
struct CodeAttachmentThumbnail: View {
    @Bindable var store: CodeStore
    let attachment: CodeTimelineAttachment
    var onOpen: (UIImage) -> Void = { _ in }

    @State private var image: UIImage?
    @State private var loadedID: String?
    @State private var failed = false
    @State private var reloadToken = 0

    private static let tileShape = RoundedRectangle(cornerRadius: 16, style: .continuous)

    var body: some View {
        Group {
            if let image, loadedID == attachment.id {
                Button {
                    ClaudeHaptics.impact()
                    onOpen(image)
                } label: {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 168, height: 168)
                        .clipShape(Self.tileShape)
                        .overlay {
                            Self.tileShape
                                .strokeBorder(ClaudePalette.border.opacity(0.45), lineWidth: 0.5)
                        }
                        .contentShape(Self.tileShape)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看大图 \(attachment.name)")
                .contextMenu {
                    Button {
                        onOpen(image)
                    } label: {
                        Label("查看大图", image: "ClaudeIconPhoto")
                    }
                    Button {
                        UIPasteboard.general.image = image
                        ClaudeHaptics.success()
                    } label: {
                        Label("复制图片", image: "ClaudeIconCopy")
                    }
                } preview: {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 340, maxHeight: 440)
                }
            } else if failed {
                Button {
                    ClaudeHaptics.impact()
                    failed = false
                    reloadToken += 1
                } label: {
                    HStack(spacing: 6) {
                        ClaudeGlyph.photo.sized(14)
                        Text("\(attachment.name) · 轻点重试")
                            .lineLimit(1)
                    }
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(ClaudePalette.warmSand, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            } else {
                Self.tileShape
                    .fill(ClaudePalette.warmSand)
                    .frame(width: 168, height: 168)
                    .overlay { ProgressView().controlSize(.small) }
            }
        }
        .task(id: "\(attachment.id ?? "")-\(reloadToken)") {
            guard image == nil || loadedID != attachment.id else { return }
            image = nil
            failed = false
            guard let id = attachment.id else { failed = true; return }
            let data = await store.attachmentData(id: id, image: attachment)
            guard !Task.isCancelled else { return }
            loadedID = id
            image = data.flatMap { UIImage(data: $0) }
            failed = image == nil
        }
    }
}
