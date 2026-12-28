@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import os
#if !os(watchOS)
import Observation
#endif

extension Notification.Name {
    static let roamAudioSyncOffsetDidChange = Notification.Name("roamAudioSyncOffsetDidChange")
}

/// Per-device headphones audio sync offset in milliseconds, persisted in
/// `UserDefaults`. Positive values play audio earlier (reducing audio lag
/// behind video); negative values play audio later.
enum AudioSyncPreferences {
    /// Counts a start of headphones mode and says whether this session should offer
    /// Audio Sync. Someone who has already set an offset has found it.
    static func recordStart(offsetMs: Int, defaults: UserDefaults = .standard) -> Bool {
        let count = defaults.integer(forKey: UserDefaultKeys.headphonesModeStartCount) + 1
        defaults.set(count, forKey: UserDefaultKeys.headphonesModeStartCount)
        return count >= 2 && offsetMs == 0 && !defaults.bool(forKey: UserDefaultKeys.audioSyncTipShown)
    }

    static let minOffsetMs = -250
    static let maxOffsetMs = 450

    static func clamp(_ value: Int) -> Int {
        max(minOffsetMs, min(maxOffsetMs, value))
    }

    static func offsetMs(for deviceId: String?, defaults: UserDefaults = .standard) -> Int {
        guard let deviceId,
              let map = defaults.dictionary(forKey: UserDefaultKeys.mobileSASDeviceOffsets) as? [String: Int],
              let stored = map[deviceId]
        else {
            return 0
        }
        return clamp(stored)
    }

    static func setOffsetMs(_ value: Int, for deviceId: String, defaults: UserDefaults = .standard) {
        let clamped = clamp(value)
        var map = (defaults.dictionary(forKey: UserDefaultKeys.mobileSASDeviceOffsets) as? [String: Int]) ?? [:]
        if clamped == 0 {
            map.removeValue(forKey: deviceId)
        } else {
            map[deviceId] = clamped
        }
        defaults.set(map, forKey: UserDefaultKeys.mobileSASDeviceOffsets)
        NotificationCenter.default.post(
            name: .roamAudioSyncOffsetDidChange,
            object: nil,
            userInfo: ["deviceId": deviceId, "offsetMs": clamped]
        )
    }
}

/// Detects rising-edge brightness flashes from per-frame average luma (0...255).
struct LightFlashDetector: Sendable {
    private var baseline: Double?
    private var lastFlashTime: Double = -.infinity
    private var armed = true

    /// Minimum luma rise above the running baseline to count as a flash.
    var deltaThreshold: Double = 22.0
    /// Minimum time between consecutive flash detections.
    var cooldownSeconds: Double = 0.35

    mutating func process(luma: Double, at timeSeconds: Double) -> Bool {
        guard let currentBaseline = baseline else {
            baseline = luma
            return false
        }
        let rise = luma - currentBaseline
        var triggered = false
        if armed, rise >= deltaThreshold, timeSeconds - lastFlashTime >= cooldownSeconds {
            triggered = true
            armed = false
            lastFlashTime = timeSeconds
        } else if !armed, rise < deltaThreshold * 0.45 {
            armed = true
        }

        // Adapt slowly during a flash so the flash itself does not pull the baseline up.
        let alpha = rise >= deltaThreshold * 0.5 ? 0.01 : 0.08
        baseline = currentBaseline * (1 - alpha) + luma * alpha
        return triggered
    }

    mutating func reset() {
        baseline = nil
        lastFlashTime = -.infinity
        armed = true
    }
}

/// Detects rising-edge audio beeps/clicks from per-block RMS values (0...1).
struct AudioTransientDetector: Sendable {
    private var noiseFloor: Double = 0.005
    private var lastTriggerTime: Double = -.infinity
    private var quietSince: Double?
    private var armed = true

    var minRMS: Double = 0.045
    var floorMultiplier: Double = 3.5
    var cooldownSeconds: Double = 0.35
    var minQuietSeconds: Double = 0.08

