import SwiftUI

@MainActor final class DeskSession: ObservableObject {
    @Published var options = DeskOptions() {
        didSet {
            if oldValue.beacon != options.beacon || oldValue.radar != options.radar ||
                oldValue.reference != options.reference || oldValue.awayDelay != options.awayDelay {
                lockEnabled = false
                radar = DeskRadar()
                away = false
                sent.removeAll()
            }
            if oldValue.seek != options.seek || oldValue.mirror != options.mirror ||
                oldValue.flipVertical != options.flipVertical ||
                oldValue.gestures != options.gestures || oldValue.douyinGestures != options.douyinGestures {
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
    @Published var action = "请在设备页连接灯带"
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

    var previousBeat = 0.0
    var previousBeatCount: UInt64 = 0
    var smoothBeat = 0.0
    var flowVelocity = 0.0
    var smoothBands = [Double](repeating: 0, count: 5)
    var engine = LightEngine()
    var air = AirControl()
    var douyinEngine = WirelessDouyinEngine(threshold: 0.44)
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
        syncAtomicFlags()
        setupCallbacks()
    }

    private func syncAtomicFlags() {
        let wantPreview = cameraPreviewOn
        let wantDetect = cameraPreviewOn || options.gestures || (options.douyinGestures && WirelessDouyinEngine.isDouyinFrontmost)
        flagsLock.lock()
        flipVerticalFlag = options.flipVertical
        previewWantedFlag = wantPreview
        detectWantedFlag = wantDetect
        flagsLock.unlock()
    }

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
            let flipV = self.flipVerticalFlag
            self.flagsLock.unlock()
            self.vision.process(jpeg: jpeg, wantPreview: wantPreview, detectHand: wantDetect, flipVertical: flipV)
        }
        usb.onError = { [weak self] msg in
            Task { @MainActor [weak self] in
                guard let self, self.live else { return }
                self.usbError = msg
                if !self.online {
                    self.status = msg
                }
            }
        }
        vision.onPreview = { [weak self] image, stamp in
            Task { @MainActor [weak self] in
                guard let self, self.live else { return }
                self.frameTimes.append(stamp)
                self.frameTimes.removeAll { stamp - $0 > 1.5 }
                self.previewFPS = Double(self.frameTimes.count) / 1.5
                if self.cameraPreviewOn {
                    self.previewImage = image
                } else if self.previewImage != nil {
                    self.previewImage = nil
                }
            }
        }
        vision.onPose = { [weak self] pose in
            Task { @MainActor [weak self] in
                guard let self, self.live else { return }
                if self.cameraPreviewOn {
                    self.previewLandmarks = pose.landmarks
                    self.previewPalm = pose.palm
                    self.previewFist = pose.isFist
                } else if !self.previewLandmarks.isEmpty {
                    self.previewLandmarks = []
                    self.previewPalm = nil
                }
                if let palm = pose.palm {
                    self.latestHand = (x: palm.x, y: palm.y, fist: pose.isFist, stamp: self.now)
                }
                // Feed 挥掌's original WirelessGestureEngine at exact camera frame cadence
                if self.online && !self.away && self.options.douyinGestures && WirelessDouyinEngine.isDouyinFrontmost {
                    if let dir = self.douyinEngine.update(motion: pose.motion, timeSeconds: pose.timestamp) {
                        let res = WirelessDouyinEngine.sendKey(dir)
                        self.paused = false
                        self.action = res.ok
                            ? (dir == .next ? "抖音 · 下一个视频" : "抖音 · 上一个视频")
                            : "抖音按键被拦截：\(res.error ?? "请授权辅助功能")"
                        self.engine.direction = dir == .next ? 1 : -1
                        self.engine.meteor = self.now
                    }
                    self.handStatus = self.douyinEngine.stateLabel
                }
            }
        }
    }

    private var needsVideoStream: Bool {
        online && (cameraPreviewOn || options.gestures || (options.douyinGestures && WirelessDouyinEngine.isDouyinFrontmost))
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
        if radar.state == .near && away { away = false; action = "欢迎回来" }
    }

    func perform(_ command: HandCommand, douyinMode: Bool = false) {
        guard live, online, (options.gestures || douyinMode), !away else { return }
        let t = now
        switch command {
        case .move(let v):
            level = v
            action = (douyinMode || !options.seek ? "音量 " : "进度 ") + "\(Int(v * 100))%"
            engine.position = v
            engine.handTime = t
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
            // In Douyin foreground, vertical wave/fan switches videos; ignore horizontal skip so background music isn't touched.
            guard !douyinMode else { return }
            action = dir > 0 ? "下一首" : "上一首"
            engine.direction = dir
            engine.meteor = t
            paused = false
            if live {
                if dir > 0 { MusicManager.shared.nextTrack() } else { MusicManager.shared.previousTrack() }
            }
        case .pause:
            if douyinMode {
                // Toggle Douyin video play/pause via Spacebar!
                let res = WirelessDouyinEngine.sendKey(.playPause)
                paused.toggle()
                if paused {
                    engine.collapse = t
                } else {
                    engine.direction = 1
                    engine.meteor = t
                }
                action = res.ok
                    ? (paused ? "握拳 · 抖音已暂停" : "握拳 · 抖音继续播放")
                    : "抖音暂停/继续被拦截：\(res.error ?? "请授权自动化权限")"
            } else {
                let player = MusicManager.shared
                if player.isPlaying {
                    paused = true
                    engine.collapse = t
                    action = "握拳 · 已暂停"
                    player.pause()
                } else {
                    paused = false
                    engine.direction = 1
                    engine.meteor = t
                    action = "握拳 · 继续播放"
                    player.play()
                }
            }
        }
    }

    func tick() {
        let t = now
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

        // Unified gesture routing:
        // - In Douyin foreground: vertical wave/fan switches videos (in onPose) + AirControl handles fist Play/Pause & horizontal volume!
        // - Outside Douyin: AirControl handles horizontal volume/seek, horizontal flick skip track, and fist Play/Pause toggle!
        syncAtomicFlags()
        let camReady = diagnostics.map { $0 & 1 != 0 } ?? true
        let douyinActive = options.douyinGestures && WirelessDouyinEngine.isDouyinFrontmost
        if online && !away && camReady && (douyinActive || options.gestures) {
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
        } else {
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
        // Velvet-smooth per-pixel glide at 50 FPS (zero harsh jumps or eye-straining strobing)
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

        // Share UART bandwidth cleanly: 50 FPS LED when idle, ~12 FPS LED while streaming camera video
        // so ESP32-CAM achieves maximum ~14 FPS for crisp gesture tracking.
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
