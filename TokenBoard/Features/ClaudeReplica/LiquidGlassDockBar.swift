import SwiftUI
import UIKit

/// 贴底非悬浮 + 120fps 液态玻璃折射透镜切换底部导航栏：
/// - 外层贴底平铺（无悬浮大药丸、无刺眼顶部分割线，由外层 `ClaudePalette.canvas` 承托不穿底）；
/// - 静止态呈现克制的柔和选中胶囊底 + 实心高亮图标；
/// - 点击切页与手指拖滑切页均触发 120fps 二阶弹簧液态玻璃透镜动画：
///   抬升为原生 iOS 26 `.glassEffect(.clear, in: .capsule)` 凸面折射透镜，
///   沿速度与加速度产生真实果冻拉伸（squash & stretch），图标在玻璃上方独立高亮，
///   飞抵目标后短暂停悬再平滑回落；同时通过 `@GestureState` 防止系统打断导致透镜卡死或错位。
struct LiquidGlassDockBar: View {
    let tabs: [ClaudeDockTab]
    let selectedTab: ClaudeDockTab?
    let triggers: [ClaudeDockTab: Int]
    let reduceMotion: Bool
    let onSelect: (ClaudeDockTab) -> Void
    let onLongPress: (ClaudeDockTab) -> Void

    static func slotWidth(for count: Int) -> CGFloat { count == 3 ? 86 : 80 }
    static let barHorizontalPadding: CGFloat = 6
    static let barHeight: CGFloat = 56
    static let restingPillWidth: CGFloat = 66
    static let restingPillHeight: CGFloat = 41

    @State private var controller = LiquidGlassDockController()
    @State private var longPressTask: Task<Void, Never>?
    @State private var activeTouchStart: CGPoint?
    @State private var longPressFired = false
    @State private var lastHapticOverIndex: Int?
    @GestureState private var isGestureActive = false
    @Environment(\.colorScheme) private var colorScheme

    private var barWidth: CGFloat {
        CGFloat(max(1, tabs.count)) * Self.slotWidth(for: tabs.count) + Self.barHorizontalPadding * 2
    }

    private var selectedIndex: Int {
        guard let selectedTab, let idx = tabs.firstIndex(of: selectedTab) else { return 0 }
        return idx
    }

    var body: some View {
        TimelineView(.animation(paused: reduceMotion || !controller.isAnimating)) { context in
            let frame = controller.frame
            dockContent(frame: frame)
                .onChange(of: context.date) { _, now in
                    controller.step(at: now)
                }
        }
        .onAppear {
            controller.configure(tabCount: tabs.count, selectedIndex: selectedIndex, reduceMotion: reduceMotion)
        }
        .onChange(of: tabs.map(\.rawValue)) { _, _ in
            controller.configure(tabCount: tabs.count, selectedIndex: selectedIndex, reduceMotion: reduceMotion)
        }
        .onChange(of: selectedTab) { _, _ in
            controller.syncExternalSelection(selectedIndex, reduceMotion: reduceMotion)
        }
        .onChange(of: reduceMotion) { _, reduced in
            controller.configure(tabCount: tabs.count, selectedIndex: selectedIndex, reduceMotion: reduced)
        }
        .onChange(of: isGestureActive) { _, active in
            // 触摸被截屏、通知栏或侧滑中断时，自动释放 hold 并回落到真实 selectedTab，防止透镜卡死。
            guard !active else { return }
            Task { @MainActor in
                await Task.yield()
                guard !isGestureActive, activeTouchStart != nil else { return }
                resetTouchTracking()
                controller.cancelPress(alignTo: selectedIndex)
            }
        }
        .onDisappear {
            resetTouchTracking()
            controller.cancelPress(alignTo: selectedIndex)
        }
    }

