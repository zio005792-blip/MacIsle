//
//  MusicAudioAnalyzer.swift
//  MacIsle
//
//  Ultra-low-latency system audio analyzer built on CoreAudio Process Tap (macOS 14.2+)
//  and Accelerate vDSP:
//  - Time-domain 32-155 Hz Butterworth biquad rising-edge kick detector runs on every
//    128-sample micro-block (2.67 ms at 48 kHz) with zero FFT window group delay.
//  - 1024-pt Hann FFT (256-sample hop = 187.5 Hz) with per-band AGC and dynamic floor
//    subtraction drives fast, full-range spectrum bars.
//  - Latest telemetry lives behind an os_unfair_lock so native-VSync UI reads directly
//    without triggering SwiftUI @Published view-tree churn.
//

import Accelerate
import AppKit
import Combine
import CoreAudio
import Foundation
import os
import QuartzCore

struct AudioVisualSample {
    /// 5 normalized logarithmic frequency bands (sub-bass, bass, mid, presence, treble) in 0...1.
    var b0: CGFloat = 0
    var b1: CGFloat = 0
    var b2: CGFloat = 0
    var b3: CGFloat = 0
    var b4: CGFloat = 0
    /// Instant-attack decaying drum-beat envelope in 0...1.
    var beatPulse: CGFloat = 0
    /// Continuous smoothed low-end sub-bass energy in 0...1.
    var bassEnergy: CGFloat = 0
    /// Instant-impact damped horizontal micro-vibration (-1...1) on drum hits.
    var vibeX: CGFloat = 0
    /// Instant-impact damped vertical kick nudge + micro-vibration (-0.4...1.2) on drum hits.
    var vibeY: CGFloat = 0
    /// Ambient glow intensity in 0...1.
    var glow: CGFloat = 0
    /// Monotonic counter incremented once per detected drum beat (drives smooth spring impulse).
    var beatCount: UInt64 = 0
    /// Strength (0...1) of the most recent detected drum beat.
    var beatStrength: CGFloat = 0
    /// True when driven by real system audio samples (false when using rhythmic fallback).
    var isLiveAudio: Bool = false

    func barLevels(count: Int) -> [CGFloat] {
        switch count {
        case 4:
            // Keep all 4 bars independent so peaks never average each other out.
            return [
                b0,
                b1,
                b2,
                max(b3 * 0.92, b4),
            ]
        case 5:
            return [b0, b1, b2, b3, b4]
        default:
            let src = [b0, b1, b2, b3, b4]
            guard count > 0 else { return [] }
            return (0..<count).map { idx in
                let pos = Double(idx) / Double(max(1, count - 1)) * Double(src.count - 1)
                let lo = Int(floor(pos))
                let hi = min(src.count - 1, lo + 1)
                let frac = CGFloat(pos - Double(lo))
                return src[lo] * (1 - frac) + src[hi] * frac
            }
        }
    }
}

/// Lock-protected telemetry snapshot written by the DSP queue and read at native VSync by SwiftUI.
private struct RawAudioTelemetry {
    var bands: (Float, Float, Float, Float, Float) = (0, 0, 0, 0, 0)
    var subBass: Float = 0
    var lastBeatTime: CFTimeInterval = 0
    var lastBeatStrength: Float = 0
    var beatCount: UInt64 = 0
    var lastNonZeroAudioTime: CFTimeInterval = 0
    var lastTapStartTime: CFTimeInterval = 0
    var everReceivedLiveAudio: Bool = false
    var peakRMS: Float = 0
}

@MainActor
final class MusicAudioAnalyzer: ObservableObject {
    static let shared = MusicAudioAnalyzer()

    enum Status: Equatable {
        case idle
        case starting
        case live
        case silentOrUnauthorized
        case unavailable
    }

    @Published private(set) var status: Status = .idle

    private let engine = CoreAudioTapEngine()
    private var cancellables: Set<AnyCancellable> = []
    private var stopTask: Task<Void, Never>?
    private var statusPollTask: Task<Void, Never>?

    private init() {
        engine.onStatusHint = { [weak self] newStatus in
            Task { @MainActor [weak self] in
                self?.status = newStatus
            }
        }

        let music = MusicManager.shared
        music.$isPlaying
            .removeDuplicates()
            .sink { [weak self] playing in
                self?.handlePlaybackChanged(playing)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.stopImmediately()
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                guard let self, MusicManager.shared.isPlaying else { return }
                self.engine.restartIfRunning()
            }
            .store(in: &cancellables)

        if music.isPlaying {
            handlePlaybackChanged(true)
        }
    }

