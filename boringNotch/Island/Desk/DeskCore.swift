import Foundation
import CoreGraphics

enum LightMode: String, CaseIterable, Codable {
    case album = "专辑律动", spectrum = "频谱", sunset = "日落", tide = "潮汐", still = "常亮"
}

struct DeskOptions: Codable {
    var mode = LightMode.album
    var brightness = 0.38
    var hue = 0.57
    var reverse = false
    var mirror = true
    var flipVertical = true
    var seek = false
    var pinchConfigured = true
    var beacon = ""
    var reference = -59.0
    var awayDelay = 12.0
    var swipeTracks = false
    var fistEnabled = true
    var gestures = false
    var douyinGestures = true
    var radar = false
    var cameraPresence = false
    var ownerOnlyWake = false
    var presenceDelay = 30.0
    var autoConnect = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(LightMode.self, forKey: .mode) ?? .album
        brightness = try c.decodeIfPresent(Double.self, forKey: .brightness) ?? 0.38
        hue = try c.decodeIfPresent(Double.self, forKey: .hue) ?? 0.57
        reverse = try c.decodeIfPresent(Bool.self, forKey: .reverse) ?? false
        mirror = try c.decodeIfPresent(Bool.self, forKey: .mirror) ?? true
        flipVertical = try c.decodeIfPresent(Bool.self, forKey: .flipVertical) ?? true
        // The old open-palm setting does not opt the new pinch gesture into seeking.
        seek = try c.decodeIfPresent(Bool.self, forKey: .pinchConfigured) == true
            ? c.decodeIfPresent(Bool.self, forKey: .seek) ?? false : false
        beacon = try c.decodeIfPresent(String.self, forKey: .beacon) ?? ""
        reference = try c.decodeIfPresent(Double.self, forKey: .reference) ?? -59.0
        awayDelay = try c.decodeIfPresent(Double.self, forKey: .awayDelay) ?? 12.0
        swipeTracks = try c.decodeIfPresent(Bool.self, forKey: .swipeTracks) ?? false
        fistEnabled = try c.decodeIfPresent(Bool.self, forKey: .fistEnabled) ?? true
        gestures = try c.decodeIfPresent(Bool.self, forKey: .gestures) ?? false
        douyinGestures = try c.decodeIfPresent(Bool.self, forKey: .douyinGestures) ?? true
        radar = try c.decodeIfPresent(Bool.self, forKey: .radar) ?? false
        cameraPresence = try c.decodeIfPresent(Bool.self, forKey: .cameraPresence) ?? false
        ownerOnlyWake = try c.decodeIfPresent(Bool.self, forKey: .ownerOnlyWake) ?? false
        presenceDelay = try c.decodeIfPresent(Double.self, forKey: .presenceDelay) ?? 30.0
        autoConnect = try c.decodeIfPresent(Bool.self, forKey: .autoConnect) ?? true
    }
}

enum HandCommand: Equatable {
    case move(Double), skip(Int), pause
}

struct AirControl {
    private var history: [(Double, Double)] = []
    private var lastSeen = -100.0
    private var cooldown = -100.0
    private var fistStart: Double?
    private var openFrames = 0
    private var closedFrames = 0
    private var armed = false
    private var originX = 0.0
    mutating func input(x: Double, fist: Bool, time t: Double, current: Double, swipeTracks: Bool = false) -> HandCommand? {
        guard current.isFinite, t.isFinite, x.isFinite, (0...1).contains(x), t > lastSeen else { return nil }
        if t - lastSeen > 0.34 {
            history.removeAll()
            fistStart = nil
            openFrames = 0
            armed = false
        }
        lastSeen = t
        if fist {
            history.removeAll()
            openFrames = 0
            guard armed else { return nil }
            if fistStart == nil {
                fistStart = t
                originX = x
                closedFrames = 0
            }
            if abs(x - originX) > 0.13 { armed = false; return nil }
            closedFrames += 1
            if closedFrames >= 4, t - (fistStart ?? t) >= 0.45 {
                armed = false
                cooldown = t + 0.75
                return .pause
            }
            return nil
        }
        fistStart = nil
        openFrames += 1
        if openFrames >= 2 { armed = true }
        guard swipeTracks else { history.removeAll(); return nil }
        guard t >= cooldown else { return nil }
        history.append((t,x))
        history.removeAll { t - $0.0 > 0.35 }
        // A flick can start after a long hold. Ignore stationary samples before its onset.
        let flick = history.dropLast(2).first { start, point in
            let delta = abs(x - point)
            let elapsed = t - start
            return elapsed > 0.065 && delta > 0.25 && delta / elapsed > 1.20
        }
        if let (_, historyOrigin) = flick {
            history.removeAll()
            cooldown = t + 0.78
            return .skip(x > (historyOrigin) ? 1 : -1)
        }
        return nil
    }
}