    @ViewBuilder
    private func dockContent(frame: LiquidGlassDockFrame) -> some View {
        let up = reduceMotion ? 0 : frame.up
        // 严格约束抬升后高度 <= 52pt（barHeight = 56pt），绝不顶出容器被裁切。
        let lensWidth = max(48, frame.lensWidth)
        let lensHeight = min(Self.barHeight - 4, max(36, (Self.restingPillHeight + frame.lensGrow) * frame.lensScaleY))
        let lensCenterX = frame.lensCenterX

        ZStack {
            // 1. 静止态柔和选中胶囊底（透镜抬起时平滑淡出，让位给清澈折射透镜）
            if up < 0.995 {
                Capsule(style: .continuous)
                    .fill(restingSelectionFill)
                    .frame(width: lensWidth, height: lensHeight)
                    .position(x: lensCenterX, y: Self.barHeight / 2)
                    .opacity(Double(max(0, 1 - up)))
                    .allowsHitTesting(false)
            }

            // 玻璃只折射背景，避免把图标复制到透镜边缘。
            if up > 0.005 {
                refractionLensSurface(width: lensWidth, height: lensHeight, up: up)
                    .position(x: lensCenterX, y: Self.barHeight / 2)
                    .allowsHitTesting(false)
            }

            // 两层图标在玻璃上方共用同一条边界，动画只变换图标，不移动裁剪区域。
            let lens = CGRect(x: lensCenterX - lensWidth / 2, y: (Self.barHeight - lensHeight) / 2,
                              width: lensWidth, height: lensHeight)
            iconStrip(filled: false)
                .clipShape(DockIconClip(lens: lens, outside: true), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)
            iconStrip(filled: true)
                .clipShape(DockIconClip(lens: lens, outside: false))
                .allowsHitTesting(false)

            // 无障碍按钮层（不拦截拖动）
            HStack(spacing: 0) {
                ForEach(tabs) { tab in
                    let isSelected = tab == selectedTab
                    Color.clear
                        .frame(width: Self.slotWidth(for: tabs.count), height: Self.barHeight)
                        .contentShape(Rectangle())
                        .accessibilityElement()
                        .accessibilityLabel(tab.title)
                        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
                        .accessibilityAction {
                            onSelect(tab)
                        }
                }
            }
            .padding(.horizontal, Self.barHorizontalPadding)
            .frame(width: barWidth, height: Self.barHeight)
        }
        .frame(width: barWidth, height: Self.barHeight)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .updating($isGestureActive) { _, active, _ in
                    active = true
                }
                .onChanged { value in
                    handleDragChanged(value)
                }
                .onEnded { value in
                    handleDragEnded(value)
                }
        )
    }

    private var restingSelectionFill: Color {
        if colorScheme == .dark {
            return Color.white.opacity(0.14)
        }
        return Color.black.opacity(0.065)
    }

    @ViewBuilder
    private func refractionLensSurface(width: CGFloat, height: CGFloat, up: CGFloat) -> some View {
        let rimTop = colorScheme == .dark ? Color.white.opacity(0.34 * up) : Color.white.opacity(0.88 * up)
        let rimMid = colorScheme == .dark ? Color.white.opacity(0.05 * up) : Color.black.opacity(0.05 * up)
        let rimBottom = colorScheme == .dark ? Color.white.opacity(0.18 * up) : Color.white.opacity(0.55 * up)
        let topSheen = colorScheme == .dark ? Color.white.opacity(0.06 * up) : Color.white.opacity(0.18 * up)

        Capsule(style: .continuous)
            .fill(
                LinearGradient(
                    colors: [topSheen, .clear],
                    startPoint: .top,
                    endPoint: .center
                )
            )
            .frame(width: width, height: height)
            .glassEffect(.clear, in: .capsule)
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [rimTop, rimMid, rimBottom],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.75
                    )
            )
            .shadow(
                color: Color.black.opacity((colorScheme == .dark ? 0.32 : 0.10) * up),
                radius: 10 * up,
                y: 3 * up
            )
            .opacity(Double(up))
    }

    private func iconStrip(filled: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(tabs) { tab in
                let iconSize: CGFloat = tab == .code ? 23 : 22
                let assetName = filled ? tab.dockAssetName : tab.dockLinearAssetName
                let foreground: Color = filled
                    ? ClaudePalette.heroDark
                    : ClaudePalette.mutedInk.opacity(colorScheme == .dark ? 0.72 : 0.70)

                Image(assetName)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: iconSize, height: iconSize)
                    .foregroundStyle(foreground)
                    .modifier(ClaudeDockIconMotion(tab: tab, trigger: triggers[tab, default: 0], reduceMotion: reduceMotion))
                    .frame(width: Self.slotWidth(for: tabs.count), height: Self.barHeight)
            }
        }
        .padding(.horizontal, Self.barHorizontalPadding)
    }

    private func handleDragChanged(_ value: DragGesture.Value) {
        if activeTouchStart == nil {
            activeTouchStart = value.startLocation
            longPressFired = false
            let pressedIdx = controller.press(at: value.location)
            lastHapticOverIndex = pressedIdx
            if let pressedIdx, tabs.indices.contains(pressedIdx) {
                let pressedTab = tabs[pressedIdx]
                if pressedTab == .chat || pressedTab == .projects {
                    longPressTask?.cancel()
                    longPressTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(350))
                        guard !Task.isCancelled, activeTouchStart != nil else { return }
                        longPressFired = true
                        resetTouchTracking()
                        controller.cancelPress(alignTo: selectedIndex)
                        onLongPress(pressedTab)
                    }
                }
            }
        } else if !longPressFired {
            let start = activeTouchStart ?? value.startLocation
            if hypot(value.location.x - start.x, value.location.y - start.y) >= 8 {
                longPressTask?.cancel()
                longPressTask = nil
            }
            let over = controller.move(to: value.location)
            if let over, over != lastHapticOverIndex {
                lastHapticOverIndex = over
                ClaudeHaptics.selection()
            }
        }
    }

    private func handleDragEnded(_ value: DragGesture.Value) {
        let firedMenu = longPressFired
        resetTouchTracking()
        guard !firedMenu else { return }

        let landedIndex = controller.release(choose: true)
        if tabs.indices.contains(landedIndex) {
            onSelect(tabs[landedIndex])
        }
    }

    private func resetTouchTracking() {
        longPressTask?.cancel()
        longPressTask = nil
        activeTouchStart = nil
        longPressFired = false
        lastHapticOverIndex = nil
    }
}