    mutating func process(rms: Double, at timeSeconds: Double) -> Bool {
        let threshold = max(minRMS, noiseFloor * floorMultiplier)
        var triggered = false
        if rms >= threshold {
            if armed, timeSeconds - lastTriggerTime >= cooldownSeconds {
                let quietEnough = quietSince.map { timeSeconds - $0 >= minQuietSeconds } ?? true
                if quietEnough {
                    triggered = true
                    armed = false
                    lastTriggerTime = timeSeconds
                }
            }
            quietSince = nil
        } else {
            if quietSince == nil {
                quietSince = timeSeconds
            }
            if !armed, rms < threshold * 0.45 {
                armed = true
            }
            noiseFloor = noiseFloor * 0.94 + rms * 0.06
        }
        return triggered
    }

    mutating func reset() {
        noiseFloor = 0.005
        lastTriggerTime = -.infinity
        quietSince = nil
        armed = true
    }
}

/// Pairs timestamped TV light flashes and headphones audio beeps to estimate
/// the remaining audio-minus-video offset in milliseconds.
///
/// Positive result: audio arrived after the flash (late), so `algorithmicDelay`
/// should be increased by that amount.
struct AudioSyncMatcher: Sendable {
    let targetSamples: Int
    let maxPairWindowSeconds: Double

    private var pendingFlash: Double?
    private var pendingAudio: Double?
    private(set) var measurementsMs: [Int] = []

    init(targetSamples: Int = 5, maxPairWindowSeconds: Double = 0.6) {
        self.targetSamples = targetSamples
        self.maxPairWindowSeconds = maxPairWindowSeconds
    }

    var isComplete: Bool {
        measurementsMs.count >= targetSamples
    }

    /// Median of collected offsets after trimming points farther than 120 ms
    /// from the initial median.
    var medianOffsetMs: Int? {
        guard !measurementsMs.isEmpty else { return nil }
        let sorted = measurementsMs.sorted()
        let rawMedian = sorted[sorted.count / 2]
        let inliers = sorted.filter { abs($0 - rawMedian) <= 120 }
        let usable = inliers.isEmpty ? sorted : inliers
        return usable[usable.count / 2]
    }

    @discardableResult
    mutating func recordFlash(at timeSeconds: Double) -> Int? {
        if let audioTime = pendingAudio {
            let delta = audioTime - timeSeconds
            if abs(delta) <= maxPairWindowSeconds {
                pendingAudio = nil
                pendingFlash = nil
                return append(deltaSeconds: delta)
            }
            if timeSeconds - audioTime > maxPairWindowSeconds {
                pendingAudio = nil
            }
        }
        pendingFlash = timeSeconds
        return nil
    }

    @discardableResult
    mutating func recordAudio(at timeSeconds: Double) -> Int? {
        if let flashTime = pendingFlash {
            let delta = timeSeconds - flashTime
            if abs(delta) <= maxPairWindowSeconds {
                pendingFlash = nil
                pendingAudio = nil
                return append(deltaSeconds: delta)
            }
            if timeSeconds - flashTime > maxPairWindowSeconds {
                pendingFlash = nil
            }
        }
        pendingAudio = timeSeconds
        return nil
    }

    mutating func reset() {
        pendingFlash = nil
        pendingAudio = nil
        measurementsMs.removeAll()
    }

    private mutating func append(deltaSeconds: Double) -> Int {
        let ms = Int((deltaSeconds * 1000).rounded())
        measurementsMs.append(ms)
        return ms
    }
}

/// Real-time-safe tap installed by the calibration flow onto `GatedSASEngineOutput`.
/// Inactive by default (one lock check per render callback).
final class AudioSyncAudioTap: Sendable {
    static let shared = AudioSyncAudioTap()