/// A discrete admission check, followed by occupancy alone. USB gaps do not count as absence.
struct SeatVisit {
    private(set) var admitted = false
    private(set) var emptySince: Double?
    private var last = -100.0

    mutating func observe(person: Bool, matched: Bool, time: Double, delay: Double) {
        guard time > last else { return }
        if time - last > 3 { emptySince = nil }
        last = time
        if person {
            emptySince = nil
            if matched { admitted = true }
        } else if admitted {
            if emptySince == nil { emptySince = time }
            if time - (emptySince ?? time) >= delay { self = SeatVisit() }
        }
    }
}

struct FingerContact: Sendable {
    let x: Double
    let gap: Double
}

/// Thumb and forefinger distance in palm units, with separate close/release thresholds.
struct PinchDrag {
    private var origin: Double?
    private var base = 0.0
    private var lastValue = 0.0
    private var started = 0.0
    private var lastSeen = -100.0
    private var released = -100.0
    private var lastX = 0.0
    private(set) var held = false

    mutating func input(_ contact: FingerContact?, time: Double, current: Double) -> Double? {
        if time - lastSeen > 0.26 { release(time) }
        // Never move on missing frames. Preserve the anchor for a single dropped frame.
        if contact == nil && held && time - lastSeen < 0.22 { return nil }
        guard let c = contact, c.x.isFinite, c.gap.isFinite, current.isFinite,
              (0...1).contains(c.x), c.gap <= (origin == nil ? 0.23 : 0.31)
        else { release(time); return nil }
        guard time > lastSeen else { return nil }
        if origin != nil && abs(c.x-lastX) > 0.25 { release(time); return nil }
        lastX = c.x
        lastSeen = time
        guard let anchor = origin else {
            origin = c.x
            started = time
            base = current
            lastValue = current
            return nil
        }
        guard time - started >= 0.055 else { return nil }
        held = true
        let distance = c.x - anchor
        let shift = max(0, abs(distance) - 0.016) * (distance < 0 ? -1.65 : 1.65)
        let target = max(0,min(1,base+shift))
        let delta = target - lastValue
        guard abs(delta) > 0.013 else { return nil }
        lastValue += min(0.12,max(-0.12,delta * 0.80))
        if abs(target-lastValue) < 0.014 { lastValue = target }
        return lastValue
    }

    mutating func release(_ time: Double) {
        if origin != nil { released = time }
        origin = nil
        held = false
    }

    func reservesInput(at time: Double) -> Bool {
        (origin != nil && time - lastSeen < 0.26) || time - released < 0.14
    }
}

struct DeskRadar {
    enum State: String { case unknown = "等待信号", near = "已靠近", away = "已离开" }
    private(set) var state = State.unknown
    private(set) var filtered: Double?
    private(set) var meters: Double?
    private(set) var trace = [Double]()
    private var covariance = 12.0
    private var last = -100.0
    private var nearSince: Double?
    private var farSince: Double?
    private(set) var remaining: Double?

    mutating func expire(_ t: Double) {
        if t - last > 2 {
            nearSince = nil
            farSince = nil
            remaining = nil
        }
        if t - last > 5 && filtered != nil { self = DeskRadar() }
    }