    private func handlePlaybackChanged(_ playing: Bool) {
        stopTask?.cancel()
        stopTask = nil

        if playing {
            startIfNeeded()
        } else {
            // Keep the tap warm briefly across track skips or quick pause/resume,
            // then tear down completely so macOS clears the audio-capture indicator.
            stopTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1600))
                guard !Task.isCancelled else { return }
                guard !MusicManager.shared.isPlaying else { return }
                self?.stopImmediately()
            }
        }
    }

    func startIfNeeded() {
        guard status == .idle || status == .unavailable || status == .silentOrUnauthorized else { return }
        status = .starting
        engine.start()
        startStatusMonitor()
    }

    /// Re-attempts creating the CoreAudio tap (e.g. after the user grants permission in System Settings).
    func retryTap() {
        engine.stop()
        status = .idle
        if MusicManager.shared.isPlaying {
            startIfNeeded()
        }
    }

    func stopImmediately() {
        stopTask?.cancel()
        stopTask = nil
        statusPollTask?.cancel()
        statusPollTask = nil
        engine.stop()
        status = .idle
    }

    private func startStatusMonitor() {
        statusPollTask?.cancel()
        statusPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                guard MusicManager.shared.isPlaying else { return }
                let snap = self.engine.snapshot()
                let now = CACurrentMediaTime()
                if snap.lastNonZeroAudioTime > 0 && (now - snap.lastNonZeroAudioTime) < 2.5 {
                    if self.status != .live { self.status = .live }
                } else if self.status == .starting && snap.lastTapStartTime > 0 && (now - snap.lastTapStartTime) > 1.8 {
                    self.status = .silentOrUnauthorized
                }
            }
        }
    }

    /// Opens System Settings › Privacy & Security › Screen & System Audio Recording.
    static func openAudioCaptureSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
        ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
        }
    }

    /// Non-blocking VSync frame sampler safe to call from Canvas / TimelineView on MainActor.
    nonisolated func sample(isPlaying: Bool) -> AudioVisualSample {
        let now = CACurrentMediaTime()
        let raw = engine.snapshot()

        guard isPlaying else {
            return AudioVisualSample()
        }

        let liveAge = raw.lastNonZeroAudioTime > 0 ? (now - raw.lastNonZeroAudioTime) : .infinity

        // Live real-time audio path: either currently receiving audio, or permission is already proven
        // to work (so genuine quiet moments / silent intros stay faithfully calm instead of faking motion).
        if raw.everReceivedLiveAudio {
            let decay: CGFloat = liveAge < 0.16 ? 1.0 : CGFloat(exp(-max(0, liveAge - 0.16) * 6.5))
            let b0 = CGFloat(raw.bands.0) * decay
            let b1 = CGFloat(raw.bands.1) * decay
            let b2 = CGFloat(raw.bands.2) * decay
            let b3 = CGFloat(raw.bands.3) * decay
            let b4 = CGFloat(raw.bands.4) * decay
            let bass = CGFloat(raw.subBass) * decay

            var pulse: CGFloat = 0
            var vibeX: CGFloat = 0
            var vibeY: CGFloat = 0

            let beatAge = now - raw.lastBeatTime
            if raw.lastBeatTime > 0 && beatAge >= 0 && beatAge < 0.35 {
                let s = CGFloat(raw.lastBeatStrength)
                // ZERO attack delay: immediate full-peak snap at beatAge == 0, crisp ~72 ms decay.
                pulse = s * CGFloat(exp(-beatAge * 13.8))

                // Instant-impact damped micro-vibration (cosine starts at peak on frame 0).
                if beatAge < 0.11 {
                    let sign: CGFloat = (raw.beatCount & 1) == 0 ? 1 : -1
                    let envX = CGFloat(exp(-beatAge * 32.0))
                    let envY = CGFloat(exp(-beatAge * 24.0))
                    vibeX = sign * s * envX * CGFloat(cos(beatAge * 175.0))
                    vibeY = s * (CGFloat(exp(-beatAge * 20.0)) * 0.90 + envY * CGFloat(cos(beatAge * 140.0)) * 0.30)
                }
            }

            let glow = min(1, pulse * 0.92 + bass * 0.28)
            return AudioVisualSample(
                b0: b0, b1: b1, b2: b2, b3: b3, b4: b4,
                beatPulse: pulse,
                bassEnergy: bass,
                vibeX: vibeX,
                vibeY: vibeY,
                glow: glow,
                beatCount: raw.beatCount,
                beatStrength: CGFloat(raw.lastBeatStrength),
                isLiveAudio: true
            )
        }

        // Graceful rhythmic fallback when System Audio permission hasn't been granted yet,
        // or on macOS < 14.2. Never freezes into flat dots.
        return syntheticSample(at: now)
    }

    private nonisolated func syntheticSample(at t: CFTimeInterval) -> AudioVisualSample {
        // Energetic ~120 BPM groove with full dynamic range for unauthorized fallback.
        let beatPeriod = 0.5
        let beatPos = t / beatPeriod
        let beatIdx = Int(floor(beatPos))
        let frac = beatPos - floor(beatPos)
        let age = frac * beatPeriod

        let accent: CGFloat = (beatIdx % 2 == 0) ? 0.85 : 0.55
        let pulse = accent * CGFloat(exp(-age * 13.5))
        let sign: CGFloat = (beatIdx % 2 == 0) ? 1 : -1
        let vibeX = age < 0.10 ? sign * accent * 0.65 * CGFloat(exp(-age * 32.0) * cos(age * 175.0)) : 0
        let vibeY = age < 0.12 ? accent * 0.65 * CGFloat(exp(-age * 20.0)) : 0

        func wave(_ speed: Double, _ phase: Double, _ beatBoost: CGFloat) -> CGFloat {
            let s1 = 0.5 + 0.5 * sin(t * speed + phase)
            let s2 = 0.5 + 0.5 * sin(t * speed * 1.67 + phase * 2.1)
            let shaped = pow(s1 * 0.65 + s2 * 0.35, 1.4)
            return max(0.05, min(1.0, CGFloat(shaped) * 0.72 + pulse * beatBoost))
        }

        let b0 = wave(7.2, 0.2, 0.75)
        let b1 = wave(9.4, 1.5, 0.55)
        let b2 = wave(11.3, 2.8, 0.38)
        let b3 = wave(8.7, 0.9, 0.34)
        let b4 = wave(13.1, 3.7, 0.28)

        return AudioVisualSample(
            b0: b0, b1: b1, b2: b2, b3: b3, b4: b4,
            beatPulse: pulse * 0.8,
            bassEnergy: b0 * 0.55,
            vibeX: vibeX,
            vibeY: vibeY,
            glow: pulse * 0.7,
            beatCount: UInt64(max(0, beatIdx)),
            beatStrength: accent * 0.75,
            isLiveAudio: false
        )
    }

    #if DEBUG
    var debugSummary: String {
        let s = engine.snapshot()
        return String(
            format: "status=%@ live=%@ ever=%@ beats=%llu rms=%.4f bands=[%.2f,%.2f,%.2f,%.2f,%.2f]",
            String(describing: status),
            (s.lastNonZeroAudioTime > 0 && CACurrentMediaTime() - s.lastNonZeroAudioTime < 1.5) ? "yes" : "no",
            s.everReceivedLiveAudio ? "yes" : "no",
            s.beatCount,
            s.peakRMS,
            s.bands.0, s.bands.1, s.bands.2, s.bands.3, s.bands.4
        )
    }
    #endif
}