    private struct State {
        var detector = AudioTransientDetector()
        var onBeep: (@Sendable (Double) -> Void)?
        var onLevel: (@Sendable (Double) -> Void)?
        var lastLevelDispatch: Double = -.infinity
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func start(
        onBeep: @escaping @Sendable (Double) -> Void,
        onLevel: @escaping @Sendable (Double) -> Void
    ) {
        state.withLock { s in
            s.detector.reset()
            s.onBeep = onBeep
            s.onLevel = onLevel
            s.lastLevelDispatch = -.infinity
        }
    }

    func stop() {
        state.withLock { s in
            s.onBeep = nil
            s.onLevel = nil
            s.detector.reset()
        }
    }

    /// Called from the audio render callback. Returns immediately when no
    /// calibration session is active.
    func processRenderBlock(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        frames: Int,
        outputLatencySeconds: Double
    ) {
        let active = state.withLockUnchecked { $0.onBeep != nil }
        guard active, frames > 0 else { return }

        var sumSq: Double = 0
        for i in 0 ..< frames {
            let l = Double(left[i])
            let r = Double(right[i])
            sumSq += l * l + r * r
        }
        let rms = sqrt(sumSq / Double(frames * 2))
        let nowSec = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        let heardSec = nowSec + outputLatencySeconds

        let (beepCallback, levelCallback): ((@Sendable (Double) -> Void)?, (@Sendable (Double) -> Void)?) =
            state.withLockUnchecked { s in
                let triggered = s.detector.process(rms: rms, at: heardSec)
                let sendLevel = nowSec - s.lastLevelDispatch >= 0.05
                if sendLevel {
                    s.lastLevelDispatch = nowSec
                }
                return (triggered ? s.onBeep : nil, sendLevel ? s.onLevel : nil)
            }

        if let beepCallback {
            let latMs = Int((outputLatencySeconds * 1000).rounded())
            let heardStr = String(format: "%.4f", heardSec)
            let nowStr = String(format: "%.4f", nowSec)
            let rmsStr = String(format: "%.3f", rms)
            DispatchQueue.global(qos: .userInteractive).async {
                Log.headphones.notice("AudioSync beep heard=\(heardStr, privacy: .public) now=\(nowStr, privacy: .public) outLat=\(latMs, privacy: .public)ms rms=\(rmsStr, privacy: .public)")
                beepCallback(heardSec)
            }
        }
        if let levelCallback {
            DispatchQueue.global(qos: .utility).async {
                levelCallback(rms)
            }
        }
    }
}

#if os(iOS)
/// Rear-camera luma sampler used by Auto Camera Audio Sync.
final class CameraFlashCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private struct CaptureState {
        var detector = LightFlashDetector()
        var onFlash: (@Sendable (Double) -> Void)?
        var onLuma: (@Sendable (Double) -> Void)?
        var lastLumaReport: Double = -.infinity
    }

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "roam.audio-sync.camera", qos: .userInteractive)
    private let state = OSAllocatedUnfairLock(initialState: CaptureState())
    private var configured = false

    func start(
        onFlash: @escaping @Sendable (Double) -> Void,
        onLuma: @escaping @Sendable (Double) -> Void
    ) -> Bool {
        state.withLock { s in
            s.detector.reset()
            s.onFlash = onFlash
            s.onLuma = onLuma
            s.lastLumaReport = -.infinity
        }

        if !configured {
            session.beginConfiguration()
            session.sessionPreset = .vga640x480
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input)
            else {
                session.commitConfiguration()
                return false
            }
            session.addInput(input)

            // Prefer the smallest 60 fps format (>= 640 px wide) for ~16 ms
            // flash timestamp resolution without running a high-res pipeline.
            let format60 = device.formats
                .filter { fmt in
                    let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                    return dims.width >= 640 && fmt.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 60 }
                }
                .min { lhs, rhs in
                    let ld = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
                    let rd = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
                    return Int(ld.width) * Int(ld.height) < Int(rd.width) * Int(rd.height)
                }
            if let format60 {
                try? device.lockForConfiguration()
                device.activeFormat = format60
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 60)
                device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 60)
                device.unlockForConfiguration()
            }

            let output = AVCaptureVideoDataOutput()
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            ]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                return false
            }
            session.addOutput(output)
            session.commitConfiguration()
            configured = true
        }

        queue.async { [session] in
            if !session.isRunning {
                session.startRunning()
            }
        }
        return true
    }

    func stop() {
        state.withLock { s in
            s.onFlash = nil
            s.onLuma = nil
        }
        queue.async { [session] in
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    func captureOutput(
        _: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from _: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return }
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        guard width >= 16, height >= 16 else { return }

        // Sample the center 40% box with a 4-pixel stride so edges/ambient room
        // light have minimal impact and CPU cost stays negligible at 60 fps.
        let yStart = height * 3 / 10
        let yEnd = height * 7 / 10
        let xStart = width * 3 / 10
        let xEnd = width * 7 / 10
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var sum = 0
        var count = 0
        var y = yStart
        while y < yEnd {
            let row = ptr + y * bytesPerRow
            var x = xStart
            while x < xEnd {
                sum += Int(row[x])
                count += 1
                x += 4
            }
            y += 4
        }
        guard count > 0 else { return }
        let avgLuma = Double(sum) / Double(count)
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let hostClock = CMClockGetHostTimeClock()
        let timeSec: Double
        if pts.isValid, let syncClock = session.synchronizationClock {
            let hostTime = CMSyncConvertTime(pts, from: syncClock, to: hostClock)
            timeSec = CMTimeGetSeconds(hostTime)
        } else {
            timeSec = CMTimeGetSeconds(CMClockGetTime(hostClock))
        }

        let (flashCallback, lumaCallback): ((@Sendable (Double) -> Void)?, (@Sendable (Double) -> Void)?) =
            state.withLock { s in
                let flashed = s.detector.process(luma: avgLuma, at: timeSec)
                let sendLuma = timeSec - s.lastLumaReport >= 0.05
                if sendLuma {
                    s.lastLumaReport = timeSec
                }
                return (flashed ? s.onFlash : nil, sendLuma ? s.onLuma : nil)
            }
        if let flashCallback {
            let nowHost = CMTimeGetSeconds(CMClockGetTime(hostClock))
            let ageMs = Int(((nowHost - timeSec) * 1000).rounded())
            let tStr = String(format: "%.4f", timeSec)
            let lumaStr = String(format: "%.1f", avgLuma)
            Log.headphones.notice("AudioSync flash t=\(tStr, privacy: .public) age=\(ageMs, privacy: .public)ms luma=\(lumaStr, privacy: .public)")
            flashCallback(timeSec)
        }
        if let lumaCallback {
            lumaCallback(avgLuma / 255.0)
        }
    }
}
#endif