private struct DockIconClip: Shape {
    let lens: CGRect
    let outside: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        if outside { path.addRect(rect) }
        path.addPath(Capsule(style: .continuous).path(in: lens))
        return path
    }
}

private struct ClaudeDockIconKeyframe {
    var scale: CGFloat = 1
    var yOffset: CGFloat = 0
    var rotationDegrees: Double = 0
}

private struct ClaudeDockIconMotion: ViewModifier {
    let tab: ClaudeDockTab
    let trigger: Int
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            content.keyframeAnimator(
                initialValue: ClaudeDockIconKeyframe(),
                trigger: trigger
            ) { content, value in
                content
                    .scaleEffect(value.scale)
                    .offset(y: value.yOffset)
                    .rotationEffect(.degrees(value.rotationDegrees))
            } keyframes: { _ in
                let minScale: CGFloat = switch tab {
                case .chat: 0.84
                case .projects: 0.86
                case .code: 0.80
                case .usage: 0.86
                }
                let peakScale: CGFloat = switch tab {
                case .chat: 1.13
                case .projects: 1.09
                case .code: 1.14
                case .usage: 1.10
                }
                let dropY: CGFloat = switch tab {
                case .chat: 0
                case .projects: 2.5
                case .code: 0
                case .usage: 3.0
                }
                let liftY: CGFloat = switch tab {
                case .chat: 0
                case .projects: -2.5
                case .code: 0
                case .usage: -2.0
                }
                let tiltA: Double = tab == .chat ? -7 : 0
                let tiltB: Double = tab == .chat ? 3.5 : 0

                KeyframeTrack(\.scale) {
                    SpringKeyframe(minScale, duration: 0.08, spring: .snappy)
                    SpringKeyframe(peakScale, duration: 0.16, spring: .bouncy)
                    SpringKeyframe(1.0, duration: 0.22, spring: .smooth)
                }
                KeyframeTrack(\.yOffset) {
                    SpringKeyframe(dropY, duration: 0.08, spring: .snappy)
                    SpringKeyframe(liftY, duration: 0.16, spring: .bouncy)
                    SpringKeyframe(0, duration: 0.22, spring: .smooth)
                }
                KeyframeTrack(\.rotationDegrees) {
                    SpringKeyframe(tiltA, duration: 0.10, spring: .snappy)
                    SpringKeyframe(tiltB, duration: 0.16, spring: .bouncy)
                    SpringKeyframe(0, duration: 0.22, spring: .smooth)
                }
            }
        }
    }
}