    // Only a continuous series of valid measurements after arrival can arm departure.
    mutating func sample(_ db: Double, time t: Double, reference: Double, delay: Double) -> Bool {
        guard (-105 ... -15).contains(db), t > last else { return false }
        expire(t)
        last = t
        let predicted = covariance + 2
        let gain = predicted / (predicted + 16)
        covariance = (1-gain)*predicted
        let estimate = (filtered ?? db) + gain * (db - (filtered ?? db))
        filtered = estimate
        trace.append(estimate)
        if trace.count > 45 { trace.removeFirst() }
        let d = pow(10, (reference-estimate)/22)
        meters = d
        if d <= 1 {
            if nearSince == nil { nearSince = t }
            if t - (nearSince ?? t) >= 1.5 { state = .near }
        } else { nearSince = nil }
        if state == .near && d >= 3 && db < reference - 9 {
            if farSince == nil { farSince = t }
            remaining = max(0,delay-(t-(farSince ?? t)))
            if remaining == 0 {
                state = .away
                remaining = nil
                farSince = nil
                return true
            }
        } else { farSince = nil; remaining = nil }
        return false
    }
}

struct Glow: Equatable, Sendable {
    var r, g, b: Double
    static let black = Glow(r:0,g:0,b:0)
    static func hue(_ h: Double, saturation s: Double = 0.97, value v: Double = 1.0) -> Glow {
        let k = (h - floor(h)) * 6
        func channel(_ i: Double) -> Double {
            let c = max(0, min(1, abs((k + i).truncatingRemainder(dividingBy: 6) - 3) - 1))
            return v * (1 - s * (1 - c))
        }
        return Glow(r: channel(0), g: channel(4), b: channel(2))
    }
    var hsv: (h: Double, s: Double, v: Double) {
        let mx = max(r, max(g, b))
        let mn = min(r, min(g, b))
        let d = mx - mn
        let s = mx > 1e-6 ? d / mx : 0
        var h = 0.0
        if d > 1e-6 {
            if mx == r { h = ((g - b) / d).truncatingRemainder(dividingBy: 6) }
            else if mx == g { h = (b - r) / d + 2 }
            else { h = (r - g) / d + 4 }
            h /= 6
            if h < 0 { h += 1 }
        }
        return (h, s, mx)
    }
    /// Boost saturation & normalize value so album cover hues look vivid and bright on WS2812B LEDs.
    var vividAlbum: Glow {
        let (h, s, v) = hsv
        if v < 0.01 { return .black }
        if s < 0.08 { return Glow(r: 1.0, g: 0.90, b: 0.78) }
        let boostedS = min(1.0, max(0.88, s * 1.4))
        return Glow.hue(h, saturation: boostedS, value: 1.0)
    }
    func shiftedHue(_ delta: Double, saturation sOverride: Double? = nil) -> Glow {
        let (h, s, v) = hsv
        if v < 0.01 { return .black }
        if s < 0.08 { return Glow(r: 1.0, g: 0.82, b: 0.62) }
        return Glow.hue(h + delta, saturation: sOverride ?? min(1.0, max(0.88, s)), value: 1.0)
    }
    func dim(_ f: Double) -> Glow {
        Glow(r:r*f,g:g*f,b:b*f)
    }
    func blend(_ other: Glow, _ f: Double) -> Glow {
        Glow(r:r+(other.r-r)*f, g:g+(other.g-g)*f, b:b+(other.b-b)*f)
    }
    var bytes: [UInt8] {
        [r,g,b].map { UInt8(max(0,min(255,($0*255).rounded()))) }
    }
}

enum DeskPlayback: Equatable {
    case douyin, music
    static let douyinID = "com.bytedance.douyin.desktop"

    static func target(front: Bool, global: Bool, video: Bool) -> Self? {
        if front { return video ? .douyin : nil }
        return global ? .music : nil
    }

    static func musicApp(current: String?, running: Set<String>) -> String? {
        let supported = ["com.apple.Music", "com.spotify.client"]
        if let current, supported.contains(current), running.contains(current) { return current }
        if current == nil || current?.hasPrefix(douyinID) == true {
            let candidates = supported.filter(running.contains)
            return candidates.count == 1 ? candidates.first : nil
        }
        return nil
    }
}

