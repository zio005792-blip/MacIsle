import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Vision

struct PalmMotionSample: Sendable {
    let x: Double          // Normalized x * aspect (image-height units, matching 挥掌 vision.py)
    let y: Double          // Normalized top-left y (0...1)
    let scale: Double      // max(dist(indexMCP, littleMCP), dist(wrist, avgMCP))
    let extensionY: Double // my - wy
    let fanA: Double       // wy - median(tipY)
    let fanFX: Double      // (median(tipX) - wx) * aspect
    let fanArea: Double    // aspect * ((ix - wx)*(ly - wy) - (lx - wx)*(iy - wy))
    let hasFan: Bool
    let openPalm: Bool
}

struct HandPoseResult: Sendable {
    let palm: CGPoint?
    let isFist: Bool
    let motion: PalmMotionSample?
    let landmarks: [CGPoint]
    let timestamp: Double
}

/// Fast non-blocking JPEG decoder + asynchronous Apple Vision hand recognizer.
/// Produces exact `挥掌` `vision.py` + `fan.py` geometry for both wrist-fan and translation gestures.
final class DeskVisionHand: @unchecked Sendable {
    private let decodeQueue = DispatchQueue(label: "MacIsle.DeskJPEGDecode", qos: .userInteractive)
    private let visionQueue = DispatchQueue(label: "MacIsle.DeskVisionHand", qos: .userInitiated)
    private let busyLock = NSLock()
    private var visionBusy = false
    private var lastFist = false

    var onPreview: ((NSImage, Double) -> Void)?
    var onPose: ((HandPoseResult) -> Void)?