// MARK: - CoreAudio Process Tap + Low-Latency Ring Buffer

private final class CoreAudioTapEngine: @unchecked Sendable {
    var onStatusHint: ((MusicAudioAnalyzer.Status) -> Void)?

    private let controlQueue = DispatchQueue(label: "com.macisle.audio.control", qos: .userInitiated)
    private let dspQueue = DispatchQueue(label: "com.macisle.audio.dsp", qos: .userInteractive)

    // Telemetry lock (allocated heap pointer so address never moves).
    private let telemetryLock: UnsafeMutablePointer<os_unfair_lock_s>
    private var telemetry = RawAudioTelemetry()

    // Lock-protected ring buffer shared between CoreAudio IOProc and DSP queue.
    private let ringLock: UnsafeMutablePointer<os_unfair_lock_s>
    private let ringCapacity = 8192
    private let ringBuffer: UnsafeMutablePointer<Float>
    private var ringWriteIndex = 0
    private var ringAvailable = 0
    private var dspScheduled = false

    // Active CoreAudio handles (only mutated on controlQueue).
    private var isRunning = false
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?
    private var pendingRebuildWorkItem: DispatchWorkItem?

    // DSP state (only accessed on dspQueue).
    private let dsp = AudioDSPEngine()

    init() {
        telemetryLock = .allocate(capacity: 1)
        telemetryLock.initialize(to: os_unfair_lock_s())
        ringLock = .allocate(capacity: 1)
        ringLock.initialize(to: os_unfair_lock_s())
        ringBuffer = .allocate(capacity: ringCapacity)
        ringBuffer.initialize(repeating: 0, count: ringCapacity)
    }

    deinit {
        stopSync()
        ringBuffer.deallocate()
        ringLock.deinitialize(count: 1)
        ringLock.deallocate()
        telemetryLock.deinitialize(count: 1)
        telemetryLock.deallocate()
    }

    func snapshot() -> RawAudioTelemetry {
        os_unfair_lock_lock(telemetryLock)
        let copy = telemetry
        os_unfair_lock_unlock(telemetryLock)
        return copy
    }

    func start() {
        controlQueue.async { [weak self] in
            self?.startSync()
        }
    }

    func stop() {
        controlQueue.async { [weak self] in
            self?.stopSync()
        }
    }