struct LightEngine {
    var palette = [Glow]()
    var colorStep = 0
    private var rotationAt = -100.0
    private var previousStep = 0
    mutating func strike(time: Double, strength: Double) {
        pulse = time
        pulseStrength = min(1,max(0,strength))
        guard time - rotationAt >= 0.58 else { return }
        rotationAt = time
        previousStep = colorStep
        colorStep = (colorStep + 1) % max(2,palette.count)
    }
    var feedbackAt = -100.0
    var feedbackSource = DeskPlayback.music
    // A palm observation has no write access to the LED overlay.
    private var adjustmentPosition = 0.5
    private var adjustmentTime = -Double.infinity
    mutating func showAdjustment(_ value: Double, at time: Double) {
        guard (0...1).contains(value), time.isFinite else { return }
        adjustmentPosition = value
        adjustmentTime = time
    }
    mutating func clearAdjustment() { adjustmentTime = -Double.infinity }
    func adjusting(at time: Double) -> Bool {
        (0..<0.36).contains(time - adjustmentTime)
    }
    var meteor = -100.0
    var direction = 1
    var pulse = -100.0
    var pulseStrength = 0.8
    var flowPhase = 0.0
    var collapse = -100.0
    var welcomeAt = -100.0
    var presenceLevel = 1.0   // Smooth 0...1 curtain & fade envelope for silky presence wake/sleep
    var dark = false

    private func smoothBand(at distance: Double, bands: [Double]) -> Double {
        guard !bands.isEmpty else { return 0 }
        if bands.count == 1 { return bands[0] }
        let pos = max(0, min(1, distance)) * Double(bands.count - 1)
        let lo = Int(floor(pos))
        let hi = min(bands.count - 1, lo + 1)
        let frac = pos - Double(lo)
        return bands[lo] * (1 - frac) + bands[hi] * frac
    }

    func render(_ options: DeskOptions, time t: Double, album: Glow, beat: Double, bands: [Double]) -> [Glow] {
        let main = Glow.hue(options.hue)
        let albumPrimary = album.vividAlbum
        let colors = palette.isEmpty ? [album] : palette
        let ageOfHit = max(0,t-pulse)
        let progress = min(1,max(0,(t-rotationAt)/0.48))
        let mix = progress * progress * (3 - 2 * progress)
        let envelope = pulseStrength * (1 - exp(-ageOfHit * 24)) * exp(-ageOfHit * 5)
        let hasAudio = !bands.isEmpty || beat > 0.01
        let phase = flowPhase == 0 ? t * 0.9 : flowPhase

        var lights: [Glow] = []
        lights.reserveCapacity(60)
        for i in 0..<60 {
            let x = Double(i)/59
            let slowWave = 0.5 + 0.5 * sin(x * 4.2 - phase)
            let distance = abs(x - 0.5) * 2
            let band = smoothBand(at: distance, bands: bands)
            var color: Glow
            switch options.mode {
            case .album:
                // Broad fields preserve the actual cover colors. On each
                // onset the next color takes center and two fronts run outward.
                let zone = Int(distance * Double(colors.count) * 0.99)
                let idx = (zone + colorStep) % colors.count
                let old = colors[(zone + previousStep) % colors.count]
                let field = old.blend(colors[idx],mix)
                let ripple = exp(-16 * pow(distance - ageOfHit * 2.5,2))
                let base = 0.54 + 0.08 * band + 0.025 * slowWave
                color = field.dim(base + envelope * (0.035 + 0.22 * ripple))
            case .spectrum:
                let baseHue = hasAudio ? albumPrimary.hsv.h : options.hue
                let specColor = Glow.hue(baseHue + 0.22 * distance, saturation: 0.95, value: 1.0)
                // Comfortable floor (0.42) so spectrum flows smoothly without harsh dark-to-bright strobing.
                let level = hasAudio ? (0.42 + 0.58 * band) : (0.52 + 0.22 * slowWave)
                color = specColor.dim(level)
            case .sunset:
                color = Glow.hue(0.95 + 0.14 * slowWave, saturation: 0.96, value: 1.0)
            case .tide:
                color = Glow.hue(0.48 + 0.18 * slowWave, saturation: 0.95, value: 1.0).dim(0.65 + 0.35 * slowWave)
            case .still:
                color = main
            }
            if adjusting(at:t) {
                let fade = min(1, (0.36 - (t - adjustmentTime)) / 0.20)
                let intensity = exp(-abs(x - adjustmentPosition) * 24) * fade
                color = color.blend(Glow(r: 1, g: 1, b: 1), intensity)
            }
            if t - meteor < 0.72 {
                let d = (t - meteor) * 2.2 - (direction > 0 ? x : 1 - x)
                if d >= 0 { color = color.blend(Glow(r: 0.65, g: 1, b: 1), exp(-7 * d)) }
            }
            // Two displaced fronts, with a slower aurora behind their gold edge.
            let age = t - welcomeAt
            if !dark && age >= 0 && age < 2.6 {
                let u = age / 2.6
                let sweep = 1.28 * (1 - pow(1 - u, 2.4))
                let edge = exp(-65 * pow(distance - sweep, 2))
                let echo = exp(-25 * pow(distance - sweep + 0.34, 2))
                let veil = 0.5 + 0.5 * sin(12 * x - 8 * u + sin(x * 9 + u * 5))
                let hue = 0.49 + 0.29 * veil + 0.08 * u
                let aurora = Glow.hue(hue).dim(0.34 + echo * 0.6)
                let glow = aurora.blend(Glow(r:1, g:0.83, b:0.53), edge * 0.96)
                let mix = min(1, age * 5) * (1 - u*u*(3-2*u))
                color = color.blend(glow, mix)
            }
            let feedback = (t - feedbackAt) / 0.65
            if !dark && feedback >= 0 && feedback < 1 {
                let front = 1.16 * (1 - pow(1 - feedback, 2))
                let amount = 0.85 * sin(.pi * feedback) * exp(-24 * pow(distance - front, 2))
                let tint = feedbackSource == .music ? Glow(r: 1,g: 0.75,b: 0.32) : Glow(r: 0.32,g: 1,b: 0.96)
                color = color.blend(tint, amount)
            }
            if dark {
                // Soft feathered center-inward curtain fade (no harsh pixel chop)
                let p = min(1.0, max(0.0, (t - collapse) / 0.85))
                let ease = 1.0 - p * p * (3.0 - 2.0 * p) // smoothstep 1 -> 0
                let edge = max(0.0, min(1.0, (ease * 1.15 - distance) * 3.5))
                color = color.dim(edge * ease)
            } else if presenceLevel < 0.999 {
                // Soft feathered center-outward curtain bloom on return
                let ease = presenceLevel * presenceLevel * (3.0 - 2.0 * presenceLevel)
                let edge = max(0.0, min(1.0, (ease * 1.34 - distance) * 3.2))
                color = color.dim(edge * ease)
            }
            lights.append(color.dim(options.brightness))
        }
        return options.reverse ? Array(lights.reversed()) : lights
    }
}