    func process(jpeg: Data, wantPreview: Bool, detectHand: Bool, flipVertical: Bool) {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
            let now = ProcessInfo.processInfo.systemUptime

            if wantPreview {
                let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                self.onPreview?(nsImage, now)
            }

            guard detectHand else { return }

            self.busyLock.lock()
            if self.visionBusy {
                self.busyLock.unlock()
                return
            }
            self.visionBusy = true
            self.busyLock.unlock()

            self.visionQueue.async { [weak self] in
                guard let self else { return }
                defer {
                    self.busyLock.lock()
                    self.visionBusy = false
                    self.busyLock.unlock()
                }
                self.runVision(cgImage: cgImage, flipVertical: flipVertical, timestamp: now)
            }
        }
    }

    private static func median(_ values: [Double]) -> Double {
        let s = values.sorted()
        let n = s.count
        guard n > 0 else { return 0 }
        return n % 2 == 1 ? s[n / 2] : 0.5 * (s[n / 2 - 1] + s[n / 2])
    }

    private func runVision(cgImage: CGImage, flipVertical: Bool, timestamp: Double) {
        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 1
        let orientation: CGImagePropertyOrientation = flipVertical ? .downMirrored : .up
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])
        do {
            try handler.perform([request])
        } catch {
            onPose?(HandPoseResult(palm: nil, isFist: false, motion: nil, landmarks: [], timestamp: timestamp))
            return
        }

        guard let obs = request.results?.first,
              let pts = try? obs.recognizedPoints(.all) else {
            lastFist = false
            onPose?(HandPoseResult(palm: nil, isFist: false, motion: nil, landmarks: [], timestamp: timestamp))
            return
        }

        func pt(_ joint: VNHumanHandPoseObservation.JointName, minConf: Float = 0.15) -> CGPoint? {
            guard let p = pts[joint], p.confidence >= minConf else { return nil }
            return CGPoint(x: p.location.x, y: 1.0 - p.location.y)
        }

        let allLandmarks = pts.values.compactMap { p -> CGPoint? in
            guard p.confidence >= 0.18 else { return nil }
            return CGPoint(x: p.location.x, y: 1.0 - p.location.y)
        }

        let aspect = cgImage.height > 0 ? Double(cgImage.width) / Double(cgImage.height) : (4.0 / 3.0)
        func dist(_ a: CGPoint, _ b: CGPoint) -> Double {
            hypot((a.x - b.x) * aspect, a.y - b.y)
        }

        let iMCP = pt(.indexMCP)
        let mMCP = pt(.middleMCP)
        let rMCP = pt(.ringMCP)
        let lMCP = pt(.littleMCP)
        let mcps = [iMCP, mMCP, rMCP, lMCP].compactMap { $0 }
        let wrist = pt(.wrist)

        var palm: CGPoint?
        var motion: PalmMotionSample?
        var fist = lastFist

        if let w = wrist, !mcps.isEmpty {
            let mx = mcps.map(\.x).reduce(0, +) / Double(mcps.count)
            let my = mcps.map(\.y).reduce(0, +) / Double(mcps.count)
            let px = (w.x + mx) * 0.5
            let py = (w.y + my) * 0.5
            palm = CGPoint(x: max(0, min(1, px)), y: max(0, min(1, py)))

            let palmWidth = (iMCP != nil && lMCP != nil) ? dist(iMCP!, lMCP!) : 0.0
            let palmLen = hypot((mx - w.x) * aspect, my - w.y)
            let scale = max(palmWidth, palmLen)

            let fingerPairs: [(VNHumanHandPoseObservation.JointName, VNHumanHandPoseObservation.JointName)] = [
                (.indexPIP, .indexTip), (.middlePIP, .middleTip),
                (.ringPIP, .ringTip), (.littlePIP, .littleTip)
            ]
            var extendedCount = 0
            var tipDists: [Double] = []
            var tips: [CGPoint] = []
            for (pipName, tipName) in fingerPairs {
                if let tip = pt(tipName) {
                    tips.append(tip)
                    let dt = dist(w, tip)
                    tipDists.append(dt)
                    if let pip = pt(pipName), dt > 1.08 * dist(w, pip) {
                        extendedCount += 1
                    }
                }
            }

            // Strict tight-fist check to eliminate false pause triggers during waves/tilts:
            // Require >= 3 visible fingertips, ZERO extended fingers, and tight curl (avgTip/scale < 1.05).
            // Never stick `fist = true` when fingers are blurred or missing.
            if scale > 0.03 && tipDists.count >= 3 && extendedCount == 0 {
                let avgTip = tipDists.reduce(0, +) / Double(tipDists.count)
                let ratio = avgTip / scale
                if ratio < 1.05 { fist = true }
                else if ratio > 1.20 { fist = false }
            } else {
                fist = false
            }
            lastFist = fist
            let openPalm = !fist && (extendedCount >= 1 || tipDists.count < 3)

            // Exact 挥掌 fan.py geometry(points, aspect)
            var fanA = 0.0, fanFX = 0.0, fanArea = 0.0
            var hasFan = false
            if tips.count >= 2, let ix = iMCP?.x, let iy = iMCP?.y, let lx = lMCP?.x, let ly = lMCP?.y {
                let tx = Self.median(tips.map { Double($0.x) })
                let ty = Self.median(tips.map { Double($0.y) })
                fanA = Double(w.y) - ty
                fanFX = (tx - Double(w.x)) * aspect
                fanArea = aspect * ((Double(ix) - Double(w.x)) * (Double(ly) - Double(w.y)) - (Double(lx) - Double(w.x)) * (Double(iy) - Double(w.y)))
                hasFan = true
            }

            if scale >= 0.035 && scale <= 0.95 {
                motion = PalmMotionSample(
                    x: px * aspect,
                    y: py,
                    scale: scale,
                    extensionY: my - w.y,
                    fanA: fanA,
                    fanFX: fanFX,
                    fanArea: fanArea,
                    hasFan: hasFan,
                    openPalm: openPalm
                )
            }
        }

        onPose?(HandPoseResult(
            palm: palm,
            isFist: fist,
            motion: motion,
            landmarks: allLandmarks,
            timestamp: timestamp
        ))
    }
}

/// 1:1 Swift port of `挥掌` `fan.py` (`FanCycles` + `features` + `usable` + user's calibrated `wireless-fan-v1.npy`)
/// combined with scale-normalized vertical translation swipes.
final class WirelessDouyinEngine {
    enum Direction { case next, previous, playPause }