    func restartIfRunning() {
        controlQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.teardownTapObjects()
            self.setupTapObjects()
        }
    }

    private func startSync() {
        guard !isRunning else { return }
        isRunning = true
        installDefaultOutputListener()
        setupTapObjects()
    }

    private func stopSync() {
        pendingRebuildWorkItem?.cancel()
        pendingRebuildWorkItem = nil
        removeDefaultOutputListener()
        teardownTapObjects()
        isRunning = false

        os_unfair_lock_lock(ringLock)
        ringWriteIndex = 0
        ringAvailable = 0
        os_unfair_lock_unlock(ringLock)

        os_unfair_lock_lock(telemetryLock)
        telemetry.bands = (0, 0, 0, 0, 0)
        telemetry.subBass = 0
        telemetry.lastBeatStrength = 0
        telemetry.peakRMS = 0
        os_unfair_lock_unlock(telemetryLock)
    }

    private func setupTapObjects() {
        guard #available(macOS 14.2, *) else {
            isRunning = false
            onStatusHint?(.unavailable)
            return
        }

        // 1. Exclude MacIsle's own process from the global audio tap.
        var excluded: [AudioObjectID] = []
        if let selfObj = translatePIDToAudioObject(getpid()) {
            excluded.append(selfObj)
        }

        // 2. Create stereo global process tap (unmuted so playback is untouched).
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        tapDesc.name = "MacIsle Audio Visualizer"
        tapDesc.uuid = UUID()
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted

        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        let tapErr = AudioHardwareCreateProcessTap(tapDesc, &createdTapID)
        guard tapErr == noErr, createdTapID != AudioObjectID(kAudioObjectUnknown) else {
            NSLog("[MacIsle Audio] AudioHardwareCreateProcessTap failed: %d", tapErr)
            isRunning = false
            onStatusHint?(.unavailable)
            return
        }
        tapID = createdTapID

        // 3. Read tap UID and format (brief retry for coreaudiod publication race on macOS 15+).
        let tapUID = readTapUID(tapID: createdTapID) ?? tapDesc.uuid.uuidString
        var tapFormat = AudioStreamBasicDescription()
        for attempt in 0..<6 {
            if let fmt = readTapFormat(tapID: createdTapID), fmt.mSampleRate > 0 {
                tapFormat = fmt
                break
            }
            if attempt < 5 { Thread.sleep(forTimeInterval: 0.025) }
        }
        let sampleRate = tapFormat.mSampleRate > 0 ? tapFormat.mSampleRate : 48_000

        // 4. Create private aggregate device wrapping the process tap.
        // Prefer clocking to the default output device; fall back to a tap-only aggregate if needed.
        var createdAggID = AudioObjectID(kAudioObjectUnknown)
        var aggErr: OSStatus = kAudioHardwareUnspecifiedError

        if let outputDeviceID = defaultOutputDeviceID(),
           let outputUID = readDeviceUID(deviceID: outputDeviceID) {
            let clockedDesc: [String: Any] = [
                kAudioAggregateDeviceNameKey: "MacIsle Audio Tap",
                kAudioAggregateDeviceUIDKey: "com.macisle.app.audiotap.\(UUID().uuidString)",
                kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [
                    [
                        kAudioSubDeviceUIDKey: outputUID,
                        kAudioSubDeviceDriftCompensationKey: false,
                    ]
                ],
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapUIDKey: tapUID,
                        kAudioSubTapDriftCompensationKey: true,
                    ]
                ],
            ]
            aggErr = AudioHardwareCreateAggregateDevice(clockedDesc as CFDictionary, &createdAggID)
        }

        if aggErr != noErr || createdAggID == AudioObjectID(kAudioObjectUnknown) {
            let tapOnlyDesc: [String: Any] = [
                kAudioAggregateDeviceNameKey: "MacIsle Audio Tap",
                kAudioAggregateDeviceUIDKey: "com.macisle.app.audiotap.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapUIDKey: tapUID,
                        kAudioSubTapDriftCompensationKey: true,
                    ]
                ],
            ]
            aggErr = AudioHardwareCreateAggregateDevice(tapOnlyDesc as CFDictionary, &createdAggID)
        }

        guard aggErr == noErr, createdAggID != AudioObjectID(kAudioObjectUnknown) else {
            NSLog("[MacIsle Audio] AudioHardwareCreateAggregateDevice failed: %d", aggErr)
            teardownTapObjects()
            isRunning = false
            onStatusHint?(.unavailable)
            return
        }
        aggregateDeviceID = createdAggID

        // Request a small IO buffer (128 frames = 2.67 ms at 48 kHz) to minimize tap latency.
        requestLowLatencyBufferSize(deviceID: createdAggID, preferredFrames: 128)

        // Confirm input stream format on the aggregate device (sample rate & float flag).
        let inputFormat = readInputStreamFormat(deviceID: createdAggID) ?? tapFormat
        let actualRate = inputFormat.mSampleRate > 0 ? inputFormat.mSampleRate : sampleRate
        let isFloat = (inputFormat.mFormatFlags & kAudioFormatFlagIsFloat) != 0 || inputFormat.mFormatID == 0
        let bitsPerChannel = inputFormat.mBitsPerChannel

        dspQueue.sync {
            dsp.configure(sampleRate: actualRate)
        }

        // 5. Attach real-time IOProc block.
        var procID: AudioDeviceIOProcID?
        let procErr = AudioDeviceCreateIOProcIDWithBlock(&procID, createdAggID, nil) { [weak self] _, inInputData, _, _, _ in
            self?.handleAudioInput(inInputData, isFloat: isFloat, bitsPerChannel: bitsPerChannel)
        }
        guard procErr == noErr, let procID else {
            NSLog("[MacIsle Audio] AudioDeviceCreateIOProcIDWithBlock failed: %d", procErr)
            teardownTapObjects()
            isRunning = false
            onStatusHint?(.unavailable)
            return
        }
        ioProcID = procID

        let startErr = AudioDeviceStart(createdAggID, procID)
        guard startErr == noErr else {
            NSLog("[MacIsle Audio] AudioDeviceStart failed: %d", startErr)
            teardownTapObjects()
            isRunning = false
            onStatusHint?(.unavailable)
            return
        }

        os_unfair_lock_lock(telemetryLock)
        telemetry.lastTapStartTime = CACurrentMediaTime()
        os_unfair_lock_unlock(telemetryLock)
    }

    private func teardownTapObjects() {
        if let procID = ioProcID, aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            AudioDeviceStop(aggregateDeviceID, procID)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
        }
        ioProcID = nil

        if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }

        if #available(macOS 14.2, *), tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    // MARK: Default output device observer

    private func installDefaultOutputListener() {
        guard defaultOutputListenerBlock == nil else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.isRunning else { return }
            self.pendingRebuildWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.isRunning else { return }
                self.teardownTapObjects()
                self.setupTapObjects()
            }
            self.pendingRebuildWorkItem = item
            self.controlQueue.asyncAfter(deadline: .now() + 0.3, execute: item)
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, controlQueue, block) == noErr {
            defaultOutputListenerBlock = block
        }
    }

    private func removeDefaultOutputListener() {
        guard let block = defaultOutputListenerBlock else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, controlQueue, block)
        defaultOutputListenerBlock = nil
    }

    // MARK: Real-time IOProc (zero allocations)

    private func handleAudioInput(
        _ inputListPtr: UnsafePointer<AudioBufferList>,
        isFloat: Bool,
        bitsPerChannel: UInt32
    ) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputListPtr))
        guard !buffers.isEmpty else { return }

        var shouldScheduleDSP = false
        os_unfair_lock_lock(ringLock)

        if buffers.count == 1 {
            let buf = buffers[0]
            if let rawData = buf.mData, buf.mDataByteSize > 0 {
                let channels = max(1, Int(buf.mNumberChannels))
                if isFloat || bitsPerChannel == 0 || bitsPerChannel == 32 {
                    let floatCount = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
                    let frames = floatCount / channels
                    let samples = rawData.assumingMemoryBound(to: Float.self)
                    let invCh = 1.0 / Float(channels)
                    for f in 0..<frames {
                        var sum: Float = 0
                        let base = f * channels
                        for c in 0..<channels { sum += samples[base + c] }
                        ringBuffer[ringWriteIndex] = sum * invCh
                        ringWriteIndex = (ringWriteIndex + 1) & (ringCapacity - 1)
                    }
                    ringAvailable = min(ringCapacity, ringAvailable + frames)
                } else if bitsPerChannel == 16 {
                    let intCount = Int(buf.mDataByteSize) / MemoryLayout<Int16>.size
                    let frames = intCount / channels
                    let samples = rawData.assumingMemoryBound(to: Int16.self)
                    let scale = 1.0 / (32768.0 * Float(channels))
                    for f in 0..<frames {
                        var sum: Float = 0
                        let base = f * channels
                        for c in 0..<channels { sum += Float(samples[base + c]) }
                        ringBuffer[ringWriteIndex] = sum * scale
                        ringWriteIndex = (ringWriteIndex + 1) & (ringCapacity - 1)
                    }
                    ringAvailable = min(ringCapacity, ringAvailable + frames)
                }
            }
        } else {
            let buf0 = buffers[0]
            if buf0.mData != nil, buf0.mDataByteSize > 0, (isFloat || bitsPerChannel == 0 || bitsPerChannel == 32) {
                let frames = Int(buf0.mDataByteSize) / MemoryLayout<Float>.size
                let chCount = buffers.count
                let invCh = 1.0 / Float(chCount)
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<chCount {
                        if let ptr = buffers[c].mData {
                            let s = ptr.assumingMemoryBound(to: Float.self)
                            sum += s[f]
                        }
                    }
                    ringBuffer[ringWriteIndex] = sum * invCh
                    ringWriteIndex = (ringWriteIndex + 1) & (ringCapacity - 1)
                }
                ringAvailable = min(ringCapacity, ringAvailable + frames)
            }
        }

        // Prevent backlog drift: never let more than ~21 ms (1024 samples) queue up.
        if ringAvailable > 1024 {
            ringAvailable = 1024
        }

        if ringAvailable >= AudioDSPEngine.microBlockSize && !dspScheduled {
            dspScheduled = true
            shouldScheduleDSP = true
        }
        os_unfair_lock_unlock(ringLock)

        if shouldScheduleDSP {
            dspQueue.async { [weak self] in
                self?.drainAndAnalyze()
            }
        }
    }

    private func drainAndAnalyze() {
        var block = [Float](repeating: 0, count: AudioDSPEngine.microBlockSize)

        while true {
            var gotBlock = false
            os_unfair_lock_lock(ringLock)
            if ringAvailable >= AudioDSPEngine.microBlockSize {
                var readIdx = (ringWriteIndex - ringAvailable) & (ringCapacity - 1)
                for i in 0..<AudioDSPEngine.microBlockSize {
                    block[i] = ringBuffer[readIdx]
                    readIdx = (readIdx + 1) & (ringCapacity - 1)
                }
                ringAvailable -= AudioDSPEngine.microBlockSize
                gotBlock = true
            } else {
                dspScheduled = false
            }
            os_unfair_lock_unlock(ringLock)

            guard gotBlock else { break }

            let now = CACurrentMediaTime()
            let result = dsp.processMicroBlock(block, at: now)

            os_unfair_lock_lock(telemetryLock)
            if result.spectrumUpdated {
                telemetry.bands = result.bands
            }
            telemetry.subBass = result.subBass
            telemetry.peakRMS = result.rms
            if result.rms > 0.00025 {
                telemetry.lastNonZeroAudioTime = now
                telemetry.everReceivedLiveAudio = true
            }
            if result.beatTriggered {
                telemetry.lastBeatTime = now
                telemetry.lastBeatStrength = result.beatStrength
                telemetry.beatCount &+= 1
            } else if result.beatStrengthBoost > telemetry.lastBeatStrength && (now - telemetry.lastBeatTime) < 0.025 {
                // Allow kick peak to climb slightly over the next few milliseconds without shifting beat onset.
                telemetry.lastBeatStrength = result.beatStrengthBoost
            }
            os_unfair_lock_unlock(telemetryLock)
        }
    }

    // MARK: CoreAudio property helpers

    private func requestLowLatencyBufferSize(deviceID: AudioObjectID, preferredFrames: UInt32) {
        var rangeAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSizeRange,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var target = preferredFrames
        var range = AudioValueRange(mMinimum: 64, mMaximum: 1024)
        var rangeSize = UInt32(MemoryLayout<AudioValueRange>.size)
        if AudioObjectGetPropertyData(deviceID, &rangeAddr, 0, nil, &rangeSize, &range) == noErr {
            let clamped = max(range.mMinimum, min(range.mMaximum, Double(preferredFrames)))
            target = UInt32(clamped.rounded())
        }
        var sizeAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let propSize = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectSetPropertyData(deviceID, &sizeAddr, 0, nil, propSize, &target)
    }

    private func translatePIDToAudioObject(_ pid: pid_t) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var qualifier = pid
        var objID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let err = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            UInt32(MemoryLayout<pid_t>.size),
            &qualifier,
            &size,
            &objID
        )
        guard err == noErr, objID != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return objID
    }

    private func defaultOutputDeviceID() -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID)
        guard err == noErr, deviceID != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return deviceID
    }

    private func readDeviceUID(deviceID: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uidRef: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let err = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &uidRef)
        guard err == noErr else { return nil }
        return uidRef?.takeRetainedValue() as String?
    }

    private func readTapUID(tapID: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uidRef: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let err = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &uidRef)
        guard err == noErr else { return nil }
        return uidRef?.takeRetainedValue() as String?
    }

    private func readTapFormat(tapID: AudioObjectID) -> AudioStreamBasicDescription? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let err = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &format)
        return err == noErr ? format : nil
    }

    private func readInputStreamFormat(deviceID: AudioObjectID) -> AudioStreamBasicDescription? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let err = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &format)
        return err == noErr ? format : nil
    }
}

