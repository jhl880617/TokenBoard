import SwiftUI
import UIKit

/// 对齐 X「弹性玻璃折射」底部导航栏的物理弹簧运动学模型与原生 iOS 26 液态玻璃组件。
/// 运动学方程参考 bilalgursen/liquid-glass（MIT License, glass-tab-bar-motion.ts）：
/// - 按下/切换时选中指示器膨胀抬升（+16pt）成为透明凸面玻璃透镜，悬停至接近目标后回落；
/// - 透镜沿运动速度与加速度方向产生弹性拉伸/压缩（squash & stretch）；
/// - 透镜裁剪区域内的图标实时放大 1.16× 并过渡为实心高亮，形成真实折射观感；
/// - 外层液态玻璃胶囊按下微膨、越界拖拉产生果冻弹性形变与回弹。
struct LiquidGlassDockBar: View {
    let tabs: [ClaudeDockTab]
    let selectedTab: ClaudeDockTab?
    let triggers: [ClaudeDockTab: Int]
    let reduceMotion: Bool
    let onSelect: (ClaudeDockTab) -> Void
    let onLongPress: (ClaudeDockTab) -> Void

    static let slotWidth: CGFloat = 72
    static let barHorizontalPadding: CGFloat = 5
    static let barVerticalPadding: CGFloat = 5
    static let barHeight: CGFloat = 56
    static let restingPillHeight: CGFloat = 46

    @State private var controller = LiquidGlassDockController()
    @State private var longPressTask: Task<Void, Never>?
    @State private var activeTouchStart: CGPoint?
    @State private var longPressFired = false
    @State private var lastHapticOverIndex: Int?
    @Environment(\.colorScheme) private var colorScheme

    private var barWidth: CGFloat {
        CGFloat(max(1, tabs.count)) * Self.slotWidth + Self.barHorizontalPadding * 2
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
        .onDisappear {
            longPressTask?.cancel()
            longPressTask = nil
        }
    }

