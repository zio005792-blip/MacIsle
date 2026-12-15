//
//  IslandRootView.swift
//  MacIsle
//
//  Root view of the island window. Decides what to present, morphs the liquid body
//  between presentations and routes hover / click / drag interactions.
//

import Combine
import Defaults
import QuartzCore
import SwiftUI

@MainActor
struct IslandRootView: View {
    @EnvironmentObject private var vm: BoringViewModel
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @ObservedObject private var music = MusicManager.shared
    @ObservedObject private var awake = KeepAwakeManager.shared
    @ObservedObject private var battery = BatteryStatusViewModel.shared
    @ObservedObject private var ui = IslandUIState.shared
    @ObservedObject private var agents = AgentCenter.shared
    @ObservedObject private var shots = ScreenshotShelf.shared
    @ObservedObject private var settings = IslandSettings.shared

    @Namespace private var namespace
    @State private var hovering = false
    @State private var pressed = false
    @State private var hoverTask: Task<Void, Never>?
    @State private var dropDebounce: Task<Void, Never>?
    @State private var pendingTab: IslandTab?
    @State private var hapticTick = false
    /// Dwell bookkeeping for hover-to-open. A reference type, so polling never re-renders the view.
    @State private var dwell = HoverDwell()
    private static let hoverPoll = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    private var metrics: IslandMetrics { IslandMetrics(screenUUID: vm.screenUUID) }

    // MARK: - What to show

    /// Live activities in priority order. The first one owns the island, the second gets the bubble.
    private var activities: [IslandActivity] {
        var list: [IslandActivity] = []
        if agents.needsAttention != nil { list.append(.agent) }
        if agents.needsAttention == nil, agents.primary != nil { list.append(.agent) }
        if coordinator.musicLiveActivityEnabled && (music.isPlaying || !music.isPlayerIdle) { list.append(.music) }
        if awake.isActive { list.append(.keepAwake) }
        return list
    }

    private var presentation: IslandPresentation {
        if vm.notchState == .open { return .expanded(ui.tab) }
        if coordinator.sneakPeek.show, let hud = hudKind(coordinator.sneakPeek.type) { return .hud(hud) }
        if let alert = ui.alert { return .alert(alert) }
        if coordinator.expandingView.show, coordinator.expandingView.type == .battery,
           Defaults[.showPowerStatusNotifications] {
            return .alert(.power(plugged: battery.isPluggedIn))
        }
        if vm.hideOnClosed { return .hidden }
        if let first = activities.first { return .compact(first) }
        return ui.showIdlePill ? .idle : .hidden
    }

    private var bubbleActivity: IslandActivity? {
        guard case .compact = presentation else { return nil }
        return activities.dropFirst().first
    }

    private func hudKind(_ type: SneakContentType) -> IslandHUDKind? {
        switch type {
        case .volume: return .volume
        case .brightness: return .brightness
        case .backlight: return .backlight
        case .mic: return .mic
        default: return nil
        }
    }

    private func animation(for p: IslandPresentation) -> Animation {
        switch p {
        case .expanded: return IslandMotion.open
        case .hidden: return IslandMotion.close
        default: return vm.notchState == .closed ? IslandMotion.morph : IslandMotion.close
        }
    }

    // MARK: - Body

