import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Vision

struct PalmMotionSample: Codable, Sendable {
    let x: Double
    let y: Double
    let scale: Double
    let extensionY: Double
    let fanA: Double
    let fanFX: Double
    let fanArea: Double
    let hasFan: Bool
    let openPalm: Bool
    let fistRatio: Double
}

struct HandPoseResult: Sendable {
    let palm: CGPoint?
    let isFist: Bool
    let motion: PalmMotionSample?
    let landmarks: [CGPoint]
    let timestamp: Double
    var contact: FingerContact?
    var joints: [String:[Double]] = [:]
}

/// Persisted 28-dim linear classifier weights matching `挥掌` `FanProfile` (`wireless-fan-v1.npy`).
struct DeskFanModel: Codable, Sendable {
    let mean: [Double]
    let spread: [Double]
    let weights: [Double]
    let isCustom: Bool
    var lateralLimit: Double? = nil
    var fistLimit: Double? = nil

    func acceptsFist(_ flag: Bool, _ motion: PalmMotionSample) -> Bool {
        flag && motion.fistRatio <= (fistLimit ?? .infinity)
    }

    static let defaultsKey = "desk.fan.v1"

    /// Default weights imported from user's personally calibrated `wireless-fan-v1.npy` (Dec 13).
    static let bundled = DeskFanModel(
        mean: [
            0.9784373, 0.54867363, 0.46115183, 0.33311196, 2.0961502, -0.11945646, 1.9803224,
            0.7602788, -0.16747579, 0.64988925, 8.3310403, -0.56007932, -0.160805, 0.13449881,
            0.4285605, 0.12432432, 1.6259363, -0.010558681, -0.40253189, -0.10666878, 0.13964168,
            0.12432432, 1.3924116, 0.11463845, -0.2457823, 0.036136544, 0.18279149, 0.12432432
        ],
        spread: [
            0.061472324, 0.40032815, 0.24530032, 0.13719117, 0.27198842, 0.48180559, 0.70268787,
            0.43351405, 0.48074924, 0.39964413, 16.960411, 1.3520257, 1.0150156, 1.00945,
            0.39656089, 0.60133628, 4.904967, 1.327282, 1.1318975, 0.39254961, 0.20037768,
            0.60133628, 3.6394055, 1.6704688, 1.1556956, 0.37133505, 0.15430866, 0.60133628
        ],
        weights: [
            0.055708515, -0.15223739, 0.17034582, 0.084720187, -0.051893052, -0.0093540538, 0.034741316,
            0.070186828, -0.012120905, 0.10502431, -0.10907993, 0.14688231, -0.076409737, -0.11411842,
            -0.090768257, 0.064649713, -0.034153716, 0.061558211, 0.00064815777, -0.085879209, 0.090337317,
            0.064649713, -0.063001006, -0.019802765, -0.11633198, -0.10648769, 0.10405825, 0.064649713
        ],
        isCustom: false
    )

    static func load() -> DeskFanModel {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let model = try? JSONDecoder().decode(DeskFanModel.self, from: data),
              model.mean.count == 28, model.spread.count == 28, model.weights.count == 28 else {
            return .bundled
        }
        return model
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    static func resetToBundled() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }

    var directionThreshold: Double { lateralLimit == nil ? 0.33 : 0.22 }

    func score(_ f: [Double]) -> Double {
        guard f.count == 28 else { return 0 }
        if let lateralLimit, f[6] + f[1] > lateralLimit + 0.15 { return 0 }
        var total = 0.0
        for k in 0..<28 {
            let z = max(-3.0, min(3.0, (f[k] - mean[k]) / max(1e-6, spread[k])))
            total += z * weights[k]
        }
        return total
    }