enum DeskWire {
    static func address(_ raw: String) -> [UInt8]? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { !":- ".contains($0) }.uppercased()
        guard s.utf8.count == 12, s.allSatisfy({ $0.isHexDigit }) else { return nil }
        var a: [UInt8] = []
        for i in stride(from:0,to:12,by:2) {
            guard let v = UInt8(s.dropFirst(i).prefix(2),radix:16) else { return nil }
            a.append(v)
        }
        guard Set(a) != [0], Set(a) != [255] else { return nil }
        return a
    }
    static func frame(_ lights: [Glow], beacon: [UInt8]?, sequence: UInt8) -> Data {
        precondition(lights.count == 60)
        var data = Data([77,73,1,sequence,beacon == nil ? 0 : 1])
        data.append(contentsOf:beacon ?? Array(repeating:0,count:6))
        for light in lights { data.append(contentsOf:light.bytes) }
        return data
    }
}

struct DeskReply {
    let sequence: UInt8
    let rssi: Int?
    let flags: UInt8?
    let ledFPS: Int?
    init?(_ data: Data) {
        guard [5,6,7].contains(data.count), data.prefix(3) == Data([77,73,1]) else { return nil }
        let bytes = Array(data)
        sequence = bytes[3]
        let db = Int(Int8(bitPattern:bytes[4]))
        rssi = (-105 ... -15).contains(db) ? db : nil
        flags = bytes.count >= 6 ? bytes[5] : nil
        ledFPS = bytes.count == 7 ? Int(bytes[6]) : nil
    }
}

/// Weak detections need corroboration. Motion is only a short bridge after
/// visual confirmation and cannot keep an empty chair alive indefinitely.
struct SeatEvidence {
    enum Signal: Int, Comparable, Sendable {
        case empty, tentative, clear
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

        static func rectangle(confidence: Float, pixels: Double, face: Bool) -> Self {
            guard confidence >= 0.18, pixels >= (face ? 9 : 22) else { return .empty }
            return confidence >= 0.58 && pixels >= (face ? 26 : 48) ? .clear : .tentative
        }
    }