// MARK: - 120fps 二阶弹簧液态玻璃透镜状态机

struct LiquidGlassDockFrame: Equatable {
    var lensCenterX: CGFloat = 0
    var lensWidth: CGFloat = LiquidGlassDockBar.restingPillWidth
    var lensGrow: CGFloat = 0
    var lensScaleY: CGFloat = 1
    var up: CGFloat = 0
}

@MainActor
@Observable
final class LiquidGlassDockController {
    private struct Period {
        let response: Double
        let damping: Double
    }

    private struct SpringState {
        var x: Double
        var v: Double = 0
    }

    private struct Slot {
        let centerX: Double
        let width: Double
    }

    private struct HoldState {
        let startIndex: Int
        let from: CGPoint
        var overIndex: Int
        var dragged: Bool
    }

    private enum Constants {
        static let settle = Period(response: 0.36, damping: 0.84)
        static let follow = Period(response: 0.18, damping: 0.85)
        static let size = Period(response: 0.24, damping: 1.0)
        static let lift: Double = 10.0
        static let rise = Period(response: 0.22, damping: 1.0)
        static let fade = Period(response: 0.34, damping: 1.0)
        static let hang: Double = 0.18
        static let near: Double = 8.0
    }

    private(set) var frame = LiquidGlassDockFrame()
    private(set) var isAnimating = false

    @ObservationIgnored private var barWidth: Double = 0
    @ObservationIgnored private var slots: [Slot] = []
    @ObservationIgnored private var selectedIndex: Int = 0
    @ObservationIgnored private var reduceMotion = false
    @ObservationIgnored private var lastTimestamp: Date?

    @ObservationIgnored private var lensX = SpringState(x: 0)
    @ObservationIgnored private var lensW = SpringState(x: Double(LiquidGlassDockBar.restingPillWidth))
    @ObservationIgnored private var goalX: Double = 0
    @ObservationIgnored private var goalW: Double = Double(LiquidGlassDockBar.restingPillWidth)
    @ObservationIgnored private var travelPeriod: Period = Constants.settle

    @ObservationIgnored private var liftSpring = SpringState(x: 0)
    @ObservationIgnored private var clearSpring = SpringState(x: 0)
    @ObservationIgnored private var raised = false
    @ObservationIgnored private var raisedFor: Double = 0
    @ObservationIgnored private var lowering = false
    @ObservationIgnored private var arriving = false

    // 速度与加速度驱动的果冻拉伸（squash & stretch）
    @ObservationIgnored private var flexWidth = SpringState(x: 1)
    @ObservationIgnored private var flexHeight = SpringState(x: 1)
    @ObservationIgnored private var flexDrift = SpringState(x: 0)
    @ObservationIgnored private var flexTargetW: Double = 1
    @ObservationIgnored private var flexTargetH: Double = 1
    @ObservationIgnored private var flexTargetX: Double = 0
    @ObservationIgnored private var flexPeriod = Period(response: 0.42, damping: 0.60)
    @ObservationIgnored private var flexLastAt: Double?
    @ObservationIgnored private var flexSpeed: Double = 0
    @ObservationIgnored private var flexAccel: Double = 0
    @ObservationIgnored private var flexSampled = false
    @ObservationIgnored private var flexSince: Double = 0
    @ObservationIgnored private var bending = false