    @ViewBuilder
    private func dockContent(frame: LiquidGlassDockFrame) -> some View {
        let up = reduceMotion ? 0 : frame.up
        let lensWidth = max(44, frame.lensWidth)
        let lensHeight = max(36, (Self.restingPillHeight + frame.lensGrow) * frame.lensScaleY)
        let lensCenterX = frame.lensCenterX
        let magnify = 1.0 + 0.16 * up

        ZStack {
            // 1. 外层悬浮液态玻璃胶囊（iOS 26 原生 Liquid Glass，折射背后页面内容）
            Capsule(style: .continuous)
                .fill(
                    colorScheme == .dark
                        ? Color.white.opacity(0.04)
                        : Color.white.opacity(0.18)
                )
                .frame(width: barWidth, height: Self.barHeight)
                .glassEffect(.regular.interactive(), in: .capsule)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: colorScheme == .dark
                                    ? [Color.white.opacity(0.24), Color.white.opacity(0.06), Color.white.opacity(0.14)]
                                    : [Color.white.opacity(0.85), Color.black.opacity(0.06), Color.white.opacity(0.55)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.75
                        )
                )
                .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? 0.36 : 0.10),
                    radius: 18,
                    y: 7
                )

            // 2. 静止态柔和选中胶囊底（透镜抬起时平滑淡出，让位给清澈折射凸镜）
            if up < 0.995 {
                Capsule(style: .continuous)
                    .fill(restingSelectionFill)
                    .frame(width: lensWidth, height: lensHeight)
                    .position(x: lensCenterX, y: Self.barHeight / 2)
                    .opacity(Double(max(0, 1 - up)))
                    .allowsHitTesting(false)
            }

            // 3. 常规未选中线框图标层
            iconStrip(selectedStyle: false)
                .frame(width: barWidth, height: Self.barHeight)
                .allowsHitTesting(false)

            // 4. 透镜折射层：实心高亮图标在透镜覆盖区域内实时放大 1.16× 并被透镜胶囊精确裁剪
            iconStrip(selectedStyle: true)
                .frame(width: barWidth, height: Self.barHeight)
                .scaleEffect(
                    magnify,
                    anchor: UnitPoint(
                        x: barWidth > 0 ? lensCenterX / barWidth : 0.5,
                        y: 0.5
                    )
                )
                .mask {
                    Capsule(style: .continuous)
                        .frame(width: lensWidth, height: lensHeight)
                        .position(x: lensCenterX, y: Self.barHeight / 2)
                }
                .allowsHitTesting(false)

            // 5. 抬升态清澈液态玻璃凸透镜表面（菲涅耳高光边 + 顶部球面反光 + 悬浮投影）
            if up > 0.005 {
                refractionLensSurface(width: lensWidth, height: lensHeight, up: up)
                    .position(x: lensCenterX, y: Self.barHeight / 2)
                    .allowsHitTesting(false)
            }

            // 6. 无障碍语音按钮层（不拦截拖动，确保 VoiceOver 可逐项点选）
            HStack(spacing: 0) {
                ForEach(tabs) { tab in
                    let isSelected = tab == selectedTab
                    Color.clear
                        .frame(width: Self.slotWidth, height: Self.barHeight)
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
        .scaleEffect(x: frame.barScaleX, y: frame.barScaleY)
        .offset(x: frame.barOffsetX, y: frame.barOffsetY)
        .contentShape(Capsule(style: .continuous).inset(by: -10))
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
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
            return Color.white.opacity(0.15)
        }
        return Color.black.opacity(0.068)
    }

    @ViewBuilder
    private func refractionLensSurface(width: CGFloat, height: CGFloat, up: CGFloat) -> some View {
        let rimTop = colorScheme == .dark ? Color.white.opacity(0.62 * up) : Color.white.opacity(0.95 * up)
        let rimMid = colorScheme == .dark ? Color.white.opacity(0.10 * up) : Color.black.opacity(0.06 * up)
        let rimBottom = colorScheme == .dark ? Color.white.opacity(0.32 * up) : Color.white.opacity(0.75 * up)
        let sheen = colorScheme == .dark ? Color.white.opacity(0.16 * up) : Color.white.opacity(0.38 * up)

        Capsule(style: .continuous)
            .fill(
                LinearGradient(
                    colors: [
                        sheen,
                        Color.clear,
                        colorScheme == .dark ? Color.white.opacity(0.05 * up) : Color.white.opacity(0.14 * up),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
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
                        lineWidth: 1.15
                    )
            )
            .overlay(
                // 透镜顶部柔和内折射高光弧
                Capsule(style: .continuous)
                    .inset(by: 1.2)
                    .stroke(
                        LinearGradient(
                            colors: [
                                Color.white.opacity((colorScheme == .dark ? 0.30 : 0.65) * up),
                                Color.clear,
                            ],
                            startPoint: .top,
                            endPoint: .center
                        ),
                        lineWidth: 1.0
                    )
            )
            .shadow(
                color: Color.black.opacity((colorScheme == .dark ? 0.42 : 0.14) * up),
                radius: 14 * up,
                y: 5 * up
            )
            .opacity(Double(up))
    }

    private func iconStrip(selectedStyle: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(tabs) { tab in
                let iconSize: CGFloat = tab == .code ? 23 : 22
                let assetName = selectedStyle ? tab.dockAssetName : tab.dockLinearAssetName
                let foreground: Color = selectedStyle
                    ? ClaudePalette.heroDark
                    : ClaudePalette.mutedInk.opacity(colorScheme == .dark ? 0.74 : 0.72)

                Image(assetName)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: iconSize, height: iconSize)
                    .foregroundStyle(foreground)
                    .frame(width: Self.slotWidth, height: Self.barHeight)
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
                        controller.cancelPress()
                        onLongPress(pressedTab)
                    }
                }
            }
        } else if !longPressFired {
            let start = activeTouchStart ?? value.startLocation
            let moved = hypot(value.location.x - start.x, value.location.y - start.y)
            if moved >= 8 {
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
        longPressTask?.cancel()
        longPressTask = nil
        let firedMenu = longPressFired
        activeTouchStart = nil
        longPressFired = false
        lastHapticOverIndex = nil
        guard !firedMenu else { return }

        let landedIndex = controller.release(choose: true)
        if tabs.indices.contains(landedIndex) {
            onSelect(tabs[landedIndex])
        }
    }
}