    private var previous = -100.0
    private var lastWeak = -100.0
    private var lastVisual = -100.0
    private var misses = 0
    private var anchor: SeatScene?

    mutating func sample(_ signal: Signal, at t: Double, seated: Bool,
                         activity: Bool, motion: Bool, scene: SeatScene? = nil) -> Bool? {
        guard t.isFinite, t > previous else { return nil }
        if t - previous > 3 { self = SeatEvidence() }
        previous = t
        if !seated { anchor = nil }
        let consistent = signal == .tentative && t - lastWeak <= 3.2
        if signal == .tentative { lastWeak = t }
        if signal == .clear || consistent {
            if let scene, scene.torso != nil { anchor = scene }
            lastVisual = t
            misses = 0
            return true
        }
        // A match only maintains this visit. Never learn a new template
        // from an inferred match, which could drift to the empty chair.
        if seated, let scene, let anchor, anchor.resembles(scene) {
            misses = 0
            return true
        }
        if seated && (activity || (motion && t - lastVisual <= 3)) {
            misses = 0
            return true
        }
        misses += 1
        // Withhold the first negative frame, including isolated weak guesses.
        return misses < 2 ? nil : false
    }
}

/// In-memory appearance of the seated torso. The rectangle is normalized,
/// top-left origin. No face vectors or camera images are saved to disk.
struct SeatScene: Sendable {
    static let width = 64, height = 48
    let grid: [UInt8]
    let torso: CGRect?

    func resembles(_ current: SeatScene) -> Bool {
        let w = Self.width, h = Self.height
        guard grid.count == w*h, current.grid.count == grid.count, let box = torso else { return false }
        let rect = box.intersection(CGRect(x:0,y:0,width:1,height:1))
        guard rect.width >= 0.07, rect.height >= 0.09 else { return false }
        let x0 = max(2, Int(rect.minX * Double(w)))
        let y0 = max(1, Int(rect.minY * Double(h)))
        let x1 = min(w-2, Int(ceil(rect.maxX * Double(w))))
        let y1 = min(h-1, Int(ceil(rect.maxY * Double(h))))
        guard x1-x0 >= 4, y1-y0 >= 4 else { return false }

        // Compensate modest exposure changes using the surrounding scene.
        var differences = [Int]()
        for y in stride(from:0,to:h,by:4) {
            for x in stride(from:0,to:w,by:4) where x < x0 || x >= x1 || y < y0 || y >= y1 {
                let i = y*w+x
                differences.append(Int(current.grid[i])-Int(grid[i]))
            }
        }
        differences.sort()
        let bias = differences.isEmpty ? 0 : min(24,max(-24,differences[differences.count/2]))
        let count = (x1-x0)*(y1-y0)
        let middle = (x0+x1)/2
        for dy in -1...1 {
            for dx in -1...1 {
                var close = 0, core = 0, edges = 0, aligned = 0
                for y in y0..<y1 {
                    for x in x0..<x1 {
                        let i = y*w+x, j = i+dy*w+dx
                        if abs(Int(grid[i])-Int(current.grid[j])+bias) <= 19 {
                            close += 1
                            if x == middle || x == middle-1 { core += 1 }
                        }
                        let edge = Int(grid[i+1])-Int(grid[i-1])
                        if abs(edge) >= 16 {
                            edges += 1
                            let other = Int(current.grid[j+1])-Int(current.grid[j-1])
                            if edge * other > 0 && abs(other) >= 8 { aligned += 1 }
                        }
                    }
                }
                // Flat, featureless patches are unsafe anchors (e.g. a blank wall).
                if close*4 >= count*3 && core*3 >= 4*(y1-y0) &&
                    edges >= max(3,count/25) && aligned*2 >= edges { return true }
            }
        }
        return false
    }
}

/// Compare against a user-confirmed empty chair. Only the 32x24 block means persist.
struct EmptyChair: Codable {
    let values: [UInt8]
    let flipped: Bool

    static func blocks(_ scene: SeatScene) -> [UInt8]? {
        guard scene.grid.count == 64*48 else { return nil }
        var result = [UInt8]()
        for y in 0..<24 {
            for x in 0..<32 {
                let i = y*128 + x*2
                let top = Int(scene.grid[i]) + Int(scene.grid[i+1])
                let bottom = Int(scene.grid[i+64]) + Int(scene.grid[i+65])
                result.append(UInt8((top + bottom)/4))
            }
        }
        return result
    }

