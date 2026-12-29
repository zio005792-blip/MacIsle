import Foundation
import Vision
import CoreImage

// Only derived vectors and hand coordinates live here. Never write camera frames.
enum DeskLibrary {
    static var root: URL {
        URL.applicationSupportDirectory.appendingPathComponent("MacIsle/Desk", isDirectory: true)
    }
    static var clips: URL { root.appendingPathComponent("Samples", isDirectory: true) }
    static let ownerFile = "owner-v1.json"
    static func store<T: Encodable>(_ value: T, to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var dir = folder
        var attrs = URLResourceValues()
        attrs.isExcludedFromBackup = true
        try dir.setResourceValues(attrs)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    static func samples() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: clips, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("gesture-") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

struct OwnerProfile: Codable {
    var prints = [[Float]]()
    static func load() -> Self {
        guard let data = try? Data(contentsOf: DeskLibrary.root.appendingPathComponent(DeskLibrary.ownerFile)),
              let profile = try? JSONDecoder().decode(Self.self, from: data),
              profile.prints.count == 5 else { return Self() }
        return profile
    }
    static func distance(_ a: [Float], _ b: [Float]) -> Float {
        guard !a.isEmpty, a.count == b.count else { return 2 }
        var total: Float = 0
        for i in a.indices { let d = a[i]-b[i]; total += d*d }
        return total.squareRoot()
    }
    func matches(_ probe: [Float]) -> Bool {
        guard prints.count == 5 else { return false }
        let distances = prints.map { Self.distance($0, probe) }.sorted()
        let spread = prints.flatMap { a in prints.map { Self.distance(a,$0) } }.sorted()[17]
        return distances[1] <= min(0.68, max(0.42, spread * 1.35))
    }

    // Compare the cropped face only. This is a visual similarity heuristic for lighting.
    static func vector(_ image: CGImage, orientation: CGImagePropertyOrientation,
                       faces: [VNFaceObservation]) -> [Float]? {
        guard faces.count == 1, let face = faces.first, face.confidence > 0.48 else { return nil }
        let source = CIImage(cgImage: image).oriented(orientation)
        let box = VNImageRectForNormalizedRect(face.boundingBox, image.width, image.height).integral
        guard box.width >= 30, source.extent.contains(box) else { return nil }
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        request.imageCropAndScaleOption = .scaleFill
        let crop = source.cropped(to: box).transformed(by: .init(translationX: -box.minX, y: -box.minY))
        try? VNImageRequestHandler(ciImage: crop, options: [:]).perform([request])
        guard let result = request.results?.first, result.elementType == .float else { return nil }
        return result.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}

enum ClipLabel: String, Codable, CaseIterable {
    case idle = "日常动作 · 不触发", next = "翻掌 · 下一个", previous = "翻掌 · 上一个"
    case fist = "握拳", slider = "横移", pinch = "捏合拖动", left = "左挥", right = "右挥", up = "上挥", down = "下挥"
    var target: Double { self == .next ? 1 : self == .previous ? -1 : 0 }
}

struct GestureClip: Codable {
    struct Frame: Codable {
        let seconds: Double
        let joints: [String:[Double]]
        let motion: PalmMotionSample?
        let fist: Bool
    }
    var label: ClipLabel
    var mirror: Bool
    var flipped: Bool
    var frames = [Frame]()
    var features = [[Double]]()
    mutating func append(_ pose: HandPoseResult, elapsed: Double, extractor: WirelessDouyinEngine) {
        frames.append(Frame(seconds:elapsed,joints:pose.joints,motion:pose.motion,fist:pose.isFist))
        if let m = pose.motion, let f = extractor.captureFanCycle(m, nowMs:pose.timestamp*1000) {
            features.append(f)
        }
    }
}

struct PersonalGestures {
    private var horizontal = [([Double], Double)]()
    private var samples = [([Double], Double)]()
    private var flips = [Double](), swipes = [Double]()
    private var closed = [Double](), other = [Double]()

    init(_ clips: [GestureClip]) {
        for clip in clips {
            for f in clip.features where f.count == 28 && f.allSatisfy(\.isFinite) {
                let lateral = [ClipLabel.left,.right,.slider].contains(clip.label)
                if lateral { horizontal.append((f,0)) }
                else { samples.append((f, clip.label.target)) }
                // Fingertip sweep plus palm displacement, in palm widths.
                if clip.label.target != 0 { flips.append(f[6] + f[1]) }
                else if lateral { swipes.append(f[6] + f[1]) }
            }
            for frame in clip.frames {
                guard let r = frame.motion?.fistRatio, r.isFinite, r > 0 else { continue }
                if clip.label == .fist { closed.append(r) } else { other.append(r) }
            }
        }
    }

    var summary: String {
        let n = samples.filter { $0.1 > 0 }.count
        return "下 \(n) · 上 \(flips.count-n) · 干扰 \(samples.count+horizontal.count-flips.count)"
    }

    func fit(minimum: Int = 5) -> DeskFanModel? {
        var limit: Double?
        func quantile(_ values: [Double], _ q: Double) -> Double {
            values.sorted()[Int(Double(values.count-1)*q)]
        }
        if swipes.count >= 3 && !flips.isEmpty {
            let a = quantile(flips, 0.5), b = quantile(swipes, 0.5)
            if b > a + 0.5 { limit = (a+b)/2 }
        }
        // Separate horizontal rejection from direction fitting when classes are separable.
        let rows = limit == nil ? samples + horizontal : samples
        guard var model = DeskFanModel.fit(samples: rows, minimum: minimum) else { return nil }
        model.lateralLimit = limit
        // Clips include release and preparation. Keep the original fist geometry veto.
        if closed.count >= 20 && other.count >= 20 {
            let a = quantile(closed, 0.3), b = quantile(other, 0.05)
            if b > a + 0.2 { model.fistLimit = min(1.1, max(0.9, (a+b)/2)) }
        }
        return model
    }
}