    @ObservationIgnored private var hold: HoldState?

    func configure(tabCount: Int, selectedIndex: Int, reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        let count = max(1, tabCount)
        let pad = Double(LiquidGlassDockBar.barHorizontalPadding)
        let sw = Double(LiquidGlassDockBar.slotWidth(for: count))
        let pillW = Double(LiquidGlassDockBar.restingPillWidth)
        barWidth = Double(count) * sw + pad * 2
        slots = (0..<count).map { idx in
            Slot(centerX: pad + (Double(idx) + 0.5) * sw, width: pillW)
        }

        let clamped = min(max(0, selectedIndex), count - 1)
        self.selectedIndex = clamped
        if hold == nil {
            rest(at: clamped)
        }
    }

    func syncExternalSelection(_ index: Int, reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        guard hold == nil, slots.indices.contains(index), index != selectedIndex else { return }
        selectedIndex = index
        if reduceMotion {
            rest(at: index)
        } else {
            // 外部切页（如侧边栏切换 Tab）也触发短暂液态玻璃透镜飞跃切换
            travel(to: index, targetX: slots[index].centerX, by: Constants.settle)
            raised = true
            raisedFor = 0
            arriving = abs(lensX.x - goalX) >= Constants.near
            lowering = !arriving
            startAnimation()
        }
    }

    @discardableResult
    func press(at point: CGPoint) -> Int? {
        guard !slots.isEmpty else { return nil }
        let idx = tabIndex(at: Double(point.x)) ?? nearestTabIndex(to: Double(point.x))
        guard slots.indices.contains(idx) else { return nil }

        if reduceMotion {
            hold = HoldState(startIndex: idx, from: point, overIndex: idx, dragged: false)
            return idx
        }

        arriving = false
        lowering = false
        hold = HoldState(startIndex: idx, from: point, overIndex: idx, dragged: false)
        travel(to: idx, targetX: slots[idx].centerX, by: Constants.settle)
        raised = true
        raisedFor = 0
        startAnimation()
        return idx
    }

    @discardableResult
    func move(to point: CGPoint) -> Int? {
        guard var current = hold, !slots.isEmpty else { return nil }
        let way = Double(point.x - current.from.x)
        let next = tabIndex(at: Double(point.x)) ?? nearestTabIndex(to: Double(point.x))
        current.overIndex = next
        if reduceMotion {
            hold = current
            return next
        }
        if abs(way) > 0.5 || current.dragged {
            current.dragged = true
            let minX = slots.first?.centerX ?? 0
            let maxX = slots.last?.centerX ?? barWidth
            let startCenter = slots[current.startIndex].centerX
            let clampedX = clamp(startCenter + way, low: minX, high: max(minX, maxX))
            travel(to: next, targetX: clampedX, by: Constants.follow)
        }
        hold = current
        startAnimation()
        return next
    }

    func release(choose: Bool) -> Int {
        guard let current = hold else { return selectedIndex }
        hold = nil
        if choose, slots.indices.contains(current.overIndex) {
            selectedIndex = current.overIndex
        }
        if reduceMotion {
            rest(at: selectedIndex)
            return selectedIndex
        }
        travel(to: selectedIndex, targetX: slots[selectedIndex].centerX, by: Constants.settle)
        arriving = abs(lensX.x - goalX) >= Constants.near
        lowering = !arriving
        startAnimation()
        return selectedIndex
    }

    func cancelPress(alignTo realSelectedIndex: Int) {
        hold = nil
        if slots.indices.contains(realSelectedIndex) {
            selectedIndex = realSelectedIndex
        }
        if reduceMotion {
            rest(at: selectedIndex)
            return
        }
        guard slots.indices.contains(selectedIndex) else { return }
        travel(to: selectedIndex, targetX: slots[selectedIndex].centerX, by: Constants.settle)
        raised = false
        arriving = false
        lowering = false
        startAnimation()
    }