    /// Exact pure-Swift port of `fan.py` `FanProfile.fit`: ridge regression `(A^T A + 15 I) w = A^T y`.
    static func fit(samples: [([Double], Double)], minimum: Int = 5) -> DeskFanModel? {
        let valid = samples.filter { $0.0.count == 28 }
        let posCount = valid.filter { $0.1 > 0 }.count
        let negCount = valid.filter { $0.1 < 0 }.count
        guard posCount >= minimum, negCount >= minimum else { return nil }

        let n = valid.count
        let d = 28
        var mean = [Double](repeating: 0, count: d)
        for (f, _) in valid {
            for j in 0..<d { mean[j] += f[j] }
        }
        for j in 0..<d { mean[j] /= Double(n) }

        var spread = [Double](repeating: 0, count: d)
        for (f, _) in valid {
            for j in 0..<d {
                let diff = f[j] - mean[j]
                spread[j] += diff * diff
            }
        }
        for j in 0..<d { spread[j] = sqrt(spread[j] / Double(n)) + 0.01 }

        // Build normalized & clipped design matrix A (n x d)
        var A = Array(repeating: [Double](repeating: 0, count: d), count: n)
        for i in 0..<n {
            for j in 0..<d {
                A[i][j] = max(-3.0, min(3.0, (valid[i].0[j] - mean[j]) / spread[j]))
            }
        }

        // Normal equations: M = A^T A + 15 I, rhs = A^T y
        var M = Array(repeating: [Double](repeating: 0, count: d), count: d)
        var rhs = [Double](repeating: 0, count: d)
        for j in 0..<d {
            M[j][j] = 15.0
            for i in 0..<n {
                rhs[j] += A[i][j] * valid[i].1
                for k in j..<d {
                    M[j][k] += A[i][j] * A[i][k]
                }
            }
            for k in j..<d { M[k][j] = M[j][k] }
        }

        guard let w = solveLinearSystem(M, rhs) else { return nil }
        return DeskFanModel(mean: mean, spread: spread, weights: w, isCustom: true)
    }

    private static func solveLinearSystem(_ matrix: [[Double]], _ b: [Double]) -> [Double]? {
        let n = b.count
        var a = matrix
        var rhs = b
        for col in 0..<n {
            var pivot = col
            for row in (col + 1)..<n {
                if abs(a[row][col]) > abs(a[pivot][col]) { pivot = row }
            }
            guard abs(a[pivot][col]) > 1e-10 else { return nil }
            if pivot != col {
                a.swapAt(col, pivot)
                rhs.swapAt(col, pivot)
            }
            let div = a[col][col]
            for j in col..<n { a[col][j] /= div }
            rhs[col] /= div
            for row in 0..<n where row != col {
                let factor = a[row][col]
                if abs(factor) > 1e-12 {
                    for j in col..<n { a[row][j] -= factor * a[col][j] }
                    rhs[row] -= factor * rhs[col]
                }
            }
        }
        return rhs
    }
}

/// Fast non-blocking JPEG decoder + asynchronous Apple Vision hand & presence recognizer.
final class DeskVisionHand: @unchecked Sendable {
    private let decodeQueue = DispatchQueue(label: "MacIsle.DeskJPEGDecode", qos: .userInteractive)
    private let visionQueue = DispatchQueue(label: "MacIsle.DeskVisionHand", qos: .userInitiated)
    private let presenceQueue = DispatchQueue(label: "MacIsle.DeskPresence", qos: .utility)
    private let busyLock = NSLock()
    private var visionBusy = false
    private var pendingHand: (CGImage, Bool, Double)?
    private func drainHands() {
        while true {
            busyLock.lock()
            guard let next = pendingHand else {
                visionBusy = false
                busyLock.unlock()
                return
            }
            pendingHand = nil
            busyLock.unlock()
            if ProcessInfo.processInfo.systemUptime - next.2 < 0.06 {
                autoreleasepool { runVision(cgImage: next.0, flipVertical: next.1, timestamp: next.2) }
            }
        }
    }
    private var presenceBusy = false
    private var lastPresenceCheck = 0.0
    private var lastLumaGrid: [UInt8]?
    private var lastFist = false

    var onPreview: ((NSImage, Double) -> Void)?
    var onPose: ((HandPoseResult) -> Void)?
    private var cropIndex = 0
    var onPresence: ((SeatEvidence.Signal, Bool, Double, [Float]?, SeatScene?) -> Void)? // (personDetected, subtleMotion, timestamp, faceVector)