#if !os(watchOS)
@MainActor @Observable
final class AudioSyncCalibrationModel {
    enum CameraState: Equatable {
        case idle
        case requestingPermission
        case denied
        case unavailable
        case calibrating
        case completed(appliedDeltaMs: Int, finalOffsetMs: Int)
    }

    let deviceId: String
    var offsetMs: Int {
        didSet {
            let clamped = AudioSyncPreferences.clamp(offsetMs)
            if clamped != offsetMs {
                offsetMs = clamped
                return
            }
            AudioSyncPreferences.setOffsetMs(clamped, for: deviceId)
        }
    }

    var cameraState: CameraState = .idle
    var measurementsMs: [Int] = []
    var targetPulses = 5
    var lightLevel: Double = 0
    var audioLevel: Double = 0
    var flashIndicatorActive = false
    var beepIndicatorActive = false

    @ObservationIgnored private var matcher = AudioSyncMatcher(targetSamples: 5)
    #if os(iOS)
        @ObservationIgnored let camera = CameraFlashCapture()
    #endif

    init(deviceId: String) {
        self.deviceId = deviceId
        offsetMs = AudioSyncPreferences.offsetMs(for: deviceId)
    }

    func resetOffset() {
        offsetMs = 0
    }

    func stepOffset(by delta: Int) {
        offsetMs = AudioSyncPreferences.clamp(offsetMs + delta)
    }