// MARK: - 120fps 二阶弹簧物理状态机

struct LiquidGlassDockFrame: Equatable {
    var barOffsetX: CGFloat = 0
    var barOffsetY: CGFloat = 0
    var barScaleX: CGFloat = 1
    var barScaleY: CGFloat = 1
    var lensCenterX: CGFloat = 0
    var lensWidth: CGFloat = 72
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

    private struct Weight {
        let scale: Double
        let threshold: Double
        let hold: Period
        let release: Period
    }

    private struct HoldState {
        let startIndex: Int
        let from: CGPoint
        var overIndex: Int
        var dragged: Bool
    }

    private enum Constants {
        static let settle = Period(response: 0.40, damping: 0.85)
        static let follow = Period(response: 0.20, damping: 0.85)
        static let size = Period(response: 0.25, damping: 1.0)
        static let lift: Double = 16.0
        static let rise = Period(response: 0.25, damping: 1.0)
        static let fade = Period(response: 0.40, damping: 1.0)
        static let hang: Double = 0.22
        static let near: Double = 8.0
        static let pull: Double = 32.0
    }

    private(set) var frame = LiquidGlassDockFrame()
    private(set) var isAnimating = false

    @ObservationIgnored private var barWidth: Double = 0
    @ObservationIgnored private var barHeight: Double = Double(LiquidGlassDockBar.barHeight)
    @ObservationIgnored private var slots: [Slot] = []
    @ObservationIgnored private var selectedIndex: Int = 0
    @ObservationIgnored private var reduceMotion = false
    @ObservationIgnored private var lastTimestamp: Date?

    // 选区位移与宽度弹簧
    @ObservationIgnored private var lensX = SpringState(x: 0)
    @ObservationIgnored private var lensW = SpringState(x: Double(LiquidGlassDockBar.slotWidth))
    @ObservationIgnored private var goalX: Double = 0
    @ObservationIgnored private var goalW: Double = Double(LiquidGlassDockBar.slotWidth)
    @ObservationIgnored private var travelPeriod: Period = Constants.settle

    // 抬升与通透过渡弹簧
    @ObservationIgnored private var liftSpring = SpringState(x: 0)
    @ObservationIgnored private var clearSpring = SpringState(x: 0)
    @ObservationIgnored private var raised = false
    @ObservationIgnored private var raisedFor: Double = 0
    @ObservationIgnored private var lowering = false
    @ObservationIgnored private var arriving = false

    // 加速度拉伸（squash & stretch）状态
    @ObservationIgnored private var flexWidth = SpringState(x: 1)
    @ObservationIgnored private var flexHeight = SpringState(x: 1)
    @ObservationIgnored private var flexDrift = SpringState(x: 0)
    @ObservationIgnored private var flexTargetW: Double = 1
    @ObservationIgnored private var flexTargetH: Double = 1
    @ObservationIgnored private var flexTargetX: Double = 0
    @ObservationIgnored private var flexPeriod = Period(response: 0.444, damping: 0.56)
    @ObservationIgnored private var flexLastAt: Double?
    @ObservationIgnored private var flexSpeed: Double = 0
    @ObservationIgnored private var flexAccel: Double = 0
    @ObservationIgnored private var flexSampled = false
    @ObservationIgnored private var flexSince: Double = 0
    @ObservationIgnored private var bending = false

    // 外层胶囊果冻按压与拉扯弹簧
    @ObservationIgnored private var weight = Weight(
        scale: 1.04,
        threshold: 6000,
        hold: Period(response: 0.31, damping: 0.625),
        release: Period(response: 0.36, damping: 0.60)
    )
    @ObservationIgnored private var growSpring = SpringState(x: 1)
    @ObservationIgnored private var pullXSpring = SpringState(x: 0)
    @ObservationIgnored private var pullYSpring = SpringState(x: 0)
    @ObservationIgnored private var strainSpring = SpringState(x: 0)
    @ObservationIgnored private var targetGrow: Double = 1
    @ObservationIgnored private var targetPullX: Double = 0
    @ObservationIgnored private var targetPullY: Double = 0
    @ObservationIgnored private var targetStrain: Double = 0