    func process(jpeg: Data, wantPreview: Bool, detectHand: Bool, detectPresence: Bool, matchFace: Bool, fastPresence: Bool = false, flipVertical: Bool) {
        // Fast-path: if neither preview nor hand tracking is needed, skip JPEG decode entirely
        // unless the presence polling interval has actually elapsed (saves ~14 FPS JPEG decodes).
        if !wantPreview && !detectHand {
            guard detectPresence else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let interval = (matchFace || fastPresence) ? 0.80 : 2.0
            busyLock.lock()
            let due = !presenceBusy && (now - lastPresenceCheck >= interval)
            busyLock.unlock()
            guard due else { return }
        }
        decodeQueue.async { [weak self] in
            guard let self else { return }
            guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
            let now = ProcessInfo.processInfo.systemUptime

            if wantPreview {
                let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                self.onPreview?(nsImage, now)
            }

            // Keep just the newest sample while Vision processes the last one.
            self.busyLock.lock()
            self.pendingHand = detectHand ? (cgImage, flipVertical, now) : nil
            let startWorker = detectHand && !self.visionBusy
            if startWorker { self.visionBusy = true }
            self.busyLock.unlock()
            if startWorker {
                self.visionQueue.async { [weak self] in self?.drainHands() }
            }

            // Efficient camera presence check: 0.80s when away/matching face, 2.0s when seated
            if detectPresence {
                self.busyLock.lock()
                let interval = (matchFace || fastPresence) ? 0.80 : 2.0
                let canCheck = !self.presenceBusy && (now - self.lastPresenceCheck >= interval)
                if canCheck {
                    self.presenceBusy = true
                    self.lastPresenceCheck = now
                }
                self.busyLock.unlock()

                if canCheck {
                    self.presenceQueue.async { [weak self] in
                        guard let self else { return }
                        defer {
                            self.busyLock.lock()
                            self.presenceBusy = false
                            self.busyLock.unlock()
                        }
                        self.runPresence(cgImage: cgImage, matchFace: matchFace, flipVertical: flipVertical, timestamp: now)
                    }
                }
            }
        }
    }