    func step(at now: Date) {
        guard isAnimating else { return }
        let rawDt = lastTimestamp.map { now.timeIntervalSince($0) } ?? (1.0 / 120.0)
        lastTimestamp = now
        let dt = clamp(rawDt, low: 1.0 / 240.0, high: 1.0 / 24.0)

        let a = stepSpring(&lensX, target: goalX, period: travelPeriod, dt: dt)
        let b = stepSpring(&lensW, target: goalW, period: Constants.size, dt: dt)

        if arriving && abs(lensX.x - goalX) < Constants.near {
            arriving = false
            lowering = true
        }
        raisedFor += dt
        if lowering && raisedFor >= Constants.hang {
            raised = false
            lowering = false
        }

        let c = stepSpring(&liftSpring, target: raised ? 1 : 0, period: Constants.rise, dt: dt, unit: Constants.lift)
        let d = stepSpring(&clearSpring, target: raised ? 1 : 0, period: raised ? Constants.rise : Constants.fade, dt: dt, unit: 2)

        if raised || c || d || bending {
            let targetLensW = goalW + (raised ? Constants.lift : 0)
            let targetLensH = Double(LiquidGlassDockBar.restingPillHeight) + (raised ? Constants.lift : 0)
            bending = stepFlex(dt: dt, x: lensX.x, w: targetLensW, h: targetLensH)
        } else {
            resetFlex()
        }

        frame = LiquidGlassDockFrame(
            lensCenterX: CGFloat(lensX.x + flexDrift.x * flexWidth.x),
            lensWidth: CGFloat((lensW.x + Constants.lift * liftSpring.x) * flexWidth.x),
            lensGrow: CGFloat(Constants.lift * liftSpring.x),
            lensScaleY: CGFloat(flexHeight.x),
            up: CGFloat(clamp(clearSpring.x, low: 0, high: 1))
        )

        let moving = a || b || c || d || bending || arriving || lowering || hold != nil
        if !moving {
            stopAnimation()
        }
    }

    private func rest(at index: Int) {
        guard slots.indices.contains(index) else { return }
        let slot = slots[index]
        lensX = SpringState(x: slot.centerX)
        lensW = SpringState(x: slot.width)
        goalX = slot.centerX
        goalW = slot.width
        liftSpring = SpringState(x: 0)
        clearSpring = SpringState(x: 0)
        raised = false
        raisedFor = 0
        lowering = false
        arriving = false
        resetFlex()
        frame = LiquidGlassDockFrame(
            lensCenterX: CGFloat(slot.centerX),
            lensWidth: CGFloat(slot.width),
            lensGrow: 0,
            lensScaleY: 1,
            up: 0
        )
        stopAnimation()
    }

    private func travel(to index: Int, targetX: Double, by period: Period) {
        guard slots.indices.contains(index) else { return }
        goalX = targetX
        goalW = slots[index].width
        travelPeriod = period
    }

    private func startAnimation() {
        if !isAnimating {
            lastTimestamp = nil
            isAnimating = true
        }
    }

    private func stopAnimation() {
        isAnimating = false
        lastTimestamp = nil
    }

    private func tabIndex(at x: Double) -> Int? {
        guard !slots.isEmpty else { return nil }
        let pad = Double(LiquidGlassDockBar.barHorizontalPadding)
        let sw = Double(LiquidGlassDockBar.slotWidth(for: slots.count))
        let raw = Int(floor((x - pad) / sw))
        guard raw >= 0, raw < slots.count else { return nil }
        return raw
    }

    private func nearestTabIndex(to x: Double) -> Int {
        guard !slots.isEmpty else { return 0 }
        var best = 0
        var bestDist = abs(x - slots[0].centerX)
        for idx in 1..<slots.count {
            let dist = abs(x - slots[idx].centerX)
            if dist < bestDist {
                bestDist = dist
                best = idx
            }
        }
        return best
    }

