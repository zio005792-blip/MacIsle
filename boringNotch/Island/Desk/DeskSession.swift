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
                lockEnabled = false
                radar = DeskRadar()
                if !options.cameraPresence { away = false }
                sent.removeAll()
            }
            if oldValue.cameraPresence != options.cameraPresence {
                cameraAway = false
                lastPersonSeen = now
                presenceStatus = options.cameraPresence ? "摄像头感知中…" : "未开启"
                if !options.cameraPresence && !options.radar { away = false }
            }
            if oldValue.seek != options.seek || oldValue.mirror != options.mirror ||
                oldValue.flipVertical != options.flipVertical ||
                oldValue.gestures != options.gestures || oldValue.douyinGestures != options.douyinGestures ||
                oldValue.cameraPresence != options.cameraPresence {
                air = AirControl()
                douyinEngine.reset()
                syncAtomicFlags()
            }
            var saved = options
            saved.gestures = false
            saved.radar = false
            UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: "desk.v1")
        }
    }
    @Published var lights = [Glow]()
    @Published var radar = DeskRadar()
    @Published var action = "正在自动连接 ESP32-CAM"
    @Published var level: Double?
    @Published var diagnostics: UInt8?
    @Published var latency: Int?
    @Published var online = false
    @Published var track = ""
    @Published var live = false
    @Published var lockEnabled = false
    @Published var status = "未连接"
    @Published var audio = "未播放"
    @Published var power = true
    @Published var handStatus = "手势待机"

    // Built-in live ESP32-CAM preview & hand overlay state
    @Published var cameraPreviewOn = false {
        didSet { syncAtomicFlags() }
    }
    @Published var previewImage: NSImage?
    @Published var previewLandmarks: [CGPoint] = []
    @Published var previewPalm: CGPoint?
    @Published var previewFist = false
    @Published var previewFPS: Double = 0
    @Published var usbError: String = ""

    // Step 3: Gesture diagnostics recorder
    @Published var telemetryLine = "待机"
    @Published var recentEvents: [String] = []
    @Published var isRecordingTrace = false
    @Published var lastTraceSummary = ""
    private var traceLines: [String] = []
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

    var previousBeat = 0.0
    var previousBeatCount: UInt64 = 0
    var smoothBeat = 0.0
    var flowVelocity = 0.0
    var smoothBands = [Double](repeating: 0, count: 5)
    var engine = LightEngine()
    var air = AirControl()
    var douyinEngine = WirelessDouyinEngine(model: .load())
    var now: Double { ProcessInfo.processInfo.systemUptime }
    var away = false
    var paused = false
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
    private var frameTimes: [Double] = []
    private var latestHand: (x: Double, y: Double, fist: Bool, stamp: Double)?
    private var renderedLights = [Glow](repeating: .black, count: 60)
    private var uiTickCounter = 0

    init() {
        if let data = UserDefaults.standard.data(forKey: "desk.v1"),
           var saved = try? JSONDecoder().decode(DeskOptions.self, from: data) {
            saved.gestures = false
            saved.radar = false
            options = saved
        }
        isCustomFanModel = douyinEngine.model.isCustom
        presenceStatus = options.cameraPresence ? "摄像头感知中…" : "未开启"
        lastPersonSeen = now
        syncAtomicFlags()
        setupCallbacks()
    }

    private func syncAtomicFlags() {
        let calibrating = isCalibrating
        let wantPreview = cameraPreviewOn || calibrating
        let wantDetect = cameraPreviewOn || calibrating || options.gestures ||
            (options.douyinGestures && WirelessDouyinEngine.isDouyinFrontmost)
        let wantPresence = options.cameraPresence
        flagsLock.lock()
        flipVerticalFlag = options.flipVertical
        previewWantedFlag = wantPreview
        detectWantedFlag = wantDetect
        presenceWantedFlag = wantPresence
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
        if isRecordingTrace {
            traceLines.append("{\"t\":\(String(format: "%.3f", now)),\"event\":\"\(text)\"}")
        }
    }

    // MARK: - Diagnostics Recorder (Step 3)

    func startRecordingTrace(seconds: Double = 10.0) {
        traceLines.removeAll()
        isRecordingTrace = true
        traceStopAt = now + seconds
        lastTraceSummary = "录制中（\(Int(seconds))s）…"
        recordEvent("开始录制手势诊断日志")
    }

    private func finishRecordingTrace() {
        isRecordingTrace = false
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("desk-gesture-trace.jsonl")
        let body = traceLines.joined(separator: "\n") + "\n"
        do {
            try body.write(to: url, atomically: true, encoding: .utf8)
            lastTraceSummary = "已保存 \(traceLines.count) 条 → desk-gesture-trace.jsonl"
        } catch {
            lastTraceSummary = "保存失败：\(error.localizedDescription)"
        }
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
            let flipV = self.flipVerticalFlag
            self.flagsLock.unlock()
            self.vision.process(
                jpeg: jpeg,
                wantPreview: wantPreview,
                detectHand: wantDetect,
                detectPresence: wantPresence,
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
                    self.previewImage = image
                } else if self.previewImage != nil {
                    self.previewImage = nil
                }
            }
        }
        vision.onPresence = { [weak self] detected, stamp in
            Task { @MainActor [weak self] in
                self?.handleCameraPresence(detected: detected, stamp: stamp)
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
                if !options.radar || radar.state != .away {
                    away = false
                    action = "摄像头：欢迎回来"
                    engine.direction = 1
                    engine.meteor = now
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
            if isRecordingTrace {
                traceLines.append(String(
                    format: "{\"t\":%.3f,\"x\":%.3f,\"y\":%.3f,\"s\":%.3f,\"fist\":%@,\"ratio\":%.2f,\"fanA\":%.3f,\"open\":%@}",
                    pose.timestamp, m.x, m.y, m.scale, pose.isFist ? "true" : "false",
                    m.fistRatio, m.fanA, m.openPalm ? "true" : "false"
                ))
            }
        } else {
            telemetryLine = "未检测到手"
        }

        if let palm = pose.palm {
            latestHand = (x: palm.x, y: palm.y, fist: pose.isFist, stamp: now)
        }

        // Calibration intercepts fan cycles before normal Douyin dispatch
        if isCalibrating {
            if let m = pose.motion {
                handleCalibrationFrame(m, stamp: pose.timestamp)
            }
            return
        }

        if online && !away && options.douyinGestures && WirelessDouyinEngine.isDouyinFrontmost {
            if let dir = douyinEngine.update(motion: pose.motion, timeSeconds: pose.timestamp) {
                let res = WirelessDouyinEngine.sendKey(dir)
                paused = false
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
        online && (cameraPreviewOn || isCalibrating || options.gestures || options.cameraPresence ||
            (options.douyinGestures && WirelessDouyinEngine.isDouyinFrontmost))
    }

    func start() {
        guard timer == nil else { return }
        tick()
        let clock = Timer(timeInterval: live ? 0.02 : 0.5, repeats: true) { [weak self] _ in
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
        usb.stop()
        live = false
        cameraPreviewOn = false
        calibration = .idle
        if options.gestures { options.gestures = false }
        if options.radar { options.radar = false }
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
        latency = nil
        online = false
        lights = []
        previousBeat = 0
        previousBeatCount = 0
        smoothBeat = 0
        flowVelocity = 0
        smoothBands = [Double](repeating: 0, count: 5)
        engine = LightEngine()
        air = AirControl()
        douyinEngine.reset()
        radar = DeskRadar()
        away = false
        cameraAway = false
        lastPersonSeen = now
        paused = false
        ack = -100
        sent.removeAll()
        previewImage = nil
        previewLandmarks = []
        previewPalm = nil
        previewFist = false
        previewFPS = 0
        frameTimes.removeAll()
        latestHand = nil
        renderedLights = [Glow](repeating: .black, count: 60)
        uiTickCounter = 0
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
            latency = Int((ack - stamp) * 1000)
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
            away = true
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
        if radar.state == .near && away {
            away = false
            action = "欢迎回来"
            recordEvent("BLE 雷达：欢迎回来")
            flashIsland("person.fill.checkmark", "欢迎回来", duration: 1.8)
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
            engine.position = v
            engine.handTime = t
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
        case .skip(let dir):
            guard !douyinMode else { return }
            let label = dir > 0 ? "下一首" : "上一首"
            action = label
            recordEvent("音乐 · \(label)")
            flashIsland(dir > 0 ? "forward.fill" : "backward.fill", label)
            engine.direction = dir
            engine.meteor = t
            paused = false
            if live {
                if dir > 0 { MusicManager.shared.nextTrack() } else { MusicManager.shared.previousTrack() }
            }
        case .pause:
            if douyinMode {
                let res = WirelessDouyinEngine.sendKey(.playPause)
                paused.toggle()
                if paused { engine.collapse = t }
                else { engine.direction = 1; engine.meteor = t }
                let label = paused ? "抖音已暂停" : "抖音继续播放"
                action = res.ok ? "握拳 · \(label)" : "抖音暂停/继续被拦截：\(res.error ?? "请授权权限")"
                recordEvent(action)
                flashIsland(paused ? "pause.fill" : "play.fill", label)
            } else {
                let player = MusicManager.shared
                if player.isPlaying {
                    paused = true
                    engine.collapse = t
                    action = "握拳 · 已暂停"
                    recordEvent(action)
                    flashIsland("pause.fill", "已暂停")
                    player.pause()
                } else {
                    paused = false
                    engine.direction = 1
                    engine.meteor = t
                    action = "握拳 · 继续播放"
                    recordEvent(action)
                    flashIsland("play.fill", "继续播放")
                    player.play()
                }
            }
        }
    }

    func tick() {
        let t = now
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
        var album = Glow.hue(options.hue)
        if !player.songTitle.isEmpty, let c = player.avgColor.usingColorSpace(.sRGB) {
            album = Glow(r: c.redComponent, g: c.greenComponent, b: c.blueComponent)
        }
        guard live else { return }
        if playing && t - engine.collapse > 1 { paused = false }
        let current = options.seek ? player.estimatedPlaybackPosition() / max(1, player.songDuration) : Double(VolumeManager.shared.rawVolume)
        if t - engine.handTime > 0.7 {
            level = options.seek && player.songDuration <= 0 ? nil : min(1, max(0, current))
        }
        if t - ack >= 2.2 && online {
            online = false
            diagnostics = nil
            latency = nil
            action = "等待 USB 自动重连…"
        }
        let message = online ? "设备在线（USB 直连）" : (usbError.isEmpty ? "正在自动连接 ESP32-CAM…" : usbError)
        if status != message { status = message }
        if !online && (lockEnabled || radar.filtered != nil) { lockEnabled = false; radar = DeskRadar() }

        syncAtomicFlags()
        let camReady = diagnostics.map { $0 & 1 != 0 } ?? true
        let douyinActive = options.douyinGestures && WirelessDouyinEngine.isDouyinFrontmost
        if !isCalibrating && online && !away && camReady && (douyinActive || options.gestures) {
            if !douyinActive { douyinEngine.reset() }
            if let hand = latestHand, t - hand.stamp < 0.25 {
                let x = options.mirror ? 1.0 - hand.x : hand.x
                let curVal = douyinActive ? Double(VolumeManager.shared.rawVolume) : current
                if let cmd = air.input(x: x, fist: hand.fist, time: t, current: curVal) {
                    perform(cmd, douyinMode: douyinActive)
                }
                if !douyinActive || hand.fist {
                    engine.position = x
                    engine.handTime = t
                }
                if !douyinActive {
                    handStatus = hand.fist ? "握拳（暂停/继续）" : "手掌 \(Int(x * 100))%"
                }
            } else if t - engine.handTime > 0.7 && !douyinActive {
                handStatus = "等待手掌"
            }
        } else if !isCalibrating {
            air = AirControl()
            douyinEngine.reset()
            handStatus = cameraPreviewOn ? "仅预览画面" : "手势待机"
        }

        if valid {
            if sample.beatCount != previousBeatCount {
                previousBeatCount = sample.beatCount
                let strength = max(0.40, min(1.0, Double(sample.beatStrength)))
                if t - engine.pulse > 0.22 {
                    engine.pulse = t
                    engine.pulseStrength = strength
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
        previousBeat = rawBeat
        radar.expire(t)
        if radar.state == .unknown && lockEnabled { lockEnabled = false }
        engine.dark = paused || away || !power
        let activeBands = valid ? smoothBands : []
        let targetFrame = engine.render(options, time: t, album: album, beat: smoothBeat, bands: activeBands)
        for i in 0..<60 {
            let cur = renderedLights[i]
            let dst = targetFrame[i]
            let ar = dst.r > cur.r ? 0.26 : 0.14
            let ag = dst.g > cur.g ? 0.26 : 0.14
            let ab = dst.b > cur.b ? 0.26 : 0.14
            renderedLights[i] = Glow(
                r: cur.r + (dst.r - cur.r) * ar,
                g: cur.g + (dst.g - cur.g) * ag,
                b: cur.b + (dst.b - cur.b) * ab
            )
        }
        uiTickCounter &+= 1
        if online {
            if uiTickCounter % 2 == 0 { lights = renderedLights }
        } else if !lights.isEmpty {
            lights = []
        }

        let videoOn = needsVideoStream
        if !videoOn || uiTickCounter % 4 == 0 {
            sequence &+= 1
            sent[sequence] = t
            let target = options.radar ? DeskWire.address(options.beacon) : nil
            let payload = DeskWire.frame(renderedLights, beacon: target, sequence: sequence)
            usb.sendFrame(payload, video: videoOn)
        }
    }
}