    // User's personally calibrated `wireless-fan-v1.npy` (Dec 13, 3x28 float64 weights)
    private static let fanMean: [Double] = [
        0.9784373, 0.54867363, 0.46115183, 0.33311196, 2.0961502, -0.11945646, 1.9803224,
        0.7602788, -0.16747579, 0.64988925, 8.3310403, -0.56007932, -0.160805, 0.13449881,
        0.4285605, 0.12432432, 1.6259363, -0.010558681, -0.40253189, -0.10666878, 0.13964168,
        0.12432432, 1.3924116, 0.11463845, -0.2457823, 0.036136544, 0.18279149, 0.12432432
    ]
    private static let fanSpread: [Double] = [
        0.061472324, 0.40032815, 0.24530032, 0.13719117, 0.27198842, 0.48180559, 0.70268787,
        0.43351405, 0.48074924, 0.39964413, 16.960411, 1.3520257, 1.0150156, 1.00945,
        0.39656089, 0.60133628, 4.904967, 1.327282, 1.1318975, 0.39254961, 0.20037768,
        0.60133628, 3.6394055, 1.6704688, 1.1556956, 0.37133505, 0.15430866, 0.60133628
    ]
    private static let fanWeights: [Double] = [
        0.055708515, -0.15223739, 0.17034582, 0.084720187, -0.051893052, -0.0093540538, 0.034741316,
        0.070186828, -0.012120905, 0.10502431, -0.10907993, 0.14688231, -0.076409737, -0.11411842,
        -0.090768257, 0.064649713, -0.034153716, 0.061558211, 0.00064815777, -0.085879209, 0.090337317,
        0.064649713, -0.063001006, -0.019802765, -0.11633198, -0.10648769, 0.10405825, 0.064649713
    ]

    private struct FanFrame {
        let t: Double // ms
        let a: Double
        let s: Double
        let fx: Double
        let x: Double
        let y: Double
        let op: Double
        let area: Double
        let ext: Double
    }

    private struct TransSample {
        let t: Double // s
        let x: Double
        let y: Double
        let scale: Double
    }

    private var fanBuf: [FanFrame] = []
    private var history: [TransSample] = []
    private var lastSeen = -100.0
    private var cooldownUntil = -100.0
    private var recoilBlockDir: Direction?
    private var recoilBlockUntil = -100.0
    private(set) var stateLabel = "抖音前台 · 等待手掌"

    init(threshold: Double = 0.44) {}