    private func resetFlex() {
        flexLastAt = nil
        flexSampled = false
        flexSpeed = 0
        flexAccel = 0
        flexSince = 0
        flexWidth = SpringState(x: 1)
        flexHeight = SpringState(x: 1)
        flexDrift = SpringState(x: 0)
        flexTargetW = 1
        flexTargetH = 1
        flexTargetX = 0
        bending = false
    }

    private func stepFlex(dt: Double, x: Double, w: Double, h: Double) -> Bool {
        flexSince += dt
        let drawn = x + flexDrift.x * flexWidth.x
        if flexLastAt == nil || flexSince > 0.05 + 1e-9 {
            flexSampled = false
            flexLastAt = drawn
            flexSpeed = 0
            flexAccel = 0
            flexSince = 0
        } else if flexSince >= 0.4 / 120.0, let prevAt = flexLastAt {
            let next = prevAt + 0.3 * (drawn - prevAt)
            let weight = flexSampled ? 0.3 : 1.0
            let nowSpeed = flexSpeed + weight * ((next - prevAt) / flexSince - flexSpeed)
            flexAccel += weight * ((abs(nowSpeed) - abs(flexSpeed)) / flexSince - flexAccel)
            flexSpeed = nowSpeed
            flexLastAt = next
            flexSampled = true
            flexSince = 0
        }

        let a = stepSpring(&flexWidth, target: flexTargetW, period: flexPeriod, dt: dt, unit: w)
        let b = stepSpring(&flexHeight, target: flexTargetH, period: flexPeriod, dt: dt, unit: h)
        let c = stepSpring(&flexDrift, target: flexTargetX, period: flexPeriod, dt: dt)

        let t = clamp((min(w, h) - 37) / 33, low: 0, high: 1)
        let room = 10 + 90 * t
        let low = 0.90 - 0.12 * t
        let high = 1.08 + 0.04 * t
        let push = abs(flexAccel) < 0.001 ? 0 : flexAccel / (2000 + 500 * t)
        let widest = min(high, 1 + room / max(1, w))
        let thinnest = max(low, 1 - room / max(1, h))
        let sx = softClamp(1 + push * (widest - 1), low: max(low, 1 - room / max(1, w)), high: widest)
        let sy = softClamp(1 + push * (thinnest - 1), low: thinnest, high: min(high, 1 + room / max(1, h)))

        flexTargetW = sx
        flexTargetH = sy
        flexTargetX = (((1 - sx) * w) / 2) * (flexSpeed < -0.001 ? -1 : 1)
        flexPeriod = Period(response: 0.44 + 0.05 * t, damping: 0.58 + 0.30 * t)

        return a || b || c || abs(sx - flexWidth.x) > 1e-4 || abs(sy - flexHeight.x) > 1e-4
    }

    private func stepSpring(
        _ s: inout SpringState,
        target: Double,
        period: Period,
        dt: Double,
        unit: Double = 1
    ) -> Bool {
        let omega = (2 * Double.pi) / max(0.01, period.response)
        let zeta = max(0.01, period.damping)
        let subSteps = 2
        let h = dt / Double(subSteps)
        for _ in 0..<subSteps {
            let force = -omega * omega * (s.x - target) - 2 * zeta * omega * s.v
            s.v += force * h
            s.x += s.v * h
        }
        if abs(s.x - target) * unit < 0.01 && abs(s.v) * unit < 0.2 {
            s.x = target
            s.v = 0
            return false
        }
        return true
    }

    private func clamp(_ value: Double, low: Double, high: Double) -> Double {
        min(high, max(low, value))
    }

    private func softClamp(_ x: Double, low: Double, high: Double) -> Double {
        let edge = clamp(x, low: low, high: high)
        let tail = (high - low) / 3
        guard tail > 0 else { return edge }
        return edge + tail * tanh((0.55 * (x - edge)) / tail)
    }
}