// MARK: - Zero-Latency Biquad Beat Detector + 1024-pt Fast FFT Spectrum

private final class AudioDSPEngine {
    static let microBlockSize = 128 // 2.67 ms at 48 kHz
    static let fftSize = 1024
    static let halfN = fftSize / 2
    private static let log2n = vDSP_Length(10) // 2^10 = 1024

    struct Result {
        var bands: (Float, Float, Float, Float, Float)
        var spectrumUpdated: Bool
        var subBass: Float
        var rms: Float
        var beatTriggered: Bool
        var beatStrength: Float
        var beatStrengthBoost: Float
    }

    private var sampleRate: Double = 48_000
    private let fftSetup: FFTSetup?
    private var hannWindow: [Float]
    private var slidingBuffer: [Float]
    private var windowed: [Float]
    private var realPart: [Float]
    private var imagPart: [Float]
    private var squaredMagnitudes: [Float]
    private var magnitudes: [Float]
    private var microBlockCounter = 0

    // 2nd-order Butterworth bandpass (HP 32 Hz + LP 155 Hz) for zero-FFT-delay kick detection.
    private var hpB0: Float = 0, hpB1: Float = 0, hpB2: Float = 0, hpA1: Float = 0, hpA2: Float = 0
    private var hpZ1: Float = 0, hpZ2: Float = 0
    private var lpB0: Float = 0, lpB1: Float = 0, lpB2: Float = 0, lpA1: Float = 0, lpA2: Float = 0
    private var lpZ1: Float = 0, lpZ2: Float = 0

