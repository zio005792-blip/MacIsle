//
//  IslandPieces.swift
//  MacIsle
//
//  Small reusable building blocks: waveform, rings, album art, transitions.
//

import AppKit
import QuartzCore
import SwiftUI

// MARK: - Waveform

/// Live-activity style equaliser bars rendered as native hardware-composited CALayers
/// driven directly by `NSView.displayLink` (`CADisplayLink`).
///
/// Driving CALayers directly eliminates SwiftUI Canvas diffing/freeze bugs and removes
/// 60-120 fps SwiftUI view-graph / layout overhead completely.
struct IslandWaveform: NSViewRepresentable {
    var color: Color
    var isPlaying: Bool
    var bars: Int = 4
    var barWidth: CGFloat = 2.6
    var spacing: CGFloat = 2.2

    func makeNSView(context: Context) -> WaveformBarNSView {
        WaveformBarNSView(color: color, isPlaying: isPlaying, bars: bars, barWidth: barWidth, spacing: spacing)
    }

    func updateNSView(_ view: WaveformBarNSView, context: Context) {
        view.configure(color: color, isPlaying: isPlaying, bars: bars, barWidth: barWidth, spacing: spacing)
    }
}

@MainActor
final class WaveformBarNSView: NSView {
    private var barCGColor: CGColor
    private var isPlaying: Bool
    private var bars: Int
    private var barWidth: CGFloat
    private var spacing: CGFloat

    private var barLayers: [CALayer] = []
    private var displayed: [CGFloat]
    private var gain: CGFloat
    private var lastTime: CFTimeInterval = 0
    nonisolated(unsafe) private var displayLink: CADisplayLink?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(color: Color, isPlaying: Bool, bars: Int, barWidth: CGFloat, spacing: CGFloat) {
        self.barCGColor = NSColor(color).cgColor
        self.isPlaying = isPlaying
        self.bars = max(1, bars)
        self.barWidth = barWidth
        self.spacing = spacing
        self.gain = isPlaying ? 1 : 0
        self.displayed = Array(repeating: 0.12, count: max(1, bars))
        super.init(frame: .zero)
        wantsLayer = true
        rebuildBarLayersIfNeeded()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        displayLink?.invalidate()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            stopDisplayLink()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        rebuildBarLayersIfNeeded()
        layoutBars(dt: 0)
        updateDisplayLink()
    }

    override func layout() {
        super.layout()
        rebuildBarLayersIfNeeded()
        layoutBars(dt: 0)
    }

    func configure(color: Color, isPlaying: Bool, bars: Int, barWidth: CGFloat, spacing: CGFloat) {
        let newColor = NSColor(color).cgColor
        let count = max(1, bars)
        let colorChanged = newColor != barCGColor
        let geomChanged = count != self.bars || barWidth != self.barWidth || spacing != self.spacing

        self.barCGColor = newColor
        self.isPlaying = isPlaying
        self.bars = count
        self.barWidth = barWidth
        self.spacing = spacing

        if geomChanged {
            if displayed.count != count {
                displayed = Array(repeating: 0.12, count: count)
            }
            rebuildBarLayersIfNeeded()
        }
        if colorChanged || geomChanged {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for bar in barLayers {
                bar.backgroundColor = barCGColor
                bar.cornerRadius = barWidth / 2
            }
            CATransaction.commit()
        }
        if !isPlaying && displayLink == nil {
            layoutBars(dt: 0)
        }
        updateDisplayLink()
    }

    private func rebuildBarLayersIfNeeded() {
        guard let root = layer else { return }
        guard barLayers.count != bars else { return }
        for old in barLayers { old.removeFromSuperlayer() }
        barLayers.removeAll(keepingCapacity: true)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        for _ in 0..<bars {
            let bar = CALayer()
            bar.backgroundColor = barCGColor
            bar.cornerRadius = barWidth / 2
            bar.cornerCurve = .continuous
            bar.contentsScale = scale
            bar.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "backgroundColor": NSNull()]
            root.addSublayer(bar)
            barLayers.append(bar)
        }
        CATransaction.commit()
    }

    private func updateDisplayLink() {
        guard window != nil else {
            stopDisplayLink()
            return
        }
        let settled = !isPlaying && gain <= 0.004 && displayed.allSatisfy { $0 <= 0.13 }
        if isPlaying || !settled {
            if displayLink == nil {
                let link = self.displayLink(target: self, selector: #selector(tick))
                link.add(to: .main, forMode: .common)
                displayLink = link
                lastTime = 0
            }
        } else {
            stopDisplayLink()
        }
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastTime = 0
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        let dt = lastTime > 0 ? min(0.05, max(1.0 / 240.0, now - lastTime)) : (1.0 / 60.0)
        lastTime = now
        layoutBars(dt: dt)

        if !isPlaying && gain <= 0.004 && displayed.allSatisfy({ $0 <= 0.13 }) {
            stopDisplayLink()
        }
    }

    private func layoutBars(dt: Double) {
        guard !barLayers.isEmpty, bounds.width > 0, bounds.height > 0 else { return }

        if dt > 0 {
            let targetGain: CGFloat = isPlaying ? 1 : 0
            let gainRate: CGFloat = isPlaying ? 18 : 10
            gain += (targetGain - gain) * min(1, CGFloat(dt) * gainRate)
            if abs(targetGain - gain) < 0.004 { gain = targetGain }
        }

        let audio = MusicAudioAnalyzer.shared.sample(isPlaying: isPlaying)
        let levels = audio.barLevels(count: bars)
        let beatBoost = audio.beatPulse * 0.34

        let total = CGFloat(bars) * barWidth + CGFloat(bars - 1) * spacing
        var x = (bounds.width - total) / 2

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0..<bars {
            let rawTarget: CGFloat
            if isPlaying {
                let beatWeight: CGFloat = (i == 0 || i == 1) ? 1.0 : 0.45
                let boosted = min(1, levels[i] + beatBoost * beatWeight)
                rawTarget = 0.12 + 0.88 * boosted
            } else {
                rawTarget = 0.12
            }
            let targetAmp = rawTarget * gain + 0.12 * (1 - gain)

            let next: CGFloat
            if dt > 0 {
                let cur = displayed[i]
                let rate: CGFloat = targetAmp > cur ? 95 : 26
                next = cur + (targetAmp - cur) * min(1, CGFloat(dt) * rate)
                displayed[i] = next
            } else {
                next = isPlaying ? targetAmp : 0.12
                displayed[i] = next
            }

            let h = max(barWidth, bounds.height * max(0.12, min(1, next)))
            let y = (bounds.height - h) / 2
            barLayers[i].frame = CGRect(x: x, y: y, width: barWidth, height: h)
            x += barWidth + spacing
        }
        CATransaction.commit()
    }
}

