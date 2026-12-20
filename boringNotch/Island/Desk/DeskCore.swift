import Foundation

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
    var beacon = ""
    var reference = -59.0
    var awayDelay = 12.0
    var gestures = false
    var douyinGestures = true
    var radar = false
    var cameraPresence = false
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
        seek = try c.decodeIfPresent(Bool.self, forKey: .seek) ?? false
        beacon = try c.decodeIfPresent(String.self, forKey: .beacon) ?? ""
        reference = try c.decodeIfPresent(Double.self, forKey: .reference) ?? -59.0
        awayDelay = try c.decodeIfPresent(Double.self, forKey: .awayDelay) ?? 12.0
        gestures = try c.decodeIfPresent(Bool.self, forKey: .gestures) ?? false
        douyinGestures = try c.decodeIfPresent(Bool.self, forKey: .douyinGestures) ?? true
        radar = try c.decodeIfPresent(Bool.self, forKey: .radar) ?? false
        cameraPresence = try c.decodeIfPresent(Bool.self, forKey: .cameraPresence) ?? false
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
    private var paused = false
    private var stable: Double?
    private var anchor: Double?
    private var value = 0.0
    private var base = 0.0

    mutating func input(x: Double, fist: Bool, time t: Double, current: Double) -> HandCommand? {
        guard current.isFinite, t.isFinite, x.isFinite, (0...1).contains(x), t > lastSeen else { return nil }
        if t - lastSeen > 0.28 {
            history.removeAll()
            stable = nil
            anchor = nil
            fistStart = nil
            paused = false
        }
        lastSeen = t
        if fist {
            history.removeAll()
            stable = nil
            anchor = nil
            if fistStart == nil { fistStart = t }
            if !paused, t - (fistStart ?? t) >= 0.55 {
                paused = true
                cooldown = t + 1.10
                return .pause
            }
            return nil
        }
        paused = false
        fistStart = nil
        guard t >= cooldown else { return nil }
        history.append((t,x))
        history.removeAll { t - $0.0 > 0.32 }
        guard let first = history.first else { return nil }
        let dx = x - first.1
        // A flick can start after a long hold. Ignore stationary samples before its onset.
        let flick = history.dropLast(2).first { start, point in
            let delta = abs(x - point)
            let elapsed = t - start
            return elapsed > 0.065 && delta > 0.30 && delta / elapsed > 1.28
        }
        if let (_, historyOrigin) = flick {
            history.removeAll()
            stable = nil
            anchor = nil
            cooldown = t + 0.78
            return .skip(x > (historyOrigin) ? 1 : -1)
        }
        if anchor == nil {
            if abs(dx) > 0.052 { stable = nil }
            if stable == nil { stable = t }
            guard t - (stable ?? t) >= 0.28 else { return nil }
            anchor = x
            base = current; value = current
        }
        // Reserve fast motion for switching tracks, even before the third sample.
        if let earlier = history.dropLast().last(where: { t-$0.0 >= 0.04 }),
           abs(x-earlier.1) > max(0.045,(t-earlier.0)*1.15) { return nil }
        let target = min(1, max(0, base + (x - (anchor ?? x))*1.45))
        guard abs(target - value) > 0.012 else { return nil }
        value += (target-value)*0.48
        return .move(value)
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

struct Glow {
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

struct LightEngine {
    var position = 0.5
    var handTime = -100.0
    var meteor = -100.0
    var direction = 1
    var pulse = -100.0
    var pulseStrength = 0.8
    var flowPhase = 0.0
    var collapse = -100.0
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
        let albumWarm = albumPrimary.shiftedHue(0.095, saturation: 0.96)
        let albumCool = albumPrimary.shiftedHue(-0.085, saturation: 0.94)
        let bass = bands.first ?? beat
        let hasAudio = !bands.isEmpty || beat > 0.01
        let phase = flowPhase == 0 ? t * 0.9 : flowPhase

        var lights: [Glow] = []
        lights.reserveCapacity(60)
        for i in 0..<60 {
            let x = Double(i)/59
            let slowWave = 0.5 + 0.5 * sin(x * 4.2 - phase)
            let secondaryWave = 0.5 + 0.5 * cos(x * 2.8 + phase * 0.65)
            let distance = abs(x - 0.5) * 2
            let band = smoothBand(at: distance, bands: bands)
            var color: Glow
            switch options.mode {
            case .album:
                // Eye-safe constant-luminance aurora rhythm:
                // Overall brightness stays steady (~0.82...1.0) so it never strobes or strains eyes.
                // Rhythm is expressed via aurora flow speed + chromatic color ripple from center.
                let aurora = albumPrimary
                    .blend(albumCool, 0.34 * slowWave)
                    .blend(albumWarm, 0.24 * secondaryWave)
                let gentleBreath = hasAudio
                    ? (0.82 + 0.10 * bass + 0.08 * beat)
                    : (0.84 + 0.10 * slowWave)
                color = aurora.dim(min(1.0, gentleBreath))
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
            // Eye-safe chromatic drum wave: rolls a rich warm album hue outward over 0.90s at steady brightness.
            if options.mode == .album && t - pulse < 0.90 {
                let age = max(0, t - pulse)
                let wavePos = age * 1.18
                let ring = exp(-2.6 * abs(distance - wavePos)) * max(0, 1.0 - age / 0.90)
                let mixAmount = min(0.78, ring * (0.58 + 0.22 * pulseStrength))
                color = color.blend(albumWarm, mixAmount)
            }
            if t - handTime < 0.7 {
                let intensity = exp(-abs(x - position) * 24) * min(1, (0.7 - t + handTime) * 4)
                color = color.dim(1 - 0.55 * min(1, (0.7 - t + handTime) * 4)).blend(Glow(r: 1, g: 1, b: 1), intensity)
            }
            if t - meteor < 0.72 {
                let d = (t - meteor) * 2.2 - (direction > 0 ? x : 1 - x)
                if d >= 0 { color = color.blend(Glow(r: 0.65, g: 1, b: 1), exp(-7 * d)) }
            }
            if dark {
                let width = 1 - (t - collapse) / 0.32
                color = distance < width ? color : .black
            }
            lights.append(color.dim(options.brightness))
        }
        return options.reverse ? Array(lights.reversed()) : lights
    }
}

enum DeskWire {
    static func address(_ raw: String) -> [UInt8]? {
        let s = raw.replacingOccurrences(of:":",with:"").uppercased()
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
    init?(_ data: Data) {
        guard [5,6].contains(data.count), data.prefix(3) == Data([77,73,1]) else { return nil }
        let bytes = Array(data)
        sequence = bytes[3]
        let db = Int(Int8(bitPattern:bytes[4]))
        rssi = (-105 ... -15).contains(db) ? db : nil
        flags = bytes.count == 6 ? bytes[5] : nil
    }
}