    var body: some View {
        let p = presentation
        let m = metrics
        let size = m.size(for: p)
        let radius = m.cornerRadius(for: p, size: size)
        let bubble = bubbleActivity
        let d = m.bubbleDiameter
        let scale: CGFloat = p.isExpanded ? 1 : (pressed ? 0.97 : (hovering ? 1.03 : 1))

        let geometry = IslandBodyGeometry(
            width: size.width,
            height: size.height,
            radius: radius,
            topGap: m.topGap,
            bubbleRadius: bubble == nil ? 0 : d / 2,
            bubbleGap: bubble == nil ? -d : m.bubbleGap,
            scale: scale,
            flushTop: m.flushTop
        )

        let morphKey = "\(p.key)|\(bubble?.rawValue ?? "-")|\(Int(size.width))x\(Int(size.height))"
        let morphAnimation = animation(for: p)
        let beatActive = music.isPlaying && p != .hidden && settings.beatPulse
        let beatAnchorY: CGFloat = m.flushTop ? 0 : (m.topGap + size.height * scale / 2)

        ZStack(alignment: .top) {
            IslandBodyView(
                geometry: geometry,
                shadowOpacity: p.isExpanded ? 0.55 : (hovering ? 0.28 : 0.0),
                keylineOpacity: p.isExpanded ? 0.10 : 0.07,
                restingBubbleRadius: d / 2,
                camera: ui.showCamera && p != .hidden && !m.flushTop
                    ? (offsetX: m.cameraOffset, centerY: m.topGap + m.compactHeight / 2, diameter: m.cameraDiameter)
                    : nil
            )
            .opacity(p == .hidden ? 0 : 1)

            // Content lives in a window-sized layer clipped by the *same* animatable
            // geometry as the body, so it can never spill outside the shape mid-spring.
            ZStack(alignment: .top) {
                islandContent(p, size: size)
                    .scaleEffect(scale, anchor: .top)
                    .padding(.top, m.topGap)
            }
            .frame(width: IslandMetrics.windowSize.width, height: IslandMetrics.windowSize.height, alignment: .top)
            .clipShape(IslandMainShape(geometry: geometry))
            .contentShape(IslandMainShape(geometry: geometry))
            .allowsHitTesting(p != .hidden)
            .onDrop(of: [.fileURL, .url, .utf8PlainText, .plainText, .data], isTargeted: $vm.dragDetectorTargeting) { providers in
                guard vm.notchState == .closed else { return false }
                vm.dropEvent = true
                ShelfStateViewModel.shared.load(providers)
                return true
            }
            .onHover(perform: handleHover)
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if vm.notchState == .closed && !pressed { withAnimation(IslandMotion.touch) { pressed = true } }
                    }
                    .onEnded { _ in withAnimation(IslandMotion.touch) { pressed = false } }
            )
            .onTapGesture {
                if vm.notchState == .closed { open(to: nil) }
            }
            .contextMenu {
                Button(tr("设置…", "Settings…")) { SettingsWindowController.shared.showWindow() }
                Divider()
                Button(awake.isActive ? tr("关闭防休眠", "Stop Keep Awake") : tr("防休眠", "Awake")) { awake.toggle() }
                Button(tr("截图", "Take Screenshot")) { IslandActions.screenshot() }
                Button(tr("切换深色模式", "Toggle Dark Mode")) { IslandActions.toggleDarkMode() }
                Toggle(tr("显示摄像头", "Show Camera"), isOn: $ui.showCamera)
            }

            if let bubble {
                IslandBubbleContent(activity: bubble, diameter: d)
                    .contentShape(Circle())
                    .onTapGesture { open(to: tab(for: bubble)) }
                    .offset(x: size.width * scale / 2 + m.bubbleGap * scale + d * scale / 2,
                            y: m.topGap + (size.height * scale - d) / 2)
                    .transition(.asymmetric(
                        insertion: .opacity.animation(.easeOut(duration: 0.25).delay(0.12)),
                        removal: .opacity.animation(.easeOut(duration: 0.1))
                    ))
            }