    // Time-domain rising-edge kick onset state.
    private var fastBassEnv: Float = 0
    private var slowBassEnv: Float = 0.002
    private var prevFastBass: Float = 0
    private var riseAvg: Float = 0.0005
    private var riseVar: Float = 0.000001
    private var bassPeakCeiling: Float = 0.08
    private var lastBeatTime: CFTimeInterval = 0
    private var warmupBlocks = 0

    // Smoothed 5-band spectrum levels + per-band adaptive AGC & rolling floor.
    private var smoothedBands: [Float] = [0, 0, 0, 0, 0]
    private var bandCeilings: [Float] = [0.05, 0.04, 0.03, 0.02, 0.014]
    private var bandFloors: [Float] = [0, 0, 0, 0, 0]
    private var globalCeiling: Float = 0.06
    private var smoothedSubBass: Float = 0
    private var bandRanges: [(Int, Int)] = [(1, 4), (4, 11), (11, 35), (35, 90), (90, 235)]

    init() {
        fftSetup = vDSP_create_fftsetup(Self.log2n, FFTRadix(kFFTRadix2))
        hannWindow = [Float](repeating: 0, count: Self.fftSize)
        vDSP_hann_window(&hannWindow, vDSP_Length(Self.fftSize), Int32(vDSP_HANN_NORM))
        slidingBuffer = [Float](repeating: 0, count: Self.fftSize)
        windowed = [Float](repeating: 0, count: Self.fftSize)
        realPart = [Float](repeating: 0, count: Self.halfN)
        imagPart = [Float](repeating: 0, count: Self.halfN)
        squaredMagnitudes = [Float](repeating: 0, count: Self.halfN)
        magnitudes = [Float](repeating: 0, count: Self.halfN)
        configure(sampleRate: 48_000)
    }