    static var isDouyinFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.bytedance.douyin.desktop"
    }

    func reset() {
        fanBuf.removeAll()
        history.removeAll()
        recoilBlockDir = nil
        stateLabel = "抖音前台 · 等待手掌"
    }

    // MARK: - Exact 挥掌 fan.py (FanCycles + features + usable + FanProfile.predict)

    private func feedFan(_ m: PalmMotionSample, nowMs t: Double) -> Direction? {
        if let last = fanBuf.last, (t - last.t > 440 || t <= last.t) {
            fanBuf.removeAll()
        }
        guard m.hasFan, m.scale >= 0.038 else { return nil }
        fanBuf.append(FanFrame(
            t: t, a: m.fanA, s: m.scale, fx: m.fanFX, x: m.x, y: m.y,
            op: m.openPalm ? 1.0 : 0.0,
            area: m.fanArea / (m.scale * m.scale),
            ext: m.extensionY
        ))
        while let first = fanBuf.first, t - first.t >= 1700 {
            fanBuf.removeFirst()
        }
        guard fanBuf.count >= 5, m.fanA >= 0.14 else { return nil }
        let n = fanBuf.count
        var i = 0
        for idx in 1..<(n - 2) {
            if fanBuf[idx].a > fanBuf[i].a { i = idx }
        }
        var j = i + 1
        for idx in (i + 2)..<n {
            if fanBuf[idx].a < fanBuf[j].a { j = idx }
        }
        if j == n - 1 || (min(fanBuf[i].a, m.fanA) - fanBuf[j].a) < 0.085 ||
           m.fanA < 0.75 * fanBuf[i].a || (t - fanBuf[i].t) < 200 {
            return nil
        }
        let slice = Array(fanBuf[i..<n])
        let lastFrame = fanBuf[n - 1]
        fanBuf = [lastFrame]

        let feat = Self.extractFanFeatures(slice, splitIdx: j - i)
        guard Self.fanUsable(feat) else { return nil }
        var score = 0.0
        for k in 0..<28 {
            let z = max(-3.0, min(3.0, (feat[k] - Self.fanMean[k]) / Self.fanSpread[k]))
            score += z * Self.fanWeights[k]
        }
        if score > 0.16 { return .next }
        if score < -0.16 { return .previous }
        return nil
    }

    private static func ptp(_ vals: [Double]) -> Double {
        guard let mn = vals.min(), let mx = vals.max() else { return 0 }
        return mx - mn
    }

    private static func median(_ vals: [Double]) -> Double {
        let s = vals.sorted()
        guard !s.isEmpty else { return 0 }
        let n = s.count
        return n % 2 == 1 ? s[n / 2] : 0.5 * (s[n / 2 - 1] + s[n / 2])
    }

    private static func interp(_ x: Double, xp: [Double], fp: [Double]) -> Double {
        guard !xp.isEmpty, xp.count == fp.count else { return 0 }
        if x <= xp[0] { return fp[0] }
        if x >= xp[xp.count - 1] { return fp[fp.count - 1] }
        for idx in 0..<(xp.count - 1) {
            if x >= xp[idx] && x <= xp[idx + 1] {
                let denom = xp[idx + 1] - xp[idx]
                if denom <= 1e-9 { return fp[idx] }
                return fp[idx] + (x - xp[idx]) / denom * (fp[idx + 1] - fp[idx])
            }
        }
        return fp[fp.count - 1]
    }

    private static func extractFanFeatures(_ b: [FanFrame], splitIdx j: Int) -> [Double] {
        let ts = b.map(\.t)
        let a = b.map(\.a)
        let s = b.map(\.s)
        let fx = b.map(\.fx)
        let x = b.map(\.x)
        let y = b.map(\.y)
        let op = b.map(\.op)
        let ext = b.map(\.ext)
        let scale = max(1e-6, median(s))
        let sign0 = b[0].area >= 0 ? 1.0 : -1.0
        let area = b.map { $0.area * sign0 }

        var f: [Double] = [
            op.reduce(0, +) / Double(op.count),
            ptp(x) / scale,
            ptp(y) / scale,
            ptp(s) / scale,
            a[0] / scale,
            a[j] / scale,
            ptp(fx) / scale,
            ptp(area),
            area[j],
            ptp(ext) / scale
        ]

        let series: [[Double]] = [
            a.map { $0 / scale },
            area,
            ext.map { -$0 / scale }
        ]

        for z in series {
            let legsInput: [([Double], [Double])] = [
                (Array(z[0...j]), Array(ts[0...j])),
                (Array(z[j..<z.count].reversed()), Array(ts[j..<ts.count].reversed()).map { -$0 })
            ]
            var legs: [[Double]] = []
            for (v, u) in legsInput {
                let m = v.count
                guard m >= 2 else {
                    legs.append([0, 0, 0, 0, v.first ?? 0, Double(m) / 10.0])
                    continue
                }
                var d = [Double](repeating: 30.0, count: m - 1)
                var speed = [Double](repeating: 0.0, count: m - 1)
                var negDiff = [Double](repeating: 0.0, count: m - 1)
                var peakIdx = 0
                for k in 0..<(m - 1) {
                    d[k] = max(30.0, u[k + 1] - u[k])
                    negDiff[k] = -(v[k + 1] - v[k])
                    speed[k] = negDiff[k] * 1000.0 / d[k]
                    if speed[k] > speed[peakIdx] { peakIdx = k }
                }
                var steps = [Double](repeating: 0.0, count: m)
                var acc = -Double.infinity
                for k in 0..<m {
                    let val = v[0] - v[k]
                    if val > acc { acc = val }
                    steps[k] = acc
                }
                let span = max(0.001, steps[m - 1])
                let mid0 = interp(0.15 * span, xp: steps, fp: u)
                let mid1 = interp(0.85 * span, xp: steps, fp: u)
                let meanV = v.reduce(0, +) / Double(m)
                legs.append([
                    speed[peakIdx],
                    (mid1 - mid0) / 100.0,
                    d[peakIdx] / 100.0,
                    negDiff.max() ?? 0,
                    meanV,
                    Double(m) / 10.0
                ])
            }
            for k in 0..<6 {
                f.append(legs[0][k] - legs[1][k])
            }
        }
        return f
    }

    private static func fanUsable(_ f: [Double]) -> Bool {
        guard f.count >= 7 else { return false }
        let opened = f[0], dx = f[1], dy = f[2], reach = f[4], low = f[5], sweep = f[6]
        return opened >= 0.70 && reach > 1.15 && (reach - low) > 0.85 && sweep > 0.9 && dx < 2.0 && dy < 1.5
    }

    // MARK: - Combined update (FanProfile + Vertical Palm Translation)

    func update(motion: PalmMotionSample?, timeSeconds t: Double) -> Direction? {
        guard let m = motion, m.scale >= 0.035, m.scale <= 0.95 else {
            if t - lastSeen > 0.45 { history.removeAll() }
            stateLabel = "抖音前台 · 等待手掌"
            return nil
        }

        // 1. Check user's calibrated 挥掌 FanProfile (翻掌/甩腕) first!
        if let fanDir = feedFan(m, nowMs: t * 1000.0), t >= cooldownUntil {
            if fanDir == recoilBlockDir && t < recoilBlockUntil {
                return nil
            }
            history.removeAll()
            cooldownUntil = t + 0.65
            recoilBlockDir = (fanDir == .next) ? .previous : .next
            recoilBlockUntil = t + 1.85
            stateLabel = fanDir == .next ? "抖音 · 翻掌下一个" : "抖音 · 翻掌上一个"
            return fanDir
        }

        // 2. Also support direct up/down palm translation swipes
        if t - lastSeen > 0.45 || !m.openPalm {
            history.removeAll()
            lastSeen = t
            stateLabel = m.openPalm ? "抖音前台 · 就绪（翻掌/挥掌）" : "抖音前台 · 请张开手掌"
            return nil
        }
        lastSeen = t

        if t < cooldownUntil {
            stateLabel = "抖音前台 · 冷却中"
            return nil
        }

        let current = TransSample(t: t, x: m.x, y: m.y, scale: m.scale)
        history.append(current)
        history.removeAll { t - $0.t > 0.40 }
        stateLabel = "抖音前台 · 就绪（翻掌/挥掌）"

        guard history.count >= 2 else { return nil }

        var pathY = 0.0
        var prev = current
        for idx in stride(from: history.count - 2, through: 0, by: -1) {
            let start = history[idx]
            pathY += abs(prev.y - start.y)
            prev = start
            let dt = t - start.t
            guard dt >= 0.04 else { continue }

            let dy = current.y - start.y
            let dx = current.x - start.x
            let avgScale = (current.scale + start.scale) * 0.5
            let minTravel = max(0.06, 0.38 * avgScale)

            // Require brisk intentional speed (>= 0.48/s) so slowly relaxing hand back down never triggers
            if abs(dy) >= minTravel &&
               abs(dy) / dt >= 0.48 &&
               abs(dy) >= abs(dx) * 0.45 &&
               abs(dy) >= 0.68 * pathY {
                let dir: Direction = dy < 0 ? .next : .previous
                if dir == recoilBlockDir && t < recoilBlockUntil { continue }
                history.removeAll()
                cooldownUntil = t + 0.65
                recoilBlockDir = (dir == .next) ? .previous : .next
                recoilBlockUntil = t + 1.85
                stateLabel = dir == .next ? "抖音 · 下一个视频" : "抖音 · 上一个视频"
                return dir
            }
        }
        return nil
    }

    static func sendKey(_ direction: Direction) -> (ok: Bool, error: String?) {
        guard isDouyinFrontmost else { return (false, "抖音不在前台") }
        let keyCode: Int
        switch direction {
        case .next: keyCode = 125      // Down arrow
        case .previous: keyCode = 126  // Up arrow
        case .playPause: keyCode = 49  // Spacebar (pause / resume Douyin video)
        }
        // Inside App Sandbox, CGEvent.post is silently dropped by macOS even when AXIsProcessTrusted() is true.
        // Always deliver via System Events AppleScript first (authorized by temporary-exception.apple-events).
        let src = "tell application \"System Events\" to key code \(keyCode)"
        var err: NSDictionary?
        if let script = NSAppleScript(source: src) {
            script.executeAndReturnError(&err)
            if err == nil { return (true, nil) }
            let msg = (err?[NSAppleScript.errorMessage] as? String) ?? "需要自动化/辅助功能权限"
            return (false, msg)
        }
        return (false, "无法调用 System Events")
    }
}