    private func runPresence(cgImage: CGImage, matchFace: Bool, flipVertical: Bool, timestamp: Double) {
        let orientation: CGImagePropertyOrientation = flipVertical ? .downMirrored : .up
        let faceReq = VNDetectFaceRectanglesRequest()
        let bodyReq = VNDetectHumanRectanglesRequest()
        // Lift exposure/gamma in dim night lighting so Vision detects face & shoulders reliably
        let handler: VNImageRequestHandler
        if Self.isDarkFrame(cgImage), let lifted = Self.liftLowLight(cgImage, orientation: orientation) {
            handler = VNImageRequestHandler(ciImage: lifted, options: [:])
        } else {
            handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])
        }
        do {
            bodyReq.upperBodyOnly = true
            try handler.perform([faceReq, bodyReq])
            func evidence(_ faces: [VNFaceObservation], _ bodies: [VNHumanObservation],
                          width: Int) -> SeatEvidence.Signal {
                var best = SeatEvidence.Signal.empty
                for face in faces {
                    best = max(best, .rectangle(confidence: face.confidence,
                        pixels: face.boundingBox.width * Double(width), face: true))
                }
                for body in bodies {
                    best = max(best, .rectangle(confidence: body.confidence,
                        pixels: body.boundingBox.width * Double(width), face: false))
                }
                return best
            }
            // Convert Vision bottom-left boxes to the upright grid. Prefer
            // shoulders below the face, excluding the moving head itself.
            func torso(_ faces: [VNFaceObservation], _ bodies: [VNHumanObservation]) -> CGRect? {
                if let f = faces.max(by: { $0.boundingBox.width < $1.boundingBox.width })?.boundingBox {
                    let y = 1 - f.minY
                    if y < 0.90 {
                        return CGRect(x:f.midX - 1.22*f.width,y:y,width:2.44*f.width,height:1.55*f.height)
                    }
                }
                guard let b = bodies.max(by: { $0.boundingBox.width < $1.boundingBox.width })?.boundingBox else { return nil }
                return CGRect(x:b.minX,y:1-b.maxY+0.38*b.height,width:b.width,height:0.54*b.height)
            }
            var region = torso(faceReq.results ?? [],bodyReq.results ?? [])
            var signal = evidence(faceReq.results ?? [], bodyReq.results ?? [], width: cgImage.width)
            // Vision downscales a full scene internally. Retry small subjects at
            // a larger relative scale, rotating overlapping crops across the frame.
            // Never feed partial crops to the identity check.
            if signal == .empty {
                let w = Double(cgImage.width), h = Double(cgImage.height)
                let offset = [0.2, 0.0, 0.4][cropIndex]
                cropIndex = (cropIndex + 1) % 3
                let rect = CGRect(x:w*offset,y:h*0.12,width:w*0.60,height:h*0.76).integral
                if let crop = cgImage.cropping(to:rect) {
                    let faces = VNDetectFaceRectanglesRequest()
                    let bodies = VNDetectHumanRectanglesRequest()
                    bodies.upperBodyOnly = true
                    let retry = VNImageRequestHandler(cgImage:crop, orientation:orientation, options:[:])
                    try retry.perform([faces,bodies])
                    if evidence(faces.results ?? [], bodies.results ?? [], width:crop.width) != .empty {
                        signal = .tentative
                        if let local = torso(faces.results ?? [],bodies.results ?? []) {
                            let top = flipVertical ? h-rect.maxY : rect.minY
                            region = CGRect(x:(rect.minX+local.minX*rect.width)/w,
                                            y:(top+local.minY*rect.height)/h,
                                            width:local.width*rect.width/w,height:local.height*rect.height/h)
                        }
                    }
                }
            }
            let motion = detectSubtleMotion(cgImage)
            let vector = matchFace ? OwnerProfile.vector(cgImage, orientation: orientation, faces: faceReq.results ?? []) : nil
            let w = SeatScene.width, h = SeatScene.height
            var grid = [UInt8](repeating:0,count:w*h)
            let valid = grid.withUnsafeMutableBytes { bytes -> Bool in
                guard let context = CGContext(data:bytes.baseAddress,width:w,height:h,bitsPerComponent:8,
                    bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue)
                    else { return false }
                if flipVertical {
                    context.translateBy(x:0,y:CGFloat(h))
                    context.scaleBy(x:1,y:-1)
                }
                context.interpolationQuality = .medium
                context.draw(cgImage,in:CGRect(x:0,y:0,width:w,height:h))
                return true
            }
            onPresence?(signal, motion, timestamp, vector, valid ? SeatScene(grid:grid,torso:region) : nil)
        } catch {
            // Keep prior state on transient Vision error
        }
    }

    /// Lightweight 16x12 luma delta check (~0.05ms) to detect seated micro-motion in dim evening light
    /// where face/upper-body detectors may temporarily miss. Only maintains an active seat; never wakes an empty desk.
    private func detectSubtleMotion(_ image: CGImage) -> Bool {
        let w = 16, h = 12
        var grid = [UInt8](repeating: 0, count: w * h)
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &grid, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
            space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return false }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        defer { lastLumaGrid = grid }
        guard let prev = lastLumaGrid, prev.count == grid.count else { return false }
        var diffSum = 0
        for i in 0..<grid.count {
            diffSum += abs(Int(grid[i]) - Int(prev[i]))
        }
        let meanDiff = Double(diffSum) / Double(grid.count)
        return meanDiff > 4.2
    }

    private static func isDarkFrame(_ image: CGImage) -> Bool {
        let w = 16, h = 12
        var grid = [UInt8](repeating: 0, count: w * h)
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &grid, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
            space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return false }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let mean = Double(grid.reduce(0) { $0 + Int($1) }) / Double(grid.count)
        return mean < 62
    }

    private static func liftLowLight(_ image: CGImage, orientation: CGImagePropertyOrientation) -> CIImage? {
        let oriented = CIImage(cgImage: image).oriented(orientation)
        guard let gamma = CIFilter(name: "CIGammaAdjust") else { return oriented }
        gamma.setValue(oriented, forKey: kCIInputImageKey)
        gamma.setValue(0.52, forKey: "inputPower")
        let bright = gamma.outputImage ?? oriented
        guard let controls = CIFilter(name: "CIColorControls") else { return bright }
        controls.setValue(bright, forKey: kCIInputImageKey)
        controls.setValue(1.18, forKey: kCIInputContrastKey)
        controls.setValue(0.06, forKey: kCIInputBrightnessKey)
        return controls.outputImage ?? bright
    }

    private static func median(_ values: [Double]) -> Double {
        let s = values.sorted()
        let n = s.count
        guard n > 0 else { return 0 }
        return n % 2 == 1 ? s[n / 2] : 0.5 * (s[n / 2 - 1] + s[n / 2])
    }

    func runVision(cgImage: CGImage, flipVertical: Bool, timestamp: Double) {
        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 2
        let orientation: CGImagePropertyOrientation = flipVertical ? .downMirrored : .up
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])
        do {
            try handler.perform([request])
        } catch {
            onPose?(HandPoseResult(palm: nil, isFist: false, motion: nil, landmarks: [], timestamp: timestamp))
            return
        }

        guard request.results?.count == 1, let obs = request.results?.first,
              let pts = try? obs.recognizedPoints(.all) else {
            lastFist = false
            onPose?(HandPoseResult(palm: nil, isFist: false, motion: nil, landmarks: [], timestamp: timestamp))
            return
        }

        func pt(_ joint: VNHumanHandPoseObservation.JointName, minConf: Float = 0.30) -> CGPoint? {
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
        var contact: FingerContact?
        var fist = false

        // Pinching curls the other three fingers. Detect it independently of
        // the open-palm tracker and the mean fingertip distance used for fists.
        if let w = pt(.wrist, minConf: 0.24),
           let thumb = pt(.thumbTip, minConf: 0.24),
           let index = pt(.indexTip, minConf: 0.24) {
            let width = iMCP.flatMap { i in lMCP.map { dist(i, $0) } }
            let length = pt(.middleMCP, minConf: 0.24).map { dist(w, $0) }
            let unit = max(width ?? 0, length ?? 0)
            if unit >= 0.04 && unit < 0.8 {
                let gap = dist(thumb,index) / unit
                let reach = min(dist(w,index),dist(w,thumb)) / unit
                if gap > 0.34 || (reach >= 0.98 && dist(w,index) >= 1.02 * unit) {
                    contact = FingerContact(x:(thumb.x+index.x)*0.5, gap:gap)
                }
            }
        }

        if let w = wrist, mcps.count >= 3 {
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

            var ratio = 2.0
            if scale > 0.03 && tipDists.count >= 3 && extendedCount == 0 {
                let avgTip = tipDists.reduce(0, +) / Double(tipDists.count)
                ratio = avgTip / scale
                if ratio < 1.05 { fist = true }
                else if ratio < 1.13 && lastFist { fist = true }
            } else {
                if scale > 0.03 && !tipDists.isEmpty {
                    ratio = (tipDists.reduce(0, +) / Double(tipDists.count)) / scale
                }
                fist = false
            }
            if let contact, contact.gap <= 0.23 { fist = false }
            lastFist = fist
            let openPalm = !fist && extendedCount >= 2 && tipDists.count >= 2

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

            if scale >= 0.048 && scale <= 0.78 {
                motion = PalmMotionSample(
                    x: px * aspect,
                    y: py,
                    scale: scale,
                    extensionY: my - w.y,
                    fanA: fanA,
                    fanFX: fanFX,
                    fanArea: fanArea,
                    hasFan: hasFan,
                    openPalm: openPalm,
                    fistRatio: ratio
                )
            }
        }

        onPose?(HandPoseResult(
            palm: palm,
            isFist: fist,
            motion: motion,
            landmarks: allLandmarks,
            timestamp: timestamp,
            contact: contact,
            joints: Dictionary(uniqueKeysWithValues: pts.map { key,p in
                (String(describing:key.rawValue),[Double(p.location.x),1-Double(p.location.y),Double(p.confidence)])
            })
        ))
    }
}