    deinit {
        if let fftSetup { vDSP_destroy_fftsetup(fftSetup) }
    }

    func configure(sampleRate: Double) {
        self.sampleRate = max(8_000, sampleRate)
        recomputeBinsAndFilters()

        slidingBuffer.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        hpZ1 = 0; hpZ2 = 0
        lpZ1 = 0; lpZ2 = 0
        fastBassEnv = 0
        slowBassEnv = 0.002
        prevFastBass = 0
        riseAvg = 0.0005
        riseVar = 0.000001
        warmupBlocks = 0
        microBlockCounter = 0
        bandFloors = [0, 0, 0, 0, 0]
    }

    private func recomputeBinsAndFilters() {
        let binHz = sampleRate / Double(Self.fftSize)
        func bin(_ hz: Double) -> Int {
            max(1, min(Self.halfN - 1, Int((hz / binHz).rounded())))
        }
        let edges: [(Double, Double)] = [
            (40, 155),     // Kick / Sub-bass
            (155, 480),    // Bass / Snare body
            (480, 1650),   // Vocals / Mid
            (1650, 4400),  // Presence / Snare snap
            (4400, 11500), // Hi-hats / Sparkle
        ]
        bandRanges = edges.map { (lo, hi) in
            let a = bin(lo)
            let b = max(a + 1, bin(hi))
            return (a, b)
        }

        // 2nd-order Butterworth High-Pass at 32 Hz (removes subsonic DC drift).
        let wHP = 2.0 * Double.pi * 32.0 / sampleRate
        let cosHP = cos(wHP), sinHP = sin(wHP)
        let alphaHP = sinHP / sqrt(2.0)
        let a0HP = 1.0 + alphaHP
        hpB0 = Float(((1.0 + cosHP) / 2.0) / a0HP)
        hpB1 = Float(-(1.0 + cosHP) / a0HP)
        hpB2 = hpB0
        hpA1 = Float((-2.0 * cosHP) / a0HP)
        hpA2 = Float((1.0 - alphaHP) / a0HP)

        // 2nd-order Butterworth Low-Pass at 120 Hz (isolates kick drum fundamental, rejects vocals/chords).
        let wLP = 2.0 * Double.pi * 120.0 / sampleRate
        let cosLP = cos(wLP), sinLP = sin(wLP)
        let alphaLP = sinLP / sqrt(2.0)
        let a0LP = 1.0 + alphaLP
        lpB0 = Float(((1.0 - cosLP) / 2.0) / a0LP)
        lpB1 = Float((1.0 - cosLP) / a0LP)
        lpB2 = lpB0
        lpA1 = Float((-2.0 * cosLP) / a0LP)
        lpA2 = Float((1.0 - alphaLP) / a0LP)
    }

    func processMicroBlock(_ block: [Float], at now: CFTimeInterval) -> Result {
        // 1. Append 128 samples into the 1024-sample FFT sliding buffer.
        let keep = Self.fftSize - Self.microBlockSize
        slidingBuffer.withUnsafeMutableBufferPointer { dst in
            guard let base = dst.baseAddress else { return }
            memmove(base, base + Self.microBlockSize, keep * MemoryLayout<Float>.stride)
            block.withUnsafeBufferPointer { src in
                guard let srcBase = src.baseAddress else { return }
                memcpy(base + keep, srcBase, Self.microBlockSize * MemoryLayout<Float>.stride)
            }
        }

        // 2. Compute block RMS and time-domain 32-155 Hz filtered bass RMS (~2.67 ms window!).
        var rms: Float = 0
        vDSP_rmsqv(block, 1, &rms, vDSP_Length(Self.microBlockSize))

        var bassSumSq: Float = 0
        for i in 0..<Self.microBlockSize {
            let x = block[i]
            let yh = hpB0 * x + hpZ1
            hpZ1 = hpB1 * x - hpA1 * yh + hpZ2
            hpZ2 = hpB2 * x - hpA2 * yh

            let yl = lpB0 * yh + lpZ1
            lpZ1 = lpB1 * yh - lpA1 * yl + lpZ2
            lpZ2 = lpB2 * yh - lpA2 * yl

            bassSumSq += yl * yl
        }
        let blockBassRMS = sqrt(bassSumSq / Float(Self.microBlockSize))

        // Fast rising envelope (~3 ms attack, ~35 ms decay) for instant kick-drum onset detection.
        let fastAlpha: Float = blockBassRMS > fastBassEnv ? 0.68 : 0.085
        fastBassEnv += (blockBassRMS - fastBassEnv) * fastAlpha
        let rise = max(0, fastBassEnv - prevFastBass)
        prevFastBass = fastBassEnv

        if blockBassRMS > bassPeakCeiling {
            bassPeakCeiling = bassPeakCeiling * 0.78 + blockBassRMS * 0.22
        } else {
            bassPeakCeiling = max(0.015, bassPeakCeiling * 0.9985)
        }
        let subTarget: Float = rms > 0.0003 ? min(1.0, fastBassEnv / max(0.015, bassPeakCeiling)) : 0
        smoothedSubBass += (subTarget - smoothedSubBass) * (subTarget > smoothedSubBass ? 0.55 : 0.14)

        // Rising-edge kick trigger (ZERO lookahead -> ~2.7 ms latency!).
        var beatTriggered = false
        var beatStrength: Float = 0
        var beatStrengthBoost: Float = 0

        if warmupBlocks >= 36 && rms > 0.001 {
            let riseStd = sqrt(max(1e-9, riseVar))
            let riseThresh = max(0.0032, riseAvg + 2.35 * riseStd)
            let ratio = fastBassEnv / max(0.0025, slowBassEnv)
            let cooldownOK = (now - lastBeatTime) >= 0.24

            if cooldownOK && rise > riseThresh && ratio > 1.48 && fastBassEnv > bassPeakCeiling * 0.28 && blockBassRMS > 0.009 {
                let excess = (rise - riseThresh) / max(riseStd * 2.5, riseAvg * 1.25, 0.005)
                beatStrength = min(1.0, max(0.45, 0.48 + excess * 0.52))
                lastBeatTime = now
                beatTriggered = true
            } else if (now - lastBeatTime) < 0.025 && fastBassEnv > slowBassEnv * 1.5 {
                beatStrengthBoost = min(1.0, fastBassEnv / max(0.02, bassPeakCeiling))
            }
        }

        // Update slow baseline & rise statistics AFTER evaluating the current onset.
        slowBassEnv += (blockBassRMS - slowBassEnv) * (blockBassRMS > slowBassEnv ? 0.024 : 0.015)
        slowBassEnv = max(0.001, slowBassEnv)
        let diff = rise - riseAvg
        riseAvg += diff * 0.03
        riseVar += (diff * diff - riseVar) * 0.03
        warmupBlocks += 1

        // 3. Run 1024-pt FFT spectrum every 2 micro-blocks (256-sample hop = 187.5 Hz!).
        microBlockCounter += 1
        var spectrumUpdated = false
        if microBlockCounter >= 2, let fftSetup {
            microBlockCounter = 0
            spectrumUpdated = true

            vDSP_vmul(slidingBuffer, 1, hannWindow, 1, &windowed, 1, vDSP_Length(Self.fftSize))
            realPart.withUnsafeMutableBufferPointer { realBuf in
                imagPart.withUnsafeMutableBufferPointer { imagBuf in
                    var split = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                    windowed.withUnsafeBufferPointer { winBuf in
                        winBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: Self.halfN) { complexPtr in
                            vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(Self.halfN))
                        }
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, Self.log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &squaredMagnitudes, 1, vDSP_Length(Self.halfN))
                }
            }