    @ObservationIgnored private var hold: HoldState?

    func configure(tabCount: Int, selectedIndex: Int, reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        let count = max(1, tabCount)
        let pad = Double(LiquidGlassDockBar.barHorizontalPadding)
        let sw = Double(LiquidGlassDockBar.slotWidth)
        barWidth = Double(count) * sw + pad * 2
        barHeight = Double(LiquidGlassDockBar.barHeight)
        slots = (0..<count).map { idx in
            Slot(centerX: pad + (Double(idx) + 0.5) * sw, width: sw)
        }
        weight = computeWeight(w: barWidth, h: barHeight)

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
            travel(to: index, targetX: slots[index].centerX, by: Constants.settle)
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
        updatePull(to: point)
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
        if way != 0 || current.dragged {
            current.dragged = true
            let half = slots[next].width / 2
            let startCenter = slots[current.startIndex].centerX
            let clampedX = clamp(startCenter + way, low: half, high: max(half, barWidth - half))
            travel(to: next, targetX: clampedX, by: Constants.follow)
        }
        hold = current
        updatePull(to: point)
        startAnimation()
        return next
    }

    func release(choose: Bool) -> Int {
        guard let current = hold else { return selectedIndex }
        hold = nil
        targetGrow = 1
        targetPullX = 0
        targetPullY = 0
        targetStrain = 0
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

    func cancelPress() {
        _ = release(choose: false)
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

        let barPeriod = hold != nil ? weight.hold : weight.release
        let e = stepSpring(&growSpring, target: targetGrow, period: barPeriod, dt: dt, unit: barWidth)
        let f = stepSpring(&pullXSpring, target: targetPullX, period: barPeriod, dt: dt)
        let g = stepSpring(&pullYSpring, target: targetPullY, period: barPeriod, dt: dt)
        let h = stepSpring(&strainSpring, target: targetStrain, period: barPeriod, dt: dt, unit: barWidth)

        let sx = max(0.01, growSpring.x + strainSpring.x)
        let sy = max(0.01, growSpring.x - strainSpring.x)

        if raised || c || d || bending {
            let drawnX = barWidth / 2 + pullXSpring.x * sx + (lensX.x - barWidth / 2) * sx
            let targetLensW = goalW + (raised ? Constants.lift : 0)
            let targetLensH = Double(LiquidGlassDockBar.restingPillHeight) + (raised ? Constants.lift : 0)
            bending = stepFlex(dt: dt, x: drawnX, w: targetLensW, h: targetLensH)
        } else {
            resetFlex()
        }

        frame = LiquidGlassDockFrame(
            barOffsetX: CGFloat(pullXSpring.x * sx),
            barOffsetY: CGFloat(pullYSpring.x * sy),
            barScaleX: CGFloat(sx),
            barScaleY: CGFloat(sy),
            lensCenterX: CGFloat(lensX.x + flexDrift.x * flexWidth.x),
            lensWidth: CGFloat((lensW.x + Constants.lift * liftSpring.x) * flexWidth.x),
            lensGrow: CGFloat(Constants.lift * liftSpring.x),
            lensScaleY: CGFloat(flexHeight.x),
            up: CGFloat(clamp(clearSpring.x, low: 0, high: 1))
        )

        let moving = a || b || c || d || e || f || g || h || bending || arriving || lowering || hold != nil
        if !moving {
            isAnimating = false
            lastTimestamp = nil
        }
    }

    // MARK: - Helpers

    private func startAnimation() {
        if !isAnimating {
            lastTimestamp = Date()
            isAnimating = true
        }
    }

    private func rest(at index: Int) {
        let center = slots.indices.contains(index) ? slots[index].centerX : barWidth / 2
        let width = slots.indices.contains(index) ? slots[index].width : Double(LiquidGlassDockBar.slotWidth)
        goalX = center
        goalW = width
        lensX = SpringState(x: center)
        lensW = SpringState(x: width)
        liftSpring = SpringState(x: 0)
        clearSpring = SpringState(x: 0)
        growSpring = SpringState(x: 1)
        pullXSpring = SpringState(x: 0)
        pullYSpring = SpringState(x: 0)
        strainSpring = SpringState(x: 0)
        targetGrow = 1
        targetPullX = 0
        targetPullY = 0
        targetStrain = 0
        raised = false
        lowering = false
        arriving = false
        resetFlex()
        isAnimating = false
        lastTimestamp = nil
        frame = LiquidGlassDockFrame(
            barOffsetX: 0,
            barOffsetY: 0,
            barScaleX: 1,
            barScaleY: 1,
            lensCenterX: CGFloat(center),
            lensWidth: CGFloat(width),
            lensGrow: 0,
            lensScaleY: 1,
            up: 0
        )
    }

    private func travel(to index: Int, targetX: Double, by period: Period) {
        goalX = targetX
        if slots.indices.contains(index) {
            goalW = slots[index].width
        }
        travelPeriod = period
    }

    private func tabIndex(at px: Double) -> Int? {
        func contains(_ slot: Slot) -> Bool {
            px >= slot.centerX - slot.width / 2 && px < slot.centerX + slot.width / 2
        }
        if slots.indices.contains(selectedIndex), contains(slots[selectedIndex]) {
            return selectedIndex
        }
        return slots.firstIndex(where: contains)
    }

    private func nearestTabIndex(to px: Double) -> Int {
        var best = 0
        var bestDist = Double.greatestFiniteMagnitude
        for (idx, slot) in slots.enumerated() {
            let d = abs(slot.centerX - px)
            if d < bestDist {
                bestDist = d
                best = idx
            }
        }
        return best
    }

    private func computeWeight(w: Double, h: Double) -> Weight {
        let long = max(w, h)
        let small = long < 120
        let t = small ? 0 : clamp((min(w, h) - 44) / 116, low: 0, high: 1)
        let s = small ? 0 : clamp((long - 44) / 116, low: 0, high: 1)
        return Weight(
            scale: long > 0 ? 1 + (16 - 12 * t) / long : 1,
            threshold: small ? 2000 : 6000 + 18000 * t,
            hold: Period(response: 0.262 + 0.052 * s, damping: 0.625),
            release: Period(response: 0.4 - 0.04 * s, damping: 0.375 + 0.225 * s)
        )
    }

    private func updatePull(to point: CGPoint) {
        guard let current = hold else { return }
        func along(now: Double, start: Double, length: Double) -> Double {
            let way = now - start
            let inside = clamp(now, low: 0, high: length) - clamp(start, low: 0, high: length)
            let raw = (abs(way) - 0.75 * abs(inside)) / weight.threshold
            let mag = min(Constants.pull / max(1, length), max(0, raw))
            return (way < 0 ? -1 : 1) * mag
        }
        let dx = along(now: Double(point.x), start: Double(current.from.x), length: barWidth)
        let dy = along(now: Double(point.y), start: Double(current.from.y), length: barHeight)
        targetGrow = weight.scale
        targetPullX = dx * barWidth
        targetPullY = dy * barHeight
        targetStrain = abs(dx) - abs(dy)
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
        let low = 0.9 - 0.15 * t
        let high = 1.1 + 0.05 * t
        let push = abs(flexAccel) < 0.001 ? 0 : flexAccel / (2000 + 500 * t)
        let widest = min(high, 1 + room / max(1, w))
        let thinnest = max(low, 1 - room / max(1, h))
        let sx = softClamp(1 + push * (widest - 1), low: max(low, 1 - room / max(1, w)), high: widest)
        let sy = softClamp(1 + push * (thinnest - 1), low: thinnest, high: min(high, 1 + room / max(1, h)))

        flexTargetW = sx
        flexTargetH = sy
        flexTargetX = (((1 - sx) * w) / 2) * (flexSpeed < -0.001 ? -1 : 1)
        flexPeriod = Period(response: 0.444 + 0.056 * t, damping: 0.56 + 0.34 * t)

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
        // 半隐式欧拉分 2 子步，确保 60~120Hz 严格稳定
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
