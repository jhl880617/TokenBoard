import SwiftUI
import UIKit

struct ClaudeContextMenuRow<Label: View>: View {
    var allowsMenu = true
    var background = ClaudePalette.canvas
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    let menu: () -> UIMenu

    var body: some View {
        if allowsMenu {
            ClaudeContextMenuHost(content: button, background: background, menu: menu)
        } else {
            button
        }
    }

    private var button: some View {
        Button(action: action) { label() }
            .buttonStyle(.plain)
    }
}

struct ClaudeContextMenuHost<Content: View>: UIViewControllerRepresentable {
    let content: Content
    let background: Color
    var cornerRadius: CGFloat = 12
    var preview: (() -> UIViewController)? = nil
    var removesLiftShadow = false
    let menu: () -> UIMenu

    func makeUIViewController(context: Context) -> Controller {
        Controller(
            rootView: content,
            cornerRadius: cornerRadius,
            previewBackground: UIColor(background),
            menu: menu
        )
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.menu = menu
        controller.preview = preview
        controller.removesLiftShadow = removesLiftShadow
        controller.overrideUserInterfaceStyle = context.environment.colorScheme == .dark ? .dark : .light
        controller.previewBackground = UIColor(background)
        controller.applyContentUpdate(content)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: Controller, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return uiViewController.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
    }

    final class Controller: UIHostingController<Content>, UIContextMenuInteractionDelegate {
        var menu: () -> UIMenu
        var preview: (() -> UIViewController)?
        var removesLiftShadow = false
        var previewBackground: UIColor
        private let radius: CGFloat
        private var isPresentingContextMenu = false
        private var pendingRootView: Content?

        init(
            rootView: Content,
            cornerRadius: CGFloat,
            previewBackground: UIColor,
            menu: @escaping () -> UIMenu
        ) {
            self.menu = menu
            self.previewBackground = previewBackground
            radius = cornerRadius
            super.init(rootView: rootView)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.layer.cornerRadius = radius
            view.layer.cornerCurve = .continuous
            view.clipsToBounds = true
            view.backgroundColor = previewBackground
            view.addInteraction(UIContextMenuInteraction(delegate: self))
        }

        func applyContentUpdate(_ content: Content) {
            if isPresentingContextMenu {
                pendingRootView = content
                return
            }
            rootView = content
            view.backgroundColor = previewBackground
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
            UIContextMenuConfiguration(identifier: nil, previewProvider: preview) { [weak self] _ in
                self?.menu()
            }
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            willDisplayMenuFor configuration: UIContextMenuConfiguration,
            animator: (any UIContextMenuInteractionAnimating)?
        ) {
            isPresentingContextMenu = true
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            willEndFor configuration: UIContextMenuConfiguration,
            animator: (any UIContextMenuInteractionAnimating)?
        ) {
            let finish = { [weak self] in
                guard let self else { return }
                self.isPresentingContextMenu = false
                if let pending = self.pendingRootView {
                    self.pendingRootView = nil
                    self.rootView = pending
                }
                self.view.backgroundColor = self.previewBackground
            }
            if let animator {
                animator.addCompletion {
                    Task { @MainActor in finish() }
                }
            } else {
                finish()
            }
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration, highlightPreviewForItemWithIdentifier identifier: NSCopying) -> UITargetedPreview? {
            targetedPreview(dismissing: false)
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration, dismissalPreviewForItemWithIdentifier identifier: NSCopying) -> UITargetedPreview? {
            targetedPreview(dismissing: true)
        }

        private func targetedPreview(dismissing: Bool) -> UITargetedPreview? {
            guard view.window != nil, !view.bounds.isEmpty else { return nil }
            let path = UIBezierPath(roundedRect: view.bounds, cornerRadius: radius)
            let parameters = UIPreviewParameters()
            parameters.backgroundColor = previewBackground.resolvedColor(with: view.traitCollection)
            parameters.visiblePath = path
            // Clear the shadow path on dismissal so UIKit drops the lift shadow immediately on settle.
            parameters.shadowPath = (dismissing || removesLiftShadow) ? UIBezierPath() : nil
            return UITargetedPreview(view: view, parameters: parameters)
        }
    }
}