// MARK: - Rings

struct IslandRing: View {
    var progress: Double
    var tint: Color
    var lineWidth: CGFloat = 3

    var body: some View {
        ZStack {
            Circle().stroke(tint.opacity(0.22), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(0.001, min(1, progress)))
                .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
    }
}

// MARK: - Album art

struct IslandAlbumArt: View {
    var image: NSImage
    var size: CGFloat
    var radius: CGFloat
    var dimmed: Bool = false

    var body: some View {
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fill)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
            )
            .saturation(dimmed ? 0.4 : 1)
            .opacity(dimmed ? 0.65 : 1)
    }
}

// MARK: - Compact layout

/// Leading content | camera gap | trailing content, matching the island's "ears".
struct IslandCompactLayout<Leading: View, Trailing: View>: View {
    var size: CGSize
    var sideWidth: CGFloat
    var inset: CGFloat = 0
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 0) {
            leading
                .frame(width: sideWidth - inset, height: size.height, alignment: .center)
            Spacer(minLength: 0)
            trailing
                .frame(width: sideWidth - inset, height: size.height, alignment: .center)
        }
        .padding(.horizontal, inset / 2 + max(3, size.height * 0.14))
        .frame(width: size.width, height: size.height)
    }
}

// MARK: - Transitions

/// Content blurs + scales in as the shape grows, and fades out fast when it shrinks.
struct IslandBlurModifier: ViewModifier {
    var blur: CGFloat
    var scale: CGFloat
    var opacity: Double

    func body(content: Content) -> some View {
        content
            .blur(radius: blur)
            .scaleEffect(scale, anchor: .top)
            .opacity(opacity)
    }
}

extension AnyTransition {
    static var islandContent: AnyTransition {
        .asymmetric(
            insertion: .modifier(
                active: IslandBlurModifier(blur: 4, scale: 0.88, opacity: 0),
                identity: IslandBlurModifier(blur: 0, scale: 1, opacity: 1)
            ).animation(IslandMotion.contentIn),
            removal: .modifier(
                active: IslandBlurModifier(blur: 2, scale: 0.95, opacity: 0),
                identity: IslandBlurModifier(blur: 0, scale: 1, opacity: 1)
            ).animation(IslandMotion.contentOut)
        )
    }

    static var islandPage: AnyTransition {
        .asymmetric(
            insertion: .modifier(
                active: IslandBlurModifier(blur: 6, scale: 0.97, opacity: 0),
                identity: IslandBlurModifier(blur: 0, scale: 1, opacity: 1)
            ).animation(.spring(response: 0.36, dampingFraction: 0.9).delay(0.04)),
            removal: .modifier(
                active: IslandBlurModifier(blur: 6, scale: 1.0, opacity: 0),
                identity: IslandBlurModifier(blur: 0, scale: 1, opacity: 1)
            ).animation(.easeOut(duration: 0.1))
        )
    }
}

// MARK: - Buttons

/// Round glyph button with a soft hover plate and springy press.
struct IslandGlyphButton: View {
    var symbol: String
    var size: CGFloat = 30
    var font: Font = .system(size: 15, weight: .semibold)
    var tint: Color = .white
    var plate: Bool = true
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(font)
                .foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: size, height: size)
                .background(
                    Circle().fill(Color.white.opacity(plate ? (hovering ? 0.16 : 0.08) : (hovering ? 0.1 : 0)))
                )
                .contentShape(Circle())
        }
        .buttonStyle(IslandPressStyle())
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hovering = h } }
    }
}

struct IslandPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.86 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

/// Rounded "platter" used for cards inside the expanded island.
struct IslandCard<Content: View>: View {
    var padding: CGFloat = 10
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.07))
            )
    }
}

extension Color {
    /// Lifts dark album colours so tinted text and bars stay legible on black.
    static func islandTint(_ ns: NSColor) -> Color {
        let c = ns.usingColorSpace(.sRGB) ?? ns
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return Color(hue: Double(h), saturation: Double(min(s, 0.85)), brightness: Double(max(b, 0.78)))
    }
}

extension View {
    /// Gentle "breathing" symbol animation where available.
    @ViewBuilder
    func islandBreathing() -> some View {
        if #available(macOS 15.0, *) {
            self.symbolEffect(.breathe, options: .repeating)
        } else {
            self.symbolEffect(.pulse, options: .repeating)
        }
    }
}