            // Lightweight sibling rim-glow breath (never wraps main content).
            IslandBeatGlowOverlay(
                active: beatActive,
                isExpanded: p.isExpanded,
                intensity: CGFloat(settings.beatIntensity),
                tint: Color.islandTint(music.avgColor),
                geometry: geometry
            )
        }
        .frame(width: IslandMetrics.windowSize.width, height: IslandMetrics.windowSize.height, alignment: .top)
        // One implicit animation for every presentation change (shape, bubble, size) so the
        // body, clip and content always share a single spring. Hover/press use explicit touch springs.
        .animation(morphAnimation, value: morphKey)
        // Drives native-VSync CALayer.transform directly on the hosting view with zero SwiftUI diffing.
        .background(
            IslandBeatLayerDriver(
                active: beatActive,
                isExpanded: p.isExpanded,
                flushTop: m.flushTop,
                pressed: pressed,
                intensity: CGFloat(settings.beatIntensity),
                anchorY: beatAnchorY
            )
            .allowsHitTesting(false)
        )
        .preferredColorScheme(.dark)
        .sensoryFeedback(.alignment, trigger: hapticTick)
        .onChange(of: vm.notchState) { _, state in
            guard state == .open else {
                dwell.armed = false
                IslandPredictor.shared.learn(finalTab: ui.tab)
                ui.showHint(nil)
                return
            }
            let available = IslandTab.available(musicActive: !music.isPlayerIdle || music.isPlaying)
            let dragging = vm.anyDropZoneTargeting || vm.dragDetectorTargeting || coordinator.currentView == .shelf && NSEvent.pressedMouseButtons != 0
            if let pendingTab, available.contains(pendingTab) {
                // Opened from a specific activity / bubble: go exactly there.
                ui.tab = pendingTab
                _ = IslandPredictor.shared.guess(available: available, dragging: dragging)
            } else if ui.alert == .agent {
                ui.tab = .agents
                _ = IslandPredictor.shared.guess(available: available, dragging: dragging)
            } else if ui.alert == .screenshot, available.contains(.shots) {
                ui.tab = .shots
                _ = IslandPredictor.shared.guess(available: available, dragging: dragging)
            } else if IslandSettings.shared.predict {
                let guess = IslandPredictor.shared.guess(available: available, dragging: dragging)
                ui.tab = guess.tab
                // Explain the guess only when it isn't the obvious default.
                ui.showHint(IslandSettings.shared.predictHint && guess.tab != .shots && !guess.reason.isEmpty ? guess.reason : nil)
            } else {
                _ = IslandPredictor.shared.guess(available: available, dragging: dragging)
                if music.isPlaying, available.contains(.media) { ui.tab = .media }
                else if !available.contains(ui.tab) { ui.tab = available.first ?? .shots }
            }
            pendingTab = nil
            ui.dismissAlert()
        }
        .onChange(of: coordinator.currentView) { _, view in
            if view == .shelf && vm.notchState == .open && ui.tab != .shots {
                let guess = IslandPredictor.shared.guess(
                    available: IslandTab.available(musicActive: !music.isPlayerIdle || music.isPlaying), dragging: true)
                ui.tab = guess.tab
                ui.showHint(guess.tab != .shelf ? guess.reason : nil)
            }
        }
        .onChange(of: vm.anyDropZoneTargeting) { _, targeted in
            handleDropTargeting(targeted)
        }
        .onReceive(NotificationCenter.default.publisher(for: .islandRequestClose)) { _ in
            close()
        }
        .onReceive(Self.hoverPoll) { _ in
            pollHoverZone()
        }
        .onAppear {
            if coordinator.helloAnimationRunning { vm.closeHello() }
            // Background services start with the app, not when their card is first shown.
            _ = ClipboardHistory.shared
            _ = AgentCenter.shared
            _ = ScreenshotShelf.shared
            _ = MusicAudioAnalyzer.shared
            #if DEBUG
            IslandDebug.install(vm: vm)
            #endif
        }
    }

    // MARK: - Content

    @ViewBuilder
    private func islandContent(_ p: IslandPresentation, size: CGSize) -> some View {
        let m = metrics
        // On notch screens tall content starts below the physical notch.
        let inset: CGFloat = m.flushTop && size.height > m.compactHeight + 1 ? m.notchInset : 0
        let contentSize = CGSize(width: size.width, height: size.height - inset)
        ZStack(alignment: .top) {
            Group {
                switch p {
                case .expanded:
                    IslandExpandedView(size: contentSize, namespace: namespace)
                        .environmentObject(vm)
                case .hidden, .idle:
                    Color.clear.frame(width: contentSize.width, height: contentSize.height)
                default:
                    IslandCompactContent(presentation: p, size: contentSize, metrics: m, namespace: namespace)
                }
            }
            .id(p.key)
            .transition(.islandContent)
            .padding(.top, inset)
        }
        .frame(width: size.width, height: size.height, alignment: .top)
    }

    // MARK: - Interaction

    private func tab(for activity: IslandActivity) -> IslandTab {
        switch activity {
        case .agent: return .agents
        case .music: return .media
        case .keepAwake, .charging: return .shots
        }
    }

    private func defaultTab() -> IslandTab {
        if ui.alert == .agent { return .agents }
        if let first = activities.first { return tab(for: first) }
        return .shots
    }

    private func open(to tab: IslandTab?) {
        hoverTask?.cancel()
        pendingTab = tab
        pressed = false
        withAnimation(IslandMotion.open) { vm.open() }
    }

    private func close() {
        hoverTask?.cancel()
        guard vm.notchState == .open else { return }
        withAnimation(IslandMotion.close) { vm.close() }
    }

    /// Hover-to-open zone: the resting island scaled to 110 % of its area (√1.1 per side), centred
    /// on it and reaching up to the screen's top edge (screen coordinates).
    private func expandedZone() -> NSRect? {
        guard let window = NSApp.windows.first(where: { $0 is BoringNotchSkyLightWindow && $0.isVisible }) else { return nil }
        let m = metrics
        let resting = presentation == .hidden ? m.size(for: .idle) : m.size(for: presentation)
        let k = (1.1).squareRoot()
        let w = resting.width * k, h = resting.height * k
        let top = window.frame.maxY
        let centerY = top - m.topGap - resting.height / 2
        let bottom = centerY - h / 2
        return NSRect(x: window.frame.midX - w / 2, y: bottom, width: w, height: top - bottom + 2)   // +2: the very top pixel row counts
    }

    /// Polled while closed: open when the pointer rests inside the expanded footprint.
    private func pollHoverZone() {
        // Cheapest test first: nothing to do unless the pointer is near the top of a screen.
        let pointer = NSEvent.mouseLocation
        let nearTop = NSScreen.screens.contains { $0.frame.contains(pointer) && $0.frame.maxY - pointer.y < 260 }
        #if DEBUG
        let faking = IslandDebug.fakeMouse != nil
        #else
        let faking = false
        #endif
        guard nearTop || faking else {
            if dwell.point != nil { dwell.reset() }
            if !dwell.armed { dwell.armed = true }
            return
        }
        guard vm.notchState == .closed, Defaults[.openNotchOnHover], !coordinator.firstLaunch,
              presentation != .hidden, !coordinator.sneakPeek.show,
              NSEvent.pressedMouseButtons == 0, let zone = expandedZone() else {
            #if DEBUG
            if let z = expandedZone() { IslandDebug.lastZone = z }
            #endif
            dwell.reset()
            return
        }
        var p = NSEvent.mouseLocation
        #if DEBUG
        if let fake = IslandDebug.fakeMouse { p = fake }
        #endif
        #if DEBUG
        if IslandDebug.fakeMouse != nil, IslandDebug.lastZone != zone {
            IslandDebug.lastZone = zone
            IslandDebug.log("zone \(zone) presentation=\(presentation.key) windowMidX=\(NSApp.windows.first { $0 is BoringNotchSkyLightWindow }?.frame.midX ?? 0) pointer=\(p)")
        }
        #endif
        guard zone.contains(p) else { dwell.reset(); dwell.armed = true; return }
        // After the island closes, the pointer has to leave the area once before it can re-open.
        guard dwell.armed else { return }
        if let anchor = dwell.point, hypot(p.x - anchor.x, p.y - anchor.y) <= 10 {
            if Date.now.timeIntervalSince(dwell.since) >= max(0.12, Defaults[.minimumHoverDuration]) {
                dwell.reset()
                dwell.armed = false
                open(to: nil)
            }
        } else {
            dwell.point = p          // entered or moved: start waiting again
            dwell.since = .now
        }
    }

    private func handleHover(_ isHovering: Bool) {
        if coordinator.firstLaunch { return }
        hoverTask?.cancel()

        if isHovering {
            if !hovering && vm.notchState == .closed && Defaults[.enableHaptics] { hapticTick.toggle() }
            withAnimation(IslandMotion.touch) { hovering = true }
            // Opening is handled by pollHoverZone (expanded-footprint dwell).
        } else {
            hoverTask = Task {
                try? await Task.sleep(for: .milliseconds(vm.notchState == .open ? 220 : 60))
                guard !Task.isCancelled else { return }
                withAnimation(IslandMotion.touch) {
                    hovering = false
                    pressed = false
                }
                if vm.notchState == .open,
                   !ui.keyboardFocus,
                   !vm.isBatteryPopoverActive,
                   !vm.anyDropZoneTargeting,
                   !SharingStateManager.shared.preventNotchClose {
                    close()
                }
            }
        }
    }

    private func handleDropTargeting(_ targeted: Bool) {
        dropDebounce?.cancel()
        if targeted {
            if vm.notchState == .closed { open(to: nil) }
            return
        }
        dropDebounce = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            if vm.dropEvent {
                vm.dropEvent = false
                return
            }
            if !hovering && !SharingStateManager.shared.preventNotchClose { close() }
        }
    }
}