    #if os(iOS)
        func startCameraCalibration() {
            stopCameraCalibration()
            matcher.reset()
            measurementsMs = []

            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                beginCapture()
            case .notDetermined:
                cameraState = .requestingPermission
                Task { @MainActor [weak self] in
                    let granted = await AVCaptureDevice.requestAccess(for: .video)
                    guard let self else { return }
                    if granted {
                        self.beginCapture()
                    } else {
                        self.cameraState = .denied
                    }
                }
            case .denied, .restricted:
                cameraState = .denied
            @unknown default:
                cameraState = .unavailable
            }
        }

        private func beginCapture() {
            let started = camera.start(
                onFlash: { [weak self] timeSec in
                    Task { @MainActor [weak self] in self?.handleFlash(at: timeSec) }
                },
                onLuma: { [weak self] level in
                    Task { @MainActor [weak self] in self?.lightLevel = level }
                }
            )
            guard started else {
                cameraState = .unavailable
                return
            }
            AudioSyncAudioTap.shared.start(
                onBeep: { [weak self] timeSec in
                    Task { @MainActor [weak self] in self?.handleBeep(at: timeSec) }
                },
                onLevel: { [weak self] rms in
                    Task { @MainActor [weak self] in self?.audioLevel = min(1.0, rms * 4.0) }
                }
            )
            cameraState = .calibrating
        }

        func resetMeasurements() {
            matcher.reset()
            measurementsMs = []
        }

        func stopCameraCalibration() {
            camera.stop()
            AudioSyncAudioTap.shared.stop()
            if cameraState == .calibrating || cameraState == .requestingPermission {
                cameraState = .idle
            }
        }

        private func handleFlash(at timeSec: Double) {
            guard cameraState == .calibrating else { return }
            pulseIndicator(\.flashIndicatorActive)
            if matcher.recordFlash(at: timeSec) != nil {
                updateCalibrationProgress()
            }
        }

        private func handleBeep(at timeSec: Double) {
            guard cameraState == .calibrating else { return }
            pulseIndicator(\.beepIndicatorActive)
            if matcher.recordAudio(at: timeSec) != nil {
                updateCalibrationProgress()
            }
        }

        private func updateCalibrationProgress() {
            measurementsMs = matcher.measurementsMs
            if let last = measurementsMs.last {
                Log.headphones.notice("AudioSync pair #\(self.measurementsMs.count, privacy: .public): delta=\(last, privacy: .public)ms all=\(self.measurementsMs, privacy: .public)")
            }
            guard matcher.isComplete, let deltaMs = matcher.medianOffsetMs else { return }
            let newOffset = AudioSyncPreferences.clamp(offsetMs + deltaMs)
            Log.headphones.notice("AudioSync complete: medianDelta=\(deltaMs, privacy: .public)ms oldOffset=\(self.offsetMs, privacy: .public)ms newOffset=\(newOffset, privacy: .public)ms")
            if AudioSessionRecorder.isEnabled {
                let event = AnalyticsEventPayload(name: "audio_sync_calibrated", properties: [
                    "delta_ms": String(deltaMs), "old_offset_ms": String(offsetMs), "offset_ms": String(newOffset),
                ])
                Task.detached(priority: .utility) { await sendAnalyticsEvents([event]) }
            }
            offsetMs = newOffset
            camera.stop()
            AudioSyncAudioTap.shared.stop()
            cameraState = .completed(appliedDeltaMs: deltaMs, finalOffsetMs: newOffset)
        }

        private func pulseIndicator(_ keyPath: ReferenceWritableKeyPath<AudioSyncCalibrationModel, Bool>) {
            self[keyPath: keyPath] = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(220))
                self?[keyPath: keyPath] = false
            }
        }
    #endif
}
#endif