/// 1:1 Swift port of `挥掌` `fan.py` (`FanCycles` + `features` + `usable` + `DeskFanModel`)
/// with in-app calibration support and recoil-suppressed vertical palm swipes.
final class WirelessDouyinEngine {
    enum Direction { case next, previous, playPause }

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

    var model: DeskFanModel
    private var fanBuf: [FanFrame] = []
    private var history: [TransSample] = []
    private var lastSeen = -100.0
    private var cooldownUntil = -100.0
    private var recoilBlockDir: Direction?
    private var recoilBlockUntil = -100.0
    private(set) var lastFanScore: Double = 0
    private(set) var stateLabel = "抖音前台 · 等待手掌"

    init(model: DeskFanModel = .load()) {
        self.model = model
    }

    static var isDouyinFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == DeskPlayback.douyinID
    }

    func reset() {
        fanBuf.removeAll()
        history.removeAll()
        recoilBlockDir = nil
        stateLabel = "抖音前台 · 等待手掌"
    }

    /// Feed a frame and return a completed 28-dim usable fan feature vector (used by both live inference and calibration).
    func captureFanCycle(_ m: PalmMotionSample, nowMs t: Double) -> [Double]? {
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
        return feat
    }

    private func feedFan(_ m: PalmMotionSample, nowMs t: Double) -> Direction? {
        guard let feat = captureFanCycle(m, nowMs: t) else { return nil }
        let score = model.score(feat)
        lastFanScore = score
        if score > model.directionThreshold { return .next }
        if score < -model.directionThreshold { return .previous }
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

    func update(motion: PalmMotionSample?, timeSeconds t: Double) -> Direction? {
        guard let m = motion, m.scale >= 0.035, m.scale <= 0.95 else {
            if t - lastSeen > 0.22 { history.removeAll() }
            if t - lastSeen > 0.44 { fanBuf.removeAll() }
            stateLabel = "抖音前台 · 等待手掌"
            return nil
        }

        if let fanDir = feedFan(m, nowMs: t * 1000.0), t >= cooldownUntil {
            if fanDir == recoilBlockDir && t < recoilBlockUntil {
                return nil
            }
            history.removeAll()
            cooldownUntil = t + 0.50
            recoilBlockDir = (fanDir == .next) ? .previous : .next
            recoilBlockUntil = t + 1.55
            stateLabel = fanDir == .next ? "抖音 · 翻掌下一个" : "抖音 · 翻掌上一个"
            return fanDir
        }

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

        guard history.count >= 3 else { return nil }

        var pathY = 0.0
        var prev = current
        for idx in stride(from: history.count - 2, through: 0, by: -1) {
            let start = history[idx]
            pathY += abs(prev.y - start.y)
            prev = start
            let dt = t - start.t
            guard dt >= 0.065, history.count - idx >= 3 else { continue }

            let dy = current.y - start.y
            let dx = current.x - start.x
            let avgScale = (current.scale + start.scale) * 0.5
            let minTravel = max(0.085, 0.50 * avgScale)

            if abs(dy) >= minTravel &&
               abs(dy) / dt >= 0.45 &&
               abs(dy) >= abs(dx) * 0.90 &&
               abs(dy) >= 0.72 * pathY {
                let dir: Direction = dy < 0 ? .next : .previous
                if dir == recoilBlockDir && t < recoilBlockUntil { continue }
                history.removeAll()
                cooldownUntil = t + 0.50
                recoilBlockDir = (dir == .next) ? .previous : .next
                recoilBlockUntil = t + 1.55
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
        case .next: keyCode = 125
        case .previous: keyCode = 126
        case .playPause: keyCode = 49
        }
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
