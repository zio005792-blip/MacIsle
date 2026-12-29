import SwiftUI

@MainActor final class DeskSession: ObservableObject {
    enum CalibrationStage: Equatable {
        case idle
        case collectNext(Int)
        case collectPrevious(Int)
        case done(String)
    }

    @Published var options = DeskOptions() {
        didSet {
            if oldValue.beacon != options.beacon || oldValue.radar != options.radar ||
                oldValue.reference != options.reference || oldValue.awayDelay != options.awayDelay {
                cachedBeacon = DeskWire.address(options.beacon)
                lockEnabled = false
                radar = DeskRadar()
                away = options.cameraPresence && cameraAway
                sent.removeAll()
            }
            if oldValue.cameraPresence != options.cameraPresence || oldValue.ownerOnlyWake != options.ownerOnlyWake {
                seatEvidence = SeatEvidence()
                visit = SeatVisit()
                cameraAway = options.cameraPresence && options.ownerOnlyWake
                faceStatus = cameraAway ? "等待本人入座" : ""
                cachedBeacon = DeskWire.address(options.beacon)
        syncAtomicFlags()
                lastPersonSeen = now
                presenceStatus = options.cameraPresence ? "摄像头感知中…" : "未开启"
                away = cameraAway || (options.radar && radar.state == .away)
            }
            if oldValue.seek != options.seek || oldValue.mirror != options.mirror ||
                oldValue.flipVertical != options.flipVertical ||
                oldValue.swipeTracks != options.swipeTracks || oldValue.fistEnabled != options.fistEnabled || oldValue.gestures != options.gestures || oldValue.douyinGestures != options.douyinGestures ||
                oldValue.cameraPresence != options.cameraPresence {
                suspendInput()
                cachedBeacon = DeskWire.address(options.beacon)
        syncAtomicFlags()
            }
            var saved = options
            saved.radar = saved.radar && DeskWire.address(saved.beacon) != nil
            UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: "desk.v1")
        }
    }
    @Published var lights = [Glow]()
    @Published var radar = DeskRadar()
    @Published var action = "正在自动连接 ESP32-CAM"
    @Published var level: Double?
    @Published var diagnostics: UInt8?
    @Published var ledFPS: Int?
    @Published var usbBaud: UInt32?
    @Published var latency: Int?
    @Published var online = false
    @Published var track = ""
    @Published var live = false
    @Published var lockEnabled = false
    @Published var status = "未连接"
    @Published var audio = "未播放"
    @Published var power = true
    private(set) var handStatus = "手势待机"

    // Built-in live ESP32-CAM preview & hand overlay state
    @Published var cameraPreviewOn = false {
        didSet { syncAtomicFlags() }
    }
    var isWindowVisible = false
    // Render the most recent camera result with the light strip UI tick.
    // No per-frame SwiftUI invalidation from capture or Vision.
    private var pendingImage: NSImage?
    private(set) var previewImage: NSImage?
    private(set) var previewLandmarks: [CGPoint] = []
    private(set) var previewPalm: CGPoint?
    private(set) var previewFist = false
    private(set) var previewFPS: Double = 0
    @Published var usbError: String = ""

    // Step 3: Gesture diagnostics recorder
    private(set) var telemetryLine = "待机"
    @Published var recentEvents: [String] = []
    @Published var isRecordingTrace = false
    @Published var lastTraceSummary = ""
    @Published var clipLabel = ClipLabel.idle
    @Published var clipCount = DeskLibrary.samples().count
    @Published var secondsLeft = 0
    private var clip = GestureClip(label:.idle,mirror:false,flipped:false)
    private let extractor = WirelessDouyinEngine()
    @Published var owner = OwnerProfile.load()
    @Published var enrolling = false { didSet { syncAtomicFlags() } }
    @Published var faceStatus = ""
    @Published var pairing = false
    @Published var candidate = ""
    @Published var pairingHint = ""
    private var pendingOwner = OwnerProfile()
    private var visit = SeatVisit()
    private var seatEvidence = SeatEvidence()
    private var lastHandSeen = -100.0
    private var lastOccupancyFrame = -100.0
    private var pinch = PinchDrag()
    private var dragInDouyin = false
    private var enrollStart = 0.0
    private var traceStart = 0.0
    private var lastConsumed = -1.0
    private var blockHandUntil = 0.0
    nonisolated(unsafe) private var faceWanted = false
    var collecting: Bool { learningChair || enrolling || isCalibrating || isRecordingTrace }
    var bleStatus: String {
        guard DeskWire.address(options.beacon) != nil else { return "请填入 BLE 广播地址，或使用近距离查找" }
        guard options.radar else { return "地址已保存 · 请启用雷达" }
        guard online else { return "等待主板连接" }
        guard (diagnostics ?? 0) & 4 != 0 else { return "尚未收到板端扫描确认" }
        return radar.filtered == nil ? "正在扫描 · 未匹配目标，地址可能已轮换" : "已匹配 · 正在接收信号"
    }
    private var traceStopAt = 0.0

    // Step 4: In-app flip calibration
    @Published var calibration: CalibrationStage = .idle {
        didSet { syncAtomicFlags() }
    }
    @Published var isCustomFanModel = DeskFanModel.load().isCustom
    private var calibrationSamples: [([Double], Double)] = []
    private var lastCalibrationSampleAt = -100.0

    // Step 5: Camera presence detection
    @Published var presenceStatus = "未开启"
    private var lastPersonSeen = 0.0
    private var cameraAway = false

    // Step 6: Island HUD feedback throttling
    private var lastVolumeHUDAt = -100.0

    @Published var palette = [Glow]()
    var previousBeatCount: UInt64 = 0
    var smoothBeat = 0.0
    var flowVelocity = 0.0
    var smoothBands = [Double](repeating: 0, count: 5)
    var engine = LightEngine()
    var air = AirControl()
    var douyinEngine = WirelessDouyinEngine(model: .load())
    var now: Double { ProcessInfo.processInfo.systemUptime }
    var away = false
    var lastAction = -100.0
    var sent = [UInt8: Double]()
    var sequence: UInt8 = 0
    var ack = -100.0
    var lastReplyStamp = -100.0
    var started = -100.0
    var timer: Timer?

    private let usb = DeskUSBBridge()
    private let vision = DeskVisionHand()
    private let flagsLock = NSLock()
    nonisolated(unsafe) private var flipVerticalFlag = true
    nonisolated(unsafe) private var previewWantedFlag = false
    nonisolated(unsafe) private var detectWantedFlag = false
    nonisolated(unsafe) private var presenceWantedFlag = false
    nonisolated(unsafe) private var fastPresenceFlag = false
    private var frameTimes: [Double] = []
    private var latestHand: (x: Double, y: Double, fist: Bool, stamp: Double)?
    private var renderedLights = [Glow](repeating: .black, count: 60)
    private var uiTickCounter = 0
    private var cachedBeacon: [UInt8]? = nil

    init() {
        if let data = UserDefaults.standard.data(forKey: "desk.v1"),
           var saved = try? JSONDecoder().decode(DeskOptions.self, from: data) {
            saved.radar = saved.radar && DeskWire.address(saved.beacon) != nil
            if saved.presenceDelay == 10 && !UserDefaults.standard.bool(forKey:"desk.seatGraceV2") {
                saved.presenceDelay = 30
                UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey:"desk.v1")
                UserDefaults.standard.set(true, forKey:"desk.seatGraceV2")
            }
            options = saved
        }
        cameraAway = options.cameraPresence && options.ownerOnlyWake
        away = cameraAway
        if cameraAway { faceStatus = "等待本人入座" }
        isCustomFanModel = douyinEngine.model.isCustom
        presenceStatus = options.cameraPresence ? "摄像头感知中…" : "未开启"
        lastPersonSeen = now
        cachedBeacon = DeskWire.address(options.beacon)
        syncAtomicFlags()
        setupCallbacks()
        let savedMode = UserDefaults.standard.integer(forKey:"desk.sensorMode")
        if savedMode == 3 || savedMode == 4 { selectCamera(UInt8(savedMode)) }
    }

    private func syncAtomicFlags() {
        let calibrating = isCalibrating
        let wantPreview = (cameraPreviewOn && isWindowVisible) || calibrating
        let wantDetect = (cameraPreviewOn && isWindowVisible) || calibrating || isRecordingTrace || options.gestures ||
            (options.douyinGestures && WirelessDouyinEngine.isDouyinFrontmost)
        let seated = options.ownerOnlyWake ? visit.admitted : !cameraAway
        // Skip expensive Vision presence checks completely while user is actively using Mac and already seated!
        let macActiveSeated = seated && !enrolling && !learningChair && hasRecentMacInput(within: 15.0)
        let wantPresence = (options.cameraPresence && !macActiveSeated) || enrolling || learningChair
        flagsLock.lock()
        flipVerticalFlag = options.flipVertical
        previewWantedFlag = wantPreview
        detectWantedFlag = wantDetect
        presenceWantedFlag = wantPresence
        faceWanted = enrolling || (options.cameraPresence && options.ownerOnlyWake && !visit.admitted)
        fastPresenceFlag = cameraAway || away
        flagsLock.unlock()
    }

    var isCalibrating: Bool {
        switch calibration {
        case .collectNext, .collectPrevious: return true
        default: return false
        }
    }

    private func flashIsland(_ icon: String, _ text: String, duration: TimeInterval = 1.4) {
        IslandUIState.shared.flash(.desk(icon: icon, text: text), duration: duration)
    }

    private func recordEvent(_ text: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        let line = "[\(fmt.string(from: Date()))] \(text)"
        recentEvents.insert(line, at: 0)
        if recentEvents.count > 8 { recentEvents.removeLast() }
    }

    func startRecordingTrace(seconds: Double = 10) {
        guard online, !collecting, !pairing else { return }
        extractor.reset()
        clip = GestureClip(label:clipLabel,mirror:options.mirror,flipped:options.flipVertical)
        traceStart = now
        traceStopAt = now + seconds
        secondsLeft = Int(seconds)
        lastTraceSummary = "录制期间暂停控制"
        isRecordingTrace = true
        suspendInput()
        cachedBeacon = DeskWire.address(options.beacon)
        syncAtomicFlags()
    }

    func suspendInput() {
        engine.clearAdjustment()
        pinch = PinchDrag()
        air = AirControl()
        latestHand = nil
        douyinEngine.reset()
        blockHandUntil = now + 0.45
    }

    func finishRecordingTrace(save: Bool = true) {
        guard isRecordingTrace else { return }
        isRecordingTrace = false
        suspendInput()
        cachedBeacon = DeskWire.address(options.beacon)
        syncAtomicFlags()
        defer { clip.frames.removeAll(); clip.features.removeAll() }
        guard save else { lastTraceSummary = "已取消"; return }
        guard clip.frames.contains(where: { $0.motion != nil }) else {
            lastTraceSummary = "未采到清晰手势，请重录"; return
        }
        do {
            let name = "gesture-\(Int(Date().timeIntervalSince1970*1000))-\(UUID()).json"
            try DeskLibrary.store(clip, to: DeskLibrary.clips.appendingPathComponent(name))
            clipCount = DeskLibrary.samples().count
            lastTraceSummary = "已存 \(clip.frames.count) 帧 · \(clip.features.count) 次有效翻掌"
        } catch { lastTraceSummary = error.localizedDescription }
    }

    func deleteClip(all: Bool) {
        let files = DeskLibrary.samples()
        do {
            for file in files.suffix(all ? files.count : 1) { try FileManager.default.removeItem(at:file) }
            lastTraceSummary = "已删除素材，已训练的模型可单独恢复默认"
        } catch { lastTraceSummary = error.localizedDescription }
        clipCount = DeskLibrary.samples().count
    }

    func trainClips() {
        var recordings = [GestureClip]()
        for url in DeskLibrary.samples() {
            guard let bytes = try? Data(contentsOf:url),
                  let item = try? JSONDecoder().decode(GestureClip.self, from:bytes),
                  item.flipped == options.flipVertical else { continue }
            recordings.append(item)
        }
        let training = PersonalGestures(recordings)
        let stats = training.summary
        guard let model = training.fit() else {
            lastTraceSummary = stats + "，上下各需 5 次"; return
        }
        do {
            try DeskLibrary.store(douyinEngine.model, to: DeskLibrary.root.appendingPathComponent("previous-fan.json"))
        } catch {
            lastTraceSummary = "备份失败，已保留当前模型"; return
        }
        model.save()
        douyinEngine.model = model
        isCustomFanModel = true
        suspendInput()
        lastTraceSummary = "已训练 · " + stats
    }

    func startOwner() {
        guard online, !collecting, !pairing else { return }
        pendingOwner = OwnerProfile()
        enrollStart = now
        faceStatus = "请单人正视镜头，再轻转头 · 0/5"
        enrolling = true
        suspendInput()
    }

    func cancelOwner() {
        enrolling = false
        pendingOwner = OwnerProfile()
        faceStatus = "已取消录入"
        suspendInput()
    }

    func forgetOwner() {
        do {
            try FileManager.default.removeItem(at:DeskLibrary.root.appendingPathComponent(DeskLibrary.ownerFile))
            owner = OwnerProfile()
            options.ownerOnlyWake = false
            faceStatus = "已删除本机特征"
        } catch { faceStatus = "删除失败，请重试" }
    }

    @Published private(set) var cameraMode: UInt8 = 0
    private(set) var handFPS = 0
    private var poseTimes = [Double]()
    private var chairKey: String { cameraMode == 0 ? "desk.emptyChair.v1" : "desk.emptyChair.v1.\(cameraMode)" }

    func selectCamera(_ mode: UInt8) {
        guard [0,3,4].contains(mode), cameraMode != mode, !collecting, !pairing else { return }
        suspendInput()
        cameraMode = mode
        chairHint = ""
        chair = UserDefaults.standard.data(forKey:chairKey).flatMap { try? JSONDecoder().decode(EmptyChair.self,from:$0) }
        UserDefaults.standard.set(Int(mode), forKey:"desk.sensorMode")
        usb.setCameraMode(mode)
        reset()
        started = now
        action = "正在切换视野…"
    }
    @Published private(set) var chair = UserDefaults.standard.data(forKey:"desk.emptyChair.v1").flatMap {
        try? JSONDecoder().decode(EmptyChair.self, from:$0)
    }
    @Published private(set) var learningChair = false
    @Published var chairHint = ""
    private var chairStart = 0.0
    private var chairFrames = [[UInt8]]()
    var chairReady: Bool { chair?.flipped == options.flipVertical }

    func learnChair() {
        guard online, options.cameraPresence, !collecting, !pairing else { return }
        chairStart = now
        chairFrames.removeAll()
        learningChair = true
        chairHint = "请离开画面，5 秒后采样"
        lockEnabled = false
        suspendInput()
    }

    func stopChair(_ hint: String = "已取消") {
        learningChair = false
        chairFrames.removeAll()
        chairHint = hint
        seatEvidence = SeatEvidence()
        lastOccupancyFrame = -100
        suspendInput()
    }

    func forgetChair() {
        UserDefaults.standard.removeObject(forKey: chairKey)
        chair = nil
        stopChair("已删除空座参考")
    }

    private func collectChair(_ scene: SeatScene?, signal: SeatEvidence.Signal, at stamp: Double) {
        guard stamp >= chairStart + 5 else { return }
        guard let scene, let blocks = EmptyChair.blocks(scene), signal == .empty else {
            chairFrames.removeAll()
            chairHint = "请移出画面，等待空座"
            return
        }
        chairFrames.append(blocks)
        chairHint = "空座采样 \(chairFrames.count)/4"
        guard chairFrames.count >= 4 else { return }
        guard let candidate = EmptyChair(frames:chairFrames, flipped:options.flipVertical),
              let data = try? JSONEncoder().encode(candidate) else {
            chairFrames.removeFirst()
            chairHint = "等待画面稳定"
            return
        }
        UserDefaults.standard.set(data,forKey:chairKey)
        chair = candidate
        stopChair("已记住空座，可以回座")
    }

    private func observe(_ signal: SeatEvidence.Signal, _ motion: Bool, _ stamp: Double, _ vector: [Float]?, _ scene: SeatScene?) {
        guard live, online else { return }
        if learningChair {
            collectChair(scene,signal:signal,at:stamp)
            return
        }
        if enrolling {
            guard stamp >= enrollStart, let vector else { faceStatus = "请靠近，画面内只留一张清晰人脸"; return }
            if let first = pendingOwner.prints.first, OwnerProfile.distance(first,vector) > 0.65 {
                faceStatus = "与首帧差异较大，请正视镜头"; return
            }
            pendingOwner.prints.append(vector)
            faceStatus = "轻微转头 · \(pendingOwner.prints.count)/5"
            if pendingOwner.prints.count == 5 {
                do {
                    try DeskLibrary.store(pendingOwner,to:DeskLibrary.root.appendingPathComponent(DeskLibrary.ownerFile))
                    owner = pendingOwner
                    options.cameraPresence = true
                    options.ownerOnlyWake = true
                    seatEvidence = SeatEvidence()
                    visit = SeatVisit()
                    cameraAway = true
                    away = true
                    faceStatus = "录入完成 · 请正视镜头确认"
                } catch { faceStatus = "保存失败，请重新录入" }
                pendingOwner = OwnerProfile()
                enrolling = false
                suspendInput()
            }
            return
        }
        guard options.cameraPresence else { return }
        let wasAdmitted = visit.admitted
        let matched = options.ownerOnlyWake && !wasAdmitted && (vector.map(owner.matches) ?? false)
        let seated = options.ownerOnlyWake ? wasAdmitted : !cameraAway
        let activity = stamp - lastHandSeen < 6 || hasRecentMacInput(within: 20)
        let occupied: Bool
        if chairReady, let chair, let scene, let blocks = EmptyChair.blocks(scene) {
            let empty = chair.matches(blocks)
            if seated {
                // A lost body or a turned head alone cannot start the timer.
                occupied = !empty || signal == .clear || activity
                chairHint = empty ? "画面接近空座" : "画面与空座不同 · 保持亮灯"
            } else {
                // A changed background alone cannot wake or verify a visitor.
                guard let seen = seatEvidence.sample(matched ? .clear : signal, at:stamp,
                    seated:false,activity:false,motion:false) else { return }
                occupied = seen
                chairHint = seen ? "检测到回座" : "等待回座"
            }
        } else if chairReady {
            return
        } else {
            guard let seen = seatEvidence.sample(matched ? .clear : signal, at:stamp,
                seated:seated, activity:activity, motion:motion, scene:scene) else { return }
            occupied = seen
        }
        if !options.ownerOnlyWake {
            if stamp - lastOccupancyFrame > 3 { lastPersonSeen = stamp }
            lastOccupancyFrame = stamp
            handleCameraPresence(detected:occupied,stamp:stamp)
            return
        }
        let detected = occupied
        visit.observe(person:occupied, matched:matched, time:stamp, delay:options.presenceDelay)
        if visit.admitted {
            faceStatus = "本人已确认 · 在座免复核"
            if occupied {
                handleCameraPresence(detected:true, stamp:stamp)
            } else {
                let remaining = options.presenceDelay - (stamp - (visit.emptySince ?? stamp))
                presenceStatus = "暂未见人 · " + String(Int(ceil(remaining))) + " 秒后离席"
            }
        } else if wasAdmitted {
            cameraAway = true
            away = true
            engine.collapse = now
            suspendInput()
            faceStatus = "返回时重新识别"
            presenceStatus = "已离席 · 熄灯"
            action = "离席熄灯"
            recordEvent("已离席，下次入座重新确认本人")
            flashIsland("moon.zzz.fill", "离席 · 熄灯", duration:1.8)
        } else {
            faceStatus = detected ? "请正视镜头确认本人" : "等待本人入座"
            presenceStatus = detected ? "正在识别" : "等待入座"
        }
        if visit.admitted != wasAdmitted { syncAtomicFlags() }
    }

    func welcome() {
        guard !away, power else { return }
        engine.welcomeAt = now
        engine.meteor = -100
    }

    func scanNearby() {
        guard online, !collecting, !pairing else { return }
        lockEnabled = false
        candidate = ""
        pairingHint = "请把自己的设备贴近主板，约 10 秒后确认地址"
        pairing = true
        usb.requestNearby()
    }

    // MARK: - In-App Flip Calibration (Step 4)

    func startCalibration() {
        calibrationSamples.removeAll()
        douyinEngine.reset()
        cameraPreviewOn = true
        calibration = .collectNext(0)
        action = "校准：请做 5 次「翻掌下一个」"
        flashIsland("hand.wave.fill", "开始翻掌校准", duration: 1.6)
    }

    func cancelCalibration() {
        calibrationSamples.removeAll()
        calibration = .idle
        douyinEngine.reset()
    }

    func resetFanModel() {
        DeskFanModel.resetToBundled()
        douyinEngine.model = .bundled
        isCustomFanModel = false
        calibration = .done("已恢复默认翻掌模型")
        recordEvent("恢复默认翻掌权重")
        flashIsland("arrow.counterclockwise", "已恢复默认翻掌")
    }

    private func handleCalibrationFrame(_ m: PalmMotionSample, stamp: Double) {
        guard stamp - lastCalibrationSampleAt >= 0.45 else { return }
        guard let feat = douyinEngine.captureFanCycle(m, nowMs: stamp * 1000.0) else { return }
        lastCalibrationSampleAt = stamp

        switch calibration {
        case .collectNext(let count):
            calibrationSamples.append((feat, 1.0))
            let nextCount = count + 1
            recordEvent("校准下一个 \(nextCount)/5")
            if nextCount >= 5 {
                calibration = .collectPrevious(0)
                action = "校准：请做 5 次「翻掌上一个」"
                flashIsland("hand.thumbsup.fill", "下一个已完成，请翻上一个", duration: 1.6)
            } else {
                calibration = .collectNext(nextCount)
                action = "校准下一个：\(nextCount)/5"
            }
        case .collectPrevious(let count):
            calibrationSamples.append((feat, -1.0))
            let nextCount = count + 1
            recordEvent("校准上一个 \(nextCount)/5")
            if nextCount >= 5 {
                if let fitted = DeskFanModel.fit(samples: calibrationSamples) {
                    fitted.save()
                    douyinEngine.model = fitted
                    isCustomFanModel = true
                    calibration = .done("校准成功！已启用你的专属翻掌模型")
                    action = "翻掌校准完成"
                    recordEvent("翻掌模型拟合成功并已保存")
                    flashIsland("checkmark.seal.fill", "翻掌校准完成", duration: 2.0)
                } else {
                    calibration = .done("样本不足，请重新校准")
                    recordEvent("翻掌校准拟合失败")
                }
                calibrationSamples.removeAll()
            } else {
                calibration = .collectPrevious(nextCount)
                action = "校准上一个：\(nextCount)/5"
            }
        default:
            break
        }
    }

    // MARK: - Callbacks

    private func setupCallbacks() {
        usb.onBaud = { [weak self] baud in
            Task { @MainActor [weak self] in
                guard let self, self.live else { return }
                self.usbBaud = baud
            }
        }
        usb.onReply = { [weak self] data in
            Task { @MainActor [weak self] in
                self?.handleReply(data)
            }
        }
        usb.onJPEG = { [weak self] jpeg in
            guard let self else { return }
            self.flagsLock.lock()
            let wantPreview = self.previewWantedFlag
            let wantDetect = self.detectWantedFlag
            let wantPresence = self.presenceWantedFlag
            let matchFace = self.faceWanted
            let fastPres = self.fastPresenceFlag
            let flipV = self.flipVerticalFlag
            self.flagsLock.unlock()
            self.vision.process(
                jpeg: jpeg,
                wantPreview: wantPreview,
                detectHand: wantDetect,
                detectPresence: wantPresence, matchFace: matchFace, fastPresence: fastPres,
                flipVertical: flipV
            )
        }
        usb.onError = { [weak self] msg in
            Task { @MainActor [weak self] in
                guard let self, self.live else { return }
                self.usbError = msg
                if !self.online { self.status = msg }
            }
        }
        vision.onPreview = { [weak self] image, stamp in
            Task { @MainActor [weak self] in
                guard let self, self.live else { return }
                self.frameTimes.append(stamp)
                self.frameTimes.removeAll { stamp - $0 > 1.5 }
                self.previewFPS = Double(self.frameTimes.count) / 1.5
                if self.cameraPreviewOn || self.isCalibrating {
                    self.pendingImage = image
                } else if self.previewImage != nil {
                    self.pendingImage = nil
                    self.previewImage = nil
                }
            }
        }
        usb.onNearby = { [weak self] address in
            Task { @MainActor in
                guard let self, self.pairing else { return }
                self.pairing = false
                self.candidate = address ?? ""
                self.pairingHint = address == nil ? "未找到唯一强信号，原地址已保留" : "确认属于自己后再使用"
            }
        }
        vision.onPresence = { [weak self] detected, motion, stamp, vector, scene in
            Task { @MainActor [weak self] in
                self?.observe(detected, motion, stamp, vector, scene)
            }
        }
        vision.onPose = { [weak self] pose in
            Task { @MainActor [weak self] in
                self?.handlePose(pose)
            }
        }
    }

    private func handleCameraPresence(detected: Bool, stamp: Double) {
        guard live, online, options.cameraPresence else { return }
        if detected {
            lastPersonSeen = stamp
            presenceStatus = "桌前有人"
            if cameraAway {
                cameraAway = false
                if visit.admitted || !options.ownerOnlyWake || !options.radar || radar.state != .away {
                    away = false
                    action = "摄像头：欢迎回来"
                    welcome()
                    recordEvent("摄像头离席感知：欢迎回来")
                    flashIsland("person.fill.checkmark", "欢迎回来", duration: 1.8)
                }
            }
        } else {
            let absent = stamp - lastPersonSeen
            let remaining = max(0, options.presenceDelay - absent)
            if remaining > 0 {
                presenceStatus = "未见人 · \(Int(ceil(remaining)))s 后熄灯"
            } else if !cameraAway {
                cameraAway = true
                away = true
                action = "摄像头：离席熄灯"
                engine.collapse = now
                recordEvent("摄像头离席感知：已熄灯")
                flashIsland("moon.zzz.fill", "离席 · 熄灯", duration: 1.8)
            } else {
                presenceStatus = "已离席 · 熄灯"
            }
        }
    }

    private func handlePose(_ pose: HandPoseResult) {
        guard live else { return }
        guard online, pose.timestamp >= started, now - pose.timestamp < 0.15 else { return }
        if cameraPreviewOn {
            poseTimes.append(pose.timestamp)
            poseTimes.removeAll { pose.timestamp - $0 > 1.5 }
            let rate = Int((Double(poseTimes.count)/1.5).rounded())
            if handFPS != rate { handFPS = rate }
        }
        if pose.palm != nil && pose.motion != nil { lastHandSeen = pose.timestamp }
        if cameraPreviewOn || isCalibrating {
            previewLandmarks = pose.landmarks
            previewPalm = pose.palm
            previewFist = pose.isFist
        } else if !previewLandmarks.isEmpty {
            previewLandmarks = []
            previewPalm = nil
        }

        if let m = pose.motion {
            telemetryLine = String(
                format: "x=%.2f y=%.2f s=%.2f fist=%.2f fan=%.2f",
                m.x, m.y, m.scale, m.fistRatio, douyinEngine.lastFanScore
            )
        } else {
            telemetryLine = "未检测到手"
        }
        if isRecordingTrace {
            if pose.timestamp >= traceStart {
                clip.append(pose,elapsed:pose.timestamp-traceStart,extractor:extractor)
            }
            return
        }
        guard !enrolling, pose.timestamp >= blockHandUntil, now-pose.timestamp < 0.32 else { return }
        // Calibration intercepts fan cycles before normal Douyin dispatch
        if isCalibrating {
            if let m = pose.motion {
                handleCalibrationFrame(m, stamp: pose.timestamp)
            }
            return
        }

        guard online, !away, let target = playbackTarget else { return }
        let douyin = target == .douyin
        if dragInDouyin != douyin {
            pinch = PinchDrag()
            air = AirControl()
            douyinEngine.reset()
            latestHand = nil
            dragInDouyin = douyin
        }
        let contact = pose.contact.map {
            FingerContact(x:options.mirror ? 1-$0.x : $0.x, gap:$0.gap)
        }
        let seek = options.seek && !douyin
        let player = MusicManager.shared
        let current = seek ? player.estimatedPlaybackPosition()/max(1,player.songDuration)
                           : Double(VolumeManager.shared.rawVolume)
        let change = pinch.input(contact, time:pose.timestamp, current:current)
        if pinch.reservesInput(at:pose.timestamp) {
            latestHand = nil
            air = AirControl()
            douyinEngine.reset()
            if let value = change { perform(.move(value),douyinMode:douyin) }
            if pinch.held {
                let amount = Int((min(1,max(0,change ?? current))*100).rounded())
                handStatus = (seek ? "捏合 · 进度 " : "捏合 · 音量 ") + String(amount) + "%"
            } else {
                handStatus = contact.map { $0.gap <= 0.23 } == true ? "捏合中" : "已松开"
            }
            return
        }
        let acceptedFist = options.fistEnabled && (pose.motion.map { douyinEngine.model.acceptsFist(pose.isFist, $0) } ?? false)
        if let palm = pose.palm, let motion = pose.motion, motion.openPalm || acceptedFist {
            latestHand = (x:palm.x,y:palm.y,fist:acceptedFist,stamp:pose.timestamp)
        } else {
            latestHand = nil
        }

        if douyin {
            if let dir = douyinEngine.update(motion: pose.motion, timeSeconds: pose.timestamp) {
                air = AirControl(); latestHand = nil; blockHandUntil = now + 0.10
                let res = WirelessDouyinEngine.sendKey(dir)
                if res.ok {
                    let label = dir == .next ? "抖音 · 下一个" : "抖音 · 上一个"
                    action = label
                    recordEvent("\(label) (fan=\(String(format: "%.2f", douyinEngine.lastFanScore)))")
                    flashIsland(dir == .next ? "arrow.down.circle.fill" : "arrow.up.circle.fill", label)
                } else {
                    let msg = "按键被拦截：\(res.error ?? "请授权辅助功能")"
                    action = msg
                    recordEvent(msg)
                    flashIsland("exclamationmark.triangle.fill", "需辅助功能权限", duration: 2.0)
                }
                engine.direction = dir == .next ? 1 : -1
                engine.meteor = now
            }
            handStatus = douyinEngine.stateLabel
        }
    }

    private var needsVideoStream: Bool {
        let seated = options.ownerOnlyWake ? visit.admitted : !cameraAway
        let presenceNeedsVideo = options.cameraPresence && !(seated && hasRecentMacInput(within: 15.0))
        return online && ((cameraPreviewOn && isWindowVisible) || collecting || options.gestures || presenceNeedsVideo ||
            (options.douyinGestures && WirelessDouyinEngine.isDouyinFrontmost))
    }

    func start() {
        guard timer == nil else { return }
        tick()
        let clock = Timer(timeInterval: live ? 0.03 : 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(clock, forMode: .common)
        timer = clock
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        disconnect()
    }

    func disconnect() {
        if learningChair { stopChair() }
        if isRecordingTrace { finishRecordingTrace(save:false) }
        if enrolling { cancelOwner() }
        pairing = false
        usb.stop()
        live = false
        cameraPreviewOn = false
        calibration = .idle
        if options.gestures { options.gestures = false }

        lockEnabled = false
        status = "未连接"
        action = "请在设备页连接灯带"
        usbError = ""
        reset()
        if timer != nil { timer?.invalidate(); timer = nil; start() }
    }

    func reset() {
        level = nil
        diagnostics = nil
        usbBaud = nil
        ledFPS = nil
        latency = nil
        online = false
        lights = []
        previousBeatCount = 0
        smoothBeat = 0
        flowVelocity = 0
        smoothBands = [Double](repeating: 0, count: 5)
        seatEvidence = SeatEvidence()
        visit = SeatVisit()
        pinch = PinchDrag()
        engine = LightEngine()
        engine.palette = palette
        air = AirControl()
        douyinEngine.reset()
        radar = DeskRadar()
        cameraAway = options.cameraPresence && options.ownerOnlyWake
        away = cameraAway
        if cameraAway { faceStatus = "等待本人入座" }
        cachedBeacon = DeskWire.address(options.beacon)
        syncAtomicFlags()
        lastPersonSeen = now
        ack = -100
        sent.removeAll()
        pendingImage = nil
        previewImage = nil
        previewLandmarks = []
        previewPalm = nil
        previewFist = false
        handFPS = 0
        poseTimes.removeAll()
        previewFPS = 0
        frameTimes.removeAll()
        latestHand = nil
        renderedLights = [Glow](repeating: .black, count: 60)
        uiTickCounter = 0
    }

    private func hasRecentMacInput(within seconds: Double) -> Bool {
        if let any = CGEventType(rawValue: ~0) {
            return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any) < seconds
        }
        return !dIdleEnough()
    }

    private func dIdleEnough() -> Bool {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) > 5 &&
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved) > 5
    }

    func connectIfAuto() {
        guard options.autoConnect, !live else { return }
        connect()
    }

    func connect() {
        reset()
        started = now
        live = true
        usbError = ""
        timer?.invalidate()
        timer = nil
        action = "正在直连 ESP32-CAM"
        status = "正在握手 ESP32-CAM（USB 直连）"
        usb.start()
        start()
    }

    private func handleReply(_ data: Data) {
        guard live else { return }
        if let reply = DeskReply(data),
           let stamp = sent.removeValue(forKey: reply.sequence),
           now - stamp < 1.2, stamp > lastReplyStamp {
            lastReplyStamp = stamp
            ack = now
            let ms = Int((ack - stamp) * 1000)
            if isWindowVisible && latency != ms { latency = ms }
            if isWindowVisible && ledFPS != reply.ledFPS { ledFPS = reply.ledFPS }
            diagnostics = reply.flags
            usbError = ""
            if !online { action = "已直连 · 60 颗灯珠" }
            online = true
            if options.radar, let db = reply.rssi {
                measure(Double(db), ack)
            }
        }
    }

    func measure(_ db: Double, _ t: Double) {
        if radar.sample(db, time: t, reference: options.reference, delay: options.awayDelay) {
            // Weak radio alone must not end a verified, occupied visit.
            if options.cameraPresence && (chairReady || visit.admitted || (!cameraAway && now - lastPersonSeen < options.presenceDelay)) {
                lockEnabled = false
                return
            }
            away = true
            engine.collapse = now
            action = "离开 · 熄灯"
            recordEvent("BLE 雷达：离开熄灯")
            flashIsland("moon.zzz.fill", "离开 · 熄灯", duration: 1.8)
            if live && lockEnabled && AXIsProcessTrusted() && dIdleEnough() {
                lockEnabled = false
                for down in [true, false] {
                    let key = CGEvent(keyboardEventSource: nil, virtualKey: 12, keyDown: down)
                    key?.flags = [.maskCommand, .maskControl]
                    key?.post(tap: .cghidEventTap)
                }
                action = "已请求锁屏"
            } else if live && lockEnabled {
                action = "已熄灯 · 本次跳过锁屏"
            }
            lockEnabled = false
        }
        if radar.state == .near && away && !cameraAway {
            away = false
            welcome()
            action = "欢迎回来"
            recordEvent("BLE 雷达：欢迎回来")
            flashIsland("person.fill.checkmark", "欢迎回来", duration: 1.8)
        }
    }

    private var playbackTarget: DeskPlayback? {
        DeskPlayback.target(front: WirelessDouyinEngine.isDouyinFrontmost,
                            global: options.gestures, video: options.douyinGestures)
    }

    private func feedback(_ source: DeskPlayback) {
        guard live, !away else { return }
        engine.feedbackAt = now
        engine.feedbackSource = source
        action = source == .douyin ? "抖音 · 播放/暂停" : "音乐 · 播放/暂停"
        recordEvent(action)
        flashIsland("playpause.fill", action)
    }

    private func toggleDeskMusic() {
        let player = MusicManager.shared
        let current = player.bundleIdentifier
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        if let id = DeskPlayback.musicApp(current:current, running:running) {
            // Only two known app identifiers can reach this command. Never fall
            // back to a global media key if an app-specific request fails.
            Task { @MainActor [weak self] in
                guard let self, self.live, !self.away, self.playbackTarget == .music else { return }
                do {
                    try await AppleScriptHelper.executeVoid("tell application id \"\(id)\" to playpause")
                    self.feedback(.music)
                } catch {
                    self.action = "无法控制音乐播放器，请检查自动化权限"
                    self.recordEvent(self.action)
                }
            }
        } else if let current, !current.isEmpty, !current.hasPrefix(DeskPlayback.douyinID) {
            player.playPause()
            feedback(.music)
        } else {
            action = "请先选择音乐播放器"
        }
    }

    func perform(_ command: HandCommand, douyinMode: Bool = false) {
        guard live, online, (options.gestures || douyinMode), !away, !isCalibrating else { return }
        let t = now
        switch command {
        case .move(let v):
            level = v
            let label = (douyinMode || !options.seek ? "音量 " : "进度 ") + "\(Int(v * 100))%"
            action = label
            if t - lastVolumeHUDAt > 0.35 {
                lastVolumeHUDAt = t
                flashIsland(douyinMode || !options.seek ? "speaker.wave.2.fill" : "slider.horizontal.3", label, duration: 1.0)
            }
            guard t - lastAction > (options.seek && !douyinMode ? 0.18 : 0.07) else { return }
            lastAction = t
            let player = MusicManager.shared
            if options.seek && !douyinMode {
                guard player.songDuration > 0 else {
                    level = nil
                    action = "当前媒体无法定位进度"
                    return
                }
                player.seek(to: v * player.songDuration)
            } else {
                VolumeManager.shared.setAbsolute(Float(v))
            }
            engine.showAdjustment(v, at:t)
        case .skip(let dir):
            guard options.swipeTracks, !douyinMode else { return }
            let label = dir > 0 ? "下一首" : "上一首"
            action = label
            recordEvent("音乐 · \(label)")
            flashIsland(dir > 0 ? "forward.fill" : "backward.fill", label)
            engine.direction = dir
            engine.meteor = t
            if live {
                if dir > 0 { MusicManager.shared.nextTrack() } else { MusicManager.shared.previousTrack() }
            }
        case .pause:
            let expected: DeskPlayback = douyinMode ? .douyin : .music
            guard options.fistEnabled, playbackTarget == expected else { return }
            if douyinMode {
                let result = WirelessDouyinEngine.sendKey(.playPause)
                if result.ok { feedback(.douyin) }
                else {
                    action = result.error ?? "抖音未响应"
                    recordEvent(action)
                }
            } else {
                toggleDeskMusic()
            }
        }
    }

    func tick() {
        let t = now
        if learningChair && (!online || !options.cameraPresence || t-chairStart > 22) {
            stopChair("未采到稳定空座，保留原设置")
        }
        if enrolling && t - enrollStart > 30 { cancelOwner(); faceStatus = "录入超时，请调整光线后重试" }
        if isRecordingTrace { secondsLeft = max(0,Int(ceil(traceStopAt-t))) }
        if isRecordingTrace && t >= traceStopAt {
            finishRecordingTrace()
        }
        let player = MusicManager.shared
        let playing = player.isPlaying
        let sample = MusicAudioAnalyzer.shared.sample(isPlaying: playing)
        let valid = playing && sample.isLiveAudio
        let rawBeat = valid ? Double(sample.beatPulse) : 0
        let rawBands = valid ? sample.barLevels(count: 5).map { Double($0) } : []
        let source = playing ? (valid ? "系统音频" : "等待真实音频") : "未播放"
        if source != audio { audio = source }
        let title = playing ? player.songTitle : ""
        if track != title { track = title }
        let colors = player.coverPalette
        if colors != palette {
            palette = colors
            engine.palette = colors
            engine.colorStep = 0
        }
        let album = colors.first ?? Glow.hue(options.hue)
        guard live else { return }
        if let last = poseTimes.last, t - last > 1.5 { handFPS = 0; poseTimes.removeAll() }
        if let last = frameTimes.last, t - last > 1.5 { previewFPS = 0; frameTimes.removeAll() }
        let current = options.seek ? player.estimatedPlaybackPosition() / max(1, player.songDuration) : Double(VolumeManager.shared.rawVolume)
        if !engine.adjusting(at:t) {
            let nextLevel = options.seek && player.songDuration <= 0 ? nil : min(1, max(0, current))
            if nextLevel != level { level = nextLevel }
        }
        if t - ack >= 2.2 && online {
            online = false
            diagnostics = nil
            ledFPS = nil
        latency = nil
            action = "等待 USB 自动重连…"
            suspendInput()
        }
        if !online && t - ack >= options.presenceDelay && visit.admitted {
            if options.cameraPresence && options.ownerOnlyWake {
                seatEvidence = SeatEvidence()
                visit = SeatVisit()
                cameraAway = true
                away = true
                faceStatus = "重连后重新确认"
            }
        }
        let message = online ? "设备在线（USB 直连）" : (usbError.isEmpty ? "正在自动连接 ESP32-CAM…" : usbError)
        if status != message { status = message }
        if !online && (lockEnabled || radar.filtered != nil) { lockEnabled = false; radar = DeskRadar() }

        cachedBeacon = DeskWire.address(options.beacon)
        syncAtomicFlags()
        let camReady = diagnostics.map { $0 & 1 != 0 } ?? true
        let target = playbackTarget
        let douyinActive = target == .douyin
        if dragInDouyin != douyinActive || target == nil {
            latestHand = nil
            air = AirControl()
            pinch = PinchDrag()
            dragInDouyin = douyinActive
        }
        if !collecting && online && !away && camReady && target != nil {
            if !douyinActive { douyinEngine.reset() }
            if pinch.held && !pinch.reservesInput(at:t) {
                pinch.release(t)
                handStatus = "已松开"
            }
            if let hand = latestHand, t - hand.stamp < 0.32, hand.stamp > lastConsumed {
                lastConsumed = hand.stamp
                let x = options.mirror ? 1.0 - hand.x : hand.x
                let curVal = douyinActive ? Double(VolumeManager.shared.rawVolume) : current
                if let cmd = air.input(x: x, fist: hand.fist, time: hand.stamp, current: curVal, swipeTracks: options.swipeTracks && !douyinActive) {
                    perform(cmd, douyinMode: douyinActive)
                }
                if !douyinActive {
                    handStatus = hand.fist ? "握拳（暂停/继续）" : "手掌 \(Int(x * 100))%"
                }
            } else if !engine.adjusting(at:t) && !douyinActive && !pinch.reservesInput(at:t) {
                handStatus = "等待手掌"
            }
        } else if !isCalibrating {
            pinch = PinchDrag()
            air = AirControl()
            douyinEngine.reset()
            handStatus = away ? "离席中 · 请先入座" : (cameraPreviewOn ? "仅预览画面" : "手势待机")
        }

        if valid {
            if sample.beatCount != previousBeatCount {
                previousBeatCount = sample.beatCount
                let strength = max(0.40, min(1.0, Double(sample.beatStrength)))
                if sample.beatAge < 0.15 {
                    engine.strike(time:t-sample.beatAge,strength:strength)
                }
                smoothBeat = max(smoothBeat, strength)
                flowVelocity = min(0.16, flowVelocity + 0.095 * strength)
            } else {
                smoothBeat = max(smoothBeat * 0.94, rawBeat * 0.60)
                flowVelocity *= 0.93
            }
            for i in 0..<min(5, rawBands.count) {
                let target = rawBands[i]
                let alpha = target > smoothBands[i] ? 0.20 : 0.075
                smoothBands[i] += (target - smoothBands[i]) * alpha
            }
        } else {
            smoothBeat *= 0.92
            flowVelocity *= 0.90
            for i in 0..<5 { smoothBands[i] *= 0.92 }
        }
        engine.flowPhase += 0.016 + flowVelocity
        radar.expire(t)
        if radar.state == .unknown && lockEnabled { lockEnabled = false }
        engine.dark = away || !power
        engine.presenceLevel = min(1, max(0, (t-engine.welcomeAt)/0.98))
        let activeBands = valid ? smoothBands : []
        let targetFrame = engine.render(options, time: t, album: album, beat: smoothBeat, bands: activeBands)
        for i in 0..<60 {
            let cur = renderedLights[i]
            let dst = targetFrame[i]
            let gentle = options.mode == .album && !engine.dark && !engine.adjusting(at:t) && t - engine.meteor > 0.72 && t - engine.feedbackAt > 0.65
            let ar = gentle ? 0.16 : (dst.r > cur.r ? 0.26 : 0.14)
            let ag = gentle ? 0.16 : (dst.g > cur.g ? 0.26 : 0.14)
            let ab = gentle ? 0.16 : (dst.b > cur.b ? 0.26 : 0.14)
            renderedLights[i] = Glow(
                r: cur.r + (dst.r - cur.r) * ar,
                g: cur.g + (dst.g - cur.g) * ag,
                b: cur.b + (dst.b - cur.b) * ab
            )
        }
        uiTickCounter &+= 1
        if online && isWindowVisible {
            if uiTickCounter.isMultiple(of: 3) || (cameraPreviewOn && cameraMode == 0 && pendingImage != nil) {
                if cameraPreviewOn || isCalibrating {
                    if let image = pendingImage { previewImage = image }
                } else if previewImage != nil { previewImage = nil }
                pendingImage = nil
                lights = renderedLights
            }
        } else if !online && !lights.isEmpty {
            lights = []
        } else {
            pendingImage = nil
        }

        let videoOn = needsVideoStream
        // USB is full duplex. A JPEG in flight does not consume TX slots.
        sequence &+= 1
        sent[sequence] = t
        let beaconTarget = options.radar ? cachedBeacon : nil
        let payload = DeskWire.frame(renderedLights, beacon: beaconTarget, sequence: sequence)
        usb.sendFrame(payload, video: videoOn)
    }
}