/// Mutable hover-dwell state that SwiftUI doesn't observe.
final class HoverDwell {
    var point: NSPoint?
    var since = Date.distantFuture
    var armed = true
    func reset() { point = nil }
}

/// Lightweight sibling rim-glow pulse. Only modulates opacity at 30 fps (never re-strokes
/// or wraps the main island view tree), so GPU shadow blur stays cached and nearly free.
private struct IslandBeatGlowOverlay: View {
    var active: Bool
    var isExpanded: Bool
    var intensity: CGFloat
    var tint: Color
    var geometry: IslandBodyGeometry

    var body: some View {
        let shape = IslandBodyShape(geometry: geometry)
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !active)) { context in
            let _ = context.date
            let glow: Double = active
                ? Double(MusicAudioAnalyzer.shared.sample(isPlaying: true).glow * min(1.3, intensity) * (isExpanded ? 0.55 : 1.0))
                : 0
            shape
                .stroke(tint.opacity(0.36), lineWidth: 0.9)
                .shadow(color: tint.opacity(0.55), radius: 10, x: 0, y: 2)
                .opacity(glow > 0.01 ? glow : 0)
        }
        .allowsHitTesting(false)
    }
}

/// Drives native-VSync (120/165 Hz) `CALayer.transform` directly on the island's hosting view
/// via `NSView.displayLink` so drum-beat scale & micro-vibration have near-zero latency and
/// trigger ZERO SwiftUI layout / view-graph invalidations.
private struct IslandBeatLayerDriver: NSViewRepresentable {
    var active: Bool
    var isExpanded: Bool
    var flushTop: Bool
    var pressed: Bool
    var intensity: CGFloat
    var anchorY: CGFloat

