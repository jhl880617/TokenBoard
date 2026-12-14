import SwiftUI

extension EnvironmentValues {
    @Entry var claudeSplashVisible = false
}

struct ClaudeWelcomeMarkBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct StartupSplash: View {
    static let transitionDuration = 0.48

    var transitionProgress: Double
    var welcomeMark: Anchor<CGRect>?
    var onAnimationComplete: () -> Void

    #if DEBUG
    private var proofProgress: Double? {
        guard let arg = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--splash-frame=") }),
              let index = Double(arg.dropFirst("--splash-frame=".count)) else { return nil }
        return min(1, max(0, index / 35))
    }
    #endif

    var body: some View {
        GeometryReader { geometry in
            #if DEBUG
            let progress = proofProgress ?? transitionProgress
            #else
            let progress = transitionProgress
            #endif
            let movement = CGFloat(progress * progress * (3 - 2 * progress))
            let center = CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
            let destination = welcomeMark.map { geometry[$0] }
            let startX = center.x - 96.5
            let startY = center.y
            let endX = destination?.midX ?? center.x
            let endY = destination?.midY ?? center.y
            let markSize = 41 + ((destination?.width ?? 30) - 41) * movement

            ZStack {
                Color("SplashLaunchBackground").opacity(1 - (destination == nil ? Double(movement) : progress))

                Image("TokenBoardLaunchLockup")
                    .interpolation(.none)
                    .scaleEffect(destination == nil ? 1 - 0.05 * movement : 1)
                    .position(x: center.x, y: startY)
                    .opacity(destination == nil ? Double(1 - movement) : (progress == 0 ? 1 : 0))

                if destination != nil {
                    Image("TokenBoardLaunchWordmark")
                        .position(x: center.x + 25.5, y: center.y)
                        .opacity(progress == 0 ? 0 : 1 - min(1, progress / 0.28))
                }

                Image("TokenBoardLaunchFooter")
                    .position(x: center.x, y: geometry.size.height - 64.5)
                    .opacity(1 - min(1, progress / 0.48))

                if destination != nil {
                    Image("TokenBoardLaunchMark")
                        .resizable()
                        .scaledToFit()
                        .frame(width: markSize, height: markSize)
                        .position(
                            x: startX + (endX - startX) * movement,
                            y: startY + (endY - startY) * movement
                        )
                        .opacity(progress == 0 ? 0 : 1)
                }
            }
        }
        .ignoresSafeArea()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("TokenBoard")
        .task {
            #if DEBUG
            if proofProgress != nil || ProcessInfo.processInfo.arguments.contains("--splash-snapshot") { return }
            #endif
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { onAnimationComplete() }
        }
    }
}