            var count = Int32(Self.halfN)
            vvsqrtf(&magnitudes, squaredMagnitudes, &count)
            var normScale = Float(1.0 / Double(Self.fftSize))
            magnitudes.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                vDSP_vsmul(base, 1, &normScale, base, 1, vDSP_Length(Self.halfN))
            }

            let tiltWeights: [Float] = [0.95, 1.30, 1.75, 2.40, 3.60]
            var rawBands: [Float] = [0, 0, 0, 0, 0]
            var frameMax: Float = 0

            for i in 0..<5 {
                let (lo, hi) = bandRanges[i]
                var sumSq: Float = 0
                for k in lo..<hi {
                    let m = magnitudes[k]
                    sumSq += m * m
                }
                let val = sqrt(sumSq / Float(max(1, hi - lo))) * tiltWeights[i]
                rawBands[i] = val
                if val > frameMax { frameMax = val }
            }

            if frameMax > globalCeiling {
                globalCeiling = globalCeiling * 0.78 + frameMax * 0.22
            } else {
                globalCeiling = max(0.010, globalCeiling * 0.997)
            }

            for i in 0..<5 {
                let e = rawBands[i]
                if e > bandCeilings[i] {
                    bandCeilings[i] = bandCeilings[i] * 0.70 + e * 0.30
                } else {
                    bandCeilings[i] = max(0.005, bandCeilings[i] * 0.994)
                }

                // Rolling floor lifts dynamic contrast so quiet valleys stay low and hits shoot to 1.0.
                if e < bandFloors[i] {
                    bandFloors[i] = bandFloors[i] * 0.72 + e * 0.28
                } else {
                    bandFloors[i] = bandFloors[i] * 0.996 + e * 0.004
                }

                // Mostly per-band AGC (90%) so mid/treble bars aren't squashed by loud 808 bass.
                let ref = max(0.006, bandCeilings[i] * 0.90 + globalCeiling * 0.10)
                let floorSub = min(bandFloors[i] * 0.62, ref * 0.40)
                let span = max(0.004, ref - floorSub)
                let norm = min(1.0, max(0.0, (e - floorSub) / span))
                let shaped: Float = rms > 0.0003 ? min(1.0, pow(norm, 1.08) * 1.25) : 0

                let prev = smoothedBands[i]
                // Fast attack (0.86) and brisk release (0.26 at 187 Hz) for crisp, lively motion.
                let alpha: Float = shaped > prev ? 0.86 : 0.26
                smoothedBands[i] = prev + (shaped - prev) * alpha
            }
        }

        return Result(
            bands: (smoothedBands[0], smoothedBands[1], smoothedBands[2], smoothedBands[3], smoothedBands[4]),
            spectrumUpdated: spectrumUpdated,
            subBass: smoothedSubBass,
            rms: rms,
            beatTriggered: beatTriggered,
            beatStrength: beatStrength,
            beatStrengthBoost: beatStrengthBoost
        )
    }
}