    func makeNSView(context: Context) -> BeatDriverNSView {
        BeatDriverNSView()
    }

    func updateNSView(_ view: BeatDriverNSView, context: Context) {
        view.configure(
            active: active,
            isExpanded: isExpanded,
            flushTop: flushTop,
            pressed: pressed,
            intensity: intensity,
            anchorY: anchorY
        )
    }
}

@MainActor
private final class BeatDriverNSView: NSView {
    private var active = false
    private var isExpanded = false
    private var flushTop = false
    private var pressed = false
    private var intensity: CGFloat = 1
    private var anchorY: CGFloat = 18

    private var gain: CGFloat = 0
    private var expandedMix: CGFloat = 0
    private var pressDamp: CGFloat = 1
    private var lastTime: CFTimeInterval = 0

    // Critically-damped physical spring driven by discrete drum-beat impulses.
    private var springPos: CGFloat = 0
    private var springVel: CGFloat = 0
    private var smoothBass: CGFloat = 0
    private var lastBeatCount: UInt64 = 0
    private var hasSeededBeatCount = false
    nonisolated(unsafe) private var displayLink: CADisplayLink?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            stopDisplayLink(resetTransform: true)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDisplayLink()
    }

    deinit {
        displayLink?.invalidate()
    }

    func configure(
        active: Bool,
        isExpanded: Bool,
        flushTop: Bool,
        pressed: Bool,
        intensity: CGFloat,
        anchorY: CGFloat
    ) {
        self.active = active
        self.isExpanded = isExpanded
        self.flushTop = flushTop
        self.pressed = pressed
        self.intensity = intensity
        self.anchorY = anchorY
        if active && gain == 0 && lastTime == 0 {
            gain = 1
            expandedMix = isExpanded ? 1 : 0
        }
        updateDisplayLink()
    }

    private func updateDisplayLink() {
        guard window != nil else {
            stopDisplayLink(resetTransform: true)
            return
        }
        let shouldRun = active || gain > 0.002 || abs(springPos) > 0.002 || abs(springVel) > 0.01
        if shouldRun {
            if displayLink == nil {
                let link = self.displayLink(target: self, selector: #selector(tick))
                link.add(to: .main, forMode: .common)
                displayLink = link
                lastTime = 0
                hasSeededBeatCount = false
            }
        } else {
            stopDisplayLink(resetTransform: true)
        }
    }

    private func stopDisplayLink(resetTransform: Bool) {
        displayLink?.invalidate()
        displayLink = nil
        lastTime = 0
        springPos = 0
        springVel = 0
        smoothBass = 0
        hasSeededBeatCount = false
        if resetTransform, let layer = window?.contentView?.layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.sublayerTransform = CATransform3DIdentity
            CATransaction.commit()
        }
    }

    @objc private func tick() {
        guard let rootView = window?.contentView else { return }
        if !rootView.wantsLayer { rootView.wantsLayer = true }
        guard let layer = rootView.layer else { return }

        let now = CACurrentMediaTime()
        let dt = lastTime > 0 ? min(0.04, max(1.0 / 240.0, now - lastTime)) : (1.0 / 120.0)
        lastTime = now

        let targetGain: CGFloat = active ? 1 : 0
        gain += (targetGain - gain) * min(1, CGFloat(dt) * (active ? 18 : 10))
        if abs(targetGain - gain) < 0.002 { gain = targetGain }

        let targetExp: CGFloat = isExpanded ? 1 : 0
        expandedMix += (targetExp - expandedMix) * min(1, CGFloat(dt) * 10)

        let targetDamp: CGFloat = pressed ? 0.2 : 1.0
        pressDamp += (targetDamp - pressDamp) * min(1, CGFloat(dt) * 18)

        let audio = MusicAudioAnalyzer.shared.sample(isPlaying: active)

        if active {
            if !hasSeededBeatCount {
                lastBeatCount = audio.beatCount
                hasSeededBeatCount = true
            } else if audio.beatCount != lastBeatCount {
                lastBeatCount = audio.beatCount
                // Smooth critically-damped velocity kick: starts moving on frame 0 with zero teleport/snap.
                let strength = max(0.45, min(1.0, audio.beatStrength))
                springVel = min(84, springVel + strength * 64.0)
            }
        }

        // Integrate critically-damped spring (k=680, c=48 => ~35 ms smooth peak ~0.90, ~130 ms settle).
        let subSteps = dt > (1.0 / 90.0) ? 2 : 1
        let h = CGFloat(dt) / CGFloat(subSteps)
        for _ in 0..<subSteps {
            let accel = -680.0 * springPos - 48.0 * springVel
            springVel += accel * h
            springPos += springVel * h
            if springPos < 0 {
                springPos = 0
                if springVel < 0 { springVel = 0 }
            } else if springPos > 1.35 {
                springPos = 1.35
                if springVel > 0 { springVel = 0 }
            }
        }

        // Smooth sub-bass breathing floor for sustained 808s without any jitter.
        let bassTarget: CGFloat = active ? audio.bassEnergy : 0
        smoothBass += (bassTarget - smoothBass) * min(1, CGFloat(dt) * 12)

        if !active && gain <= 0.002 && springPos <= 0.002 && abs(springVel) <= 0.01 && smoothBass <= 0.002 {
            stopDisplayLink(resetTransform: true)
            return
        }

        let eff = gain * intensity * pressDamp

        // Clean speaker-diaphragm radial thump + subtle vertical bass nudge (zero horizontal twitching).
        let scaleAmpX = (0.032 * (1 - expandedMix) + 0.008 * expandedMix) * eff
        let scaleAmpY = (0.048 * (1 - expandedMix) + 0.010 * expandedMix) * eff
        let bassAmpX = (0.007 * (1 - expandedMix) + 0.002 * expandedMix) * eff
        let bassAmpY = (0.010 * (1 - expandedMix) + 0.003 * expandedMix) * eff
        let nudgeY = (0.95 * (1 - expandedMix) + 0.25 * expandedMix) * eff

        let scaleX = 1.0 + springPos * scaleAmpX + smoothBass * bassAmpX
        let scaleY = 1.0 + springPos * scaleAmpY + smoothBass * bassAmpY
        let offsetY = springPos * nudgeY

        // sublayerTransform pivots around root layer's anchorPoint (verified with CALayer.convert)
        // and is NEVER overwritten by AppKit or NSHostingView layout passes.
        let b = layer.bounds
        let ax = b.width * layer.anchorPoint.x
        let ay = b.height * layer.anchorPoint.y
        let px = b.width * 0.5
        let py = layer.isGeometryFlipped ? anchorY : (b.height - anchorY)
        let dx = px - ax
        let dy = py - ay
        let ty = layer.isGeometryFlipped ? offsetY : -offsetY

        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, dx, dy + ty, 0)
        t = CATransform3DScale(t, scaleX, scaleY, 1)
        t = CATransform3DTranslate(t, -dx, -dy, 0)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.sublayerTransform = t
        CATransaction.commit()
    }
}