    init?(frames: [[UInt8]], flipped: Bool) {
        guard frames.count == 4, frames.allSatisfy({ $0.count == 768 }) else { return nil }
        let means = (0..<768).map { i -> UInt8 in
            let sorted = frames.map { Int($0[i]) }.sorted()
            return UInt8((sorted[1]+sorted[2])/2)
        }
        guard Int(means.max()!) - Int(means.min()!) > 18 else { return nil }
        self.values = means
        self.flipped = flipped
        guard frames.allSatisfy({ matches($0) }) else { return nil }
    }

    func matches(_ frame: [UInt8]) -> Bool {
        guard frame.count == 768, values.count == 768 else { return false }
        let diff = zip(frame,values).map { Int($0) - Int($1) }
        var border = [Int]()
        for i in diff.indices where i%32 < 4 || i%32 >= 28 || i < 64 { border.append(diff[i]) }
        border.sort()
        let bias = min(40,max(-40,border[border.count/2]))
        // A local cluster catches a distant subject without averaging it away
        // across the entire frame. Reject scattered noise and exposure shifts.
        for y in 1...19 {
            for x in 2...25 {
                var changed = 0
                for row in y..<(y+5) {
                    for i in (row*32+x)..<(row*32+x+5) where abs(diff[i]-bias) > 17 {
                        changed += 1
                        if changed >= 7 { return false }
                    }
                }
            }
        }
        return true
    }
}

/// Sample in sRGB. Pick representative source pixels rather than manufacturing
/// complementary hues or normalizing every cover to maximum saturation.
enum CoverPalette {
    static func extract(_ image: CGImage) -> [Glow] {
        let side = 64
        var rgba = [UInt8](repeating:0,count:side*side*4)
        let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let space = CGColorSpace(name:CGColorSpace.sRGB),
                  let context = CGContext(data:raw.baseAddress,width:side,height:side,bitsPerComponent:8,
                    bytesPerRow:side*4,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.draw(image,in:CGRect(x:0,y:0,width:side,height:side))
            return true
        }
        guard ok else { return [] }
        var pixels = [Glow]()
        for i in stride(from:0,to:rgba.count,by:4) where rgba[i+3] >= 220 {
            let a = Double(rgba[i+3])
            pixels.append(Glow(r:Double(rgba[i])/a,g:Double(rgba[i+1])/a,b:Double(rgba[i+2])/a))
        }
        return select(pixels)
    }

    static func select(_ pixels: [Glow]) -> [Glow] {
        func distance(_ a:Glow,_ b:Glow) -> Double {
            let r = a.r-b.r, g = a.g-b.g, b = a.b-b.b
            return 0.30*r*r + 0.45*g*g + 0.25*b*b
        }
        var bins = [Int:[Glow]]()
        for c in pixels where max(c.r,c.g,c.b) >= 0.075 {
            let key = Int(c.r*10)*121 + Int(c.g*10)*11 + Int(c.b*10)
            bins[key,default:[]].append(c)
        }
        let clusters = bins.keys.sorted().compactMap { key -> (Glow,Double)? in
            guard let group = bins[key] else { return nil }
            var mean = Glow.black
            for (i,c) in group.enumerated() { mean = mean.blend(c,1/Double(i+1)) }
            guard let pixel = group.min(by:{ distance($0,mean)<distance($1,mean) }) else { return nil }
            return (pixel,Double(group.count))
        }
        var chosen = [Glow]()
        var remaining = clusters
        while chosen.count < 4 && !remaining.isEmpty {
            var best = 0.0, winner = Glow.black
            for (c,_) in remaining {
                let mass = remaining.reduce(0.0) { $0 + (distance(c,$1.0) < 0.010 ? $1.1 : 0) }
                if !chosen.isEmpty && mass < Double(pixels.count)*0.018 { continue }
                let score = mass * (0.5 + 0.5*c.hsv.v) * (1 + 0.65*c.hsv.s)
                if score > best { best = score; winner = c }
            }
            if best == 0 { break }
            chosen.append(winner)
            remaining.removeAll { distance(winner,$0.0) < 0.035 }
        }
        return chosen
    }
}
