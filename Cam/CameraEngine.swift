import AVFoundation
import CoreMotion
import CoreImage
import CoreImage.CIFilterBuiltins
import Metal
import QuartzCore
import UIKit

/// Owns the camera and feeds each frame through the FramePipeline (find card, paint fake face),
/// then hands the result to the screen.
final class CameraEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    let metalDevice: MTLDevice
    let ciContext: CIContext

    private let sessionQueue = DispatchQueue(label: "cam.session")
    private let videoQueue = DispatchQueue(label: "cam.video", qos: .userInteractive)
    private let videoOutput = AVCaptureVideoDataOutput()
    private var input: AVCaptureDeviceInput?
    private var device: AVCaptureDevice?

    private let pipeline: FramePipeline

    // Shared state (guarded by `lock`)
    private let lock = NSLock()
    private var resetPicture: CIImage?
    private var opened = false
    private var choosing = false
    private var choiceBlocked = false
    private var choiceReady = false
    private var recentLock = RecentLock() // video queue only

    // Reserve the next opening atomically, including frames already in flight.
    func beginChoice() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !choosing, !_switching, !_armed || !opened else { return false }
        gate.clearPicture()
        choosing = true
        _generation &+= 1
        return true
    }

    func endChoice(accepted: Bool) {
        lock.lock()
        choiceBlocked = !accepted
        choiceReady = accepted
        gate.clearPicture()
        gate.muteAudio(now: CACurrentMediaTime())
        choosing = false
        _generation &+= 1
        lock.unlock()
    }

    private var _latest: CIImage?
    private var _seq = 0
    private var _config = RenderConfig()
    private var _albedo: CIImage?
    private var _albedoMirrored: CIImage?
    private var _armed = true
    private var _trigger = ""
    private var _snapCount = 0
    private var _allowSnap = false

    func allowSnap(_ enabled: Bool) {
        lock.lock()
        if enabled && !_allowSnap { gate.muteAudio(now: CACurrentMediaTime()) }
        _allowSnap = enabled
        lock.unlock()
    }
    private var recorder: AttemptRecorder?

    func acceptSnap() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        _snapCount += 1
        return _allowSnap && revealLocked(source: "snap")
    }

    func reveal(source: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return revealLocked(source: source)
    }

    private func revealLocked(source: String) -> Bool {
        let now = CACurrentMediaTime()
        guard _armed, !_switching, !choosing, !choiceBlocked,
              source == "settings" || gate.permits(audio: source == "snap", now: now) else { return false }
        gate.changed(now: now)
        _armed = false
        _trigger = source
        return true
    }

    func recordAttempt(completion: @escaping (String) -> Void) {
        videoQueue.async {
            guard self.recorder == nil else { return }
            let attempt = AttemptRecorder { message in
                DispatchQueue.main.async { completion(message) }
            }
            self.recorder = attempt
            self.videoQueue.asyncAfter(deadline: .now() + 20) { [weak attempt] in
                if let attempt = attempt, self.recorder === attempt { self.endAttempt() }
            }
        }
    }

    func stopAttempt() { videoQueue.async { self.endAttempt() } }

    private func endAttempt(error: Error? = nil) {
        let attempt = recorder
        recorder = nil
        attempt?.finish(error: error)
    }

    private var _generation = 0
    private var _switching = false
    // Only accessed on videoQueue.
    private var previewGeneration = -1
    private var previewGuard = PreviewGuard()
    private var protectedFrame: CIImage?
    private var _gateUntilReady = true
    private var _gateStart: CFTimeInterval = CACurrentMediaTime()
    private var _gateImage: CIImage?
    private var _position: AVCaptureDevice.Position = .front
    private var _onAutoRearm: (() -> Void)?
    private var gate = RevealGate()
    private var displayTicket = DisplayTicket()
    struct DisplayTicket {
        var generation = -1
        var seq = -1
        var live = false
        var visible = false
        var captured = 0.0
    }
    /// Rotation that makes this camera's frames upright with the phone held in portrait.
    /// 90 for sensors mounted sideways (most), 0 for the newer portrait-mounted square selfie sensor.
    private var _portraitAngle: CGFloat = 90
    /// The active camera's horizontal field of view (degrees, across the picture's long side) and
    /// zoom, so the tracker knows the real perspective (0 = unknown).
    private var _fovDegrees: Double = 0
    private var _zoom: CGFloat = 1
    private var _learnedAngles: [Int: CGFloat] = CameraEngine.loadLearnedAngles()   // by camera position
    /// Phone clearly held upright (from the motion sensor). Only then is the system's rotation
    /// trustworthy: lying down, face up or face down it can be anything.
    private var _deviceIsPortrait = false
    private let motion = CMMotionManager()

    /// The camera's mounting never changes, so a rotation learned once (phone upright) is kept for
    /// good, even across launches.
    private static func loadLearnedAngles() -> [Int: CGFloat] {
        var out: [Int: CGFloat] = [:]
        for pos in [AVCaptureDevice.Position.front, .back] {
            if let v = UserDefaults.standard.object(forKey: "rotationAngle\(pos.rawValue)") as? Double { out[pos.rawValue] = CGFloat(v) }
        }
        return out
    }

    // Session-queue-only state
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var orientationObserver: NSObjectProtocol?

    // Video-queue-only state
    private var gateFade = 0
    private var gateFadeLength = 6
    /// The last picture shown with the fake on it: the fade out of the opening black never lets a
    /// frame without the fake show through.
    private var lastFakeOut: CIImage?
    private var lastStatusSent: CFTimeInterval = 0
    private var lastFrameTime: Double = -1
    private var fps: Double = 30
    /// How long each frame takes to analyse and paint (milliseconds, smoothed; debug view).
    private var processMs: Double = 0

    /// Main-thread callback with tracking info for the debug view.
    var onStatus: ((EngineStatus) -> Void)?
    /// Main-thread callback when the camera (and its zoom options) changes.
    var onCameraChanged: ((AVCaptureDevice.Position, [ZoomStop]) -> Void)?

    var onAutoRearm: (() -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onAutoRearm }
        set { lock.lock(); _onAutoRearm = newValue; lock.unlock() }
    }

    struct EngineStatus {
        var tracking: String
        var source: String
        var reason: String
        var cardness: Double
        var armed: Bool
        var fps: Double
        var info: String = ""      // frame size, rotation, what detection saw (debug view)
    }

    /// A zoom button: its label and the device zoom factor it maps to.
    struct ZoomStop: Equatable {
        var label: String
        var factor: CGFloat
    }

    override init() {
        let device = MTLCreateSystemDefaultDevice()!
        let ctx = CIContext(mtlDevice: device, options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            .cacheIntermediates: false
        ])
        metalDevice = device
        ciContext = ctx
        let pipe = FramePipeline(context: ctx)
        // (the camera's 1920 x 1080 frames are looked at half size; test frames of other sizes get
        // the same detail)
        pipe.tracker.analysisLongSide = 960
        pipeline = pipe
        super.init()
    }

    // MARK: - Public controls (any thread)

    var latestImage: CIImage? {
        lock.lock(); defer { lock.unlock() }
        return _latest
    }

    /// The newest picture and its number (goes up by one with every camera frame), so the screen
    /// can draw each new frame the moment it is ready and skip redrawing an old one.
    var latestFrame: (image: CIImage?, seq: Int, ticket: DisplayTicket) {
        lock.lock(); defer { lock.unlock() }
        return (_latest, _seq, displayTicket)
    }

    func didPresent(_ ticket: DisplayTicket) {
        lock.lock(); defer { lock.unlock() }
        guard _armed, !_switching, !choosing, !choiceBlocked, displayTicket.visible, ticket.generation == _generation else { return }
        gate.presented(sequence: ticket.seq, live: ticket.live, visible: ticket.visible,
                       captured: ticket.captured, now: CACurrentMediaTime())
    }

    var isArmed: Bool {
        lock.lock(); defer { lock.unlock() }
        return _armed
    }

    var position: AVCaptureDevice.Position {
        lock.lock(); defer { lock.unlock() }
        return _position
    }

    func arm(opening: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = CACurrentMediaTime()
        guard opening || (!_armed && !_switching && !choosing && !choiceBlocked && gate.canReset(now: now)) else { return false }
        if !_armed { _trigger = "rearm" }
        if Tuning.protectedPreview { resetCoverLocked(keepPicture: !opening) }
        if !opening { gate.changed(now: now) }
        _armed = true
        return true
    }

    private func resetCoverLocked(keepPicture: Bool = false) {
        resetPicture = keepPicture ? _latest : nil
        opened = false
        _generation &+= 1
        _gateUntilReady = true
        gate.clearPicture()
        _gateImage = nil
        if !keepPicture, let extent = _latest?.extent {
            _latest = CIImage(color: .black).cropped(to: extent)
            _seq &+= 1
        }
    }

    func setConfig(_ cfg: RenderConfig) {
        lock.lock()
        let mirrorChanged = cfg.mirror != _config.mirror
        _config = cfg
        lock.unlock()
        if mirrorChanged { sessionQueue.async { self.applyConnectionSettings() } }
    }

    func setFace(_ cg: CGImage) {
        let a = FramePipeline.makeAlbedo(cg)
        lock.lock()
        _albedo = a.normal
        _albedoMirrored = a.mirrored
        lock.unlock()
    }

    /// Hide the live view behind `cover` until the fake is on the card (opening the app: no timeout;
    /// a camera flip: a short one), so the real face is never seen while tracking starts up.
    private func beginGate(cover: CIImage?) {
        lock.lock()
        if Tuning.protectedPreview { resetCoverLocked() }
        _gateUntilReady = true
        _gateStart = CACurrentMediaTime()
        _gateImage = cover
        lock.unlock()
    }

    // MARK: - Session

    func start() {
        if !motion.isDeviceMotionActive && motion.isDeviceMotionAvailable {
            // Learn the camera rotation only while the phone is clearly upright in portrait (gravity
            // pointing down the phone). Lying down or flat, the system's angle is unreliable, and
            // following it is what turned the picture sideways and kept resetting the tracker.
            motion.deviceMotionUpdateInterval = 0.1
            motion.startDeviceMotionUpdates(to: OperationQueue()) { [weak self] m, _ in
                guard let self = self, let g = m?.gravity else { return }
                let upright = g.y < -0.8 && abs(g.x) < 0.45 && abs(g.z) < 0.6
                self.lock.lock()
                let was = self._deviceIsPortrait
                self._deviceIsPortrait = upright
                self.lock.unlock()
                if upright && !was { self.sessionQueue.async { self.learnPortraitAngle() } }
            }
        }
        sessionQueue.async {
            if self.session.inputs.isEmpty { self.configure(position: self.position) }
            self.videoQueue.async { self.recentLock = RecentLock(); self.pipeline.reset() }
            self.beginGate(cover: nil)
            if !self.session.isRunning { self.session.startRunning() }
        }
    }

    func stop() {
        stopAttempt()
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func switchCamera() {
        stopAttempt()
        // Freeze a blurred copy of the current view as cover, like a normal camera flip.
        if Tuning.protectedPreview {
            lock.lock()
            guard !_switching else { lock.unlock(); return }
            _switching = true
            resetCoverLocked()
            lock.unlock()
        } else {
            beginGate(cover: blurredSnapshot())
        }
        sessionQueue.async {
            let newPos: AVCaptureDevice.Position = self.position == .front ? .back : .front
            self.configure(position: newPos)
            self.videoQueue.async {
                self.recentLock = RecentLock(); self.pipeline.reset()
                self.lock.lock()
                self._switching = false
                self.lock.unlock()
            }
        }
    }

    func setZoom(_ factor: CGFloat, animated: Bool = true) {
        sessionQueue.async {
            guard let d = self.device else { return }
            let f = min(max(factor, d.minAvailableVideoZoomFactor), min(d.maxAvailableVideoZoomFactor, 32))
            do {
                try d.lockForConfiguration()
                if animated { d.ramp(toVideoZoomFactor: f, withRate: 12) } else { d.videoZoomFactor = f }
                d.unlockForConfiguration()
            } catch {}
            self.lock.lock(); self._zoom = f; self.lock.unlock()
            self.videoQueue.async { self.recentLock = RecentLock(); self.pipeline.reset() }
        }
    }

    /// Point in normalized frame coordinates (0...1, origin top-left of the upright, as-displayed frame).
    func focus(at p: CGPoint) {
        sessionQueue.async {
            guard let d = self.device else { return }
            // Device coordinates are in the sensor's own orientation: undo the rotation.
            var x = p.x
            if self.position == .front && self.currentConfig.mirror { x = 1 - x }
            self.lock.lock(); let angle = self._portraitAngle; self.lock.unlock()
            let devicePoint: CGPoint
            switch Int(angle.rounded()) % 360 {
            case 0: devicePoint = CGPoint(x: x, y: p.y)
            case 180: devicePoint = CGPoint(x: 1 - x, y: 1 - p.y)
            case 270: devicePoint = CGPoint(x: 1 - p.y, y: x)
            default: devicePoint = CGPoint(x: p.y, y: 1 - x)
            }
            do {
                try d.lockForConfiguration()
                // Keep focus/exposure continuous (just biased to the tapped point) so tracking never
                // gets stuck with a locked, wrong focus.
                if d.isFocusPointOfInterestSupported, d.isFocusModeSupported(.continuousAutoFocus) {
                    d.focusPointOfInterest = devicePoint; d.focusMode = .continuousAutoFocus
                }
                if d.isExposurePointOfInterestSupported, d.isExposureModeSupported(.continuousAutoExposure) {
                    d.exposurePointOfInterest = devicePoint; d.exposureMode = .continuousAutoExposure
                }
                d.unlockForConfiguration()
            } catch {}
        }
    }

    private var currentConfig: RenderConfig {
        lock.lock(); defer { lock.unlock() }
        return _config
    }

    private func configure(position: AVCaptureDevice.Position) {
        // Center Stage (the selfie camera panning and zooming to follow faces) would move the card
        // around in the picture by itself: keep the framing fixed.
        AVCaptureDevice.centerStageControlMode = .app
        AVCaptureDevice.isCenterStageEnabled = false
        session.beginConfiguration()
        session.automaticallyConfiguresApplicationAudioSession = false
        if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
        } else {
            session.sessionPreset = .high
        }

        if let old = input { session.removeInput(old) }
        let d: AVCaptureDevice?
        if position == .back {
            d = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        } else {
            d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
        }
        guard let dev = d, let newInput = try? AVCaptureDeviceInput(device: dev), session.canAddInput(newInput) else {
            session.commitConfiguration()
            return
        }
        session.addInput(newInput)
        input = newInput
        device = dev
        lock.lock(); _position = position; lock.unlock()

        // Which way up are this camera's frames? Newer phones mount the selfie sensor in portrait,
        // older ones sideways, so ask the system instead of assuming 90 degrees.
        rotationObservation = nil
        let coordinator = AVCaptureDevice.RotationCoordinator(device: dev, previewLayer: nil)
        rotationCoordinator = coordinator
        lock.lock(); let portraitNow = _deviceIsPortrait; lock.unlock()
        let angle = coordinator.videoRotationAngleForHorizonLevelCapture
        lock.lock()
        if portraitNow {
            // Held upright: the system's horizon-level angle is the one we need.
            _portraitAngle = angle
            _learnedAngles[position.rawValue] = angle
            UserDefaults.standard.set(Double(angle), forKey: "rotationAngle\(position.rawValue)")
        } else if let known = _learnedAngles[position.rawValue] {
            _portraitAngle = known
        } else {
            _portraitAngle = position == .back ? 90 : angle
        }
        lock.unlock()
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] _, _ in
            self?.sessionQueue.async { self?.learnPortraitAngle() }
        }

        if !session.outputs.contains(videoOutput) {
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
        }
        applyConnectionSettings()
        session.commitConfiguration()

        // Zoom stops: "1x" is the main wide lens; on multi-camera devices that is a switch-over factor.
        var stops: [ZoomStop] = []
        var oneX: CGFloat = 1
        do {
            try dev.lockForConfiguration()
            dev.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            dev.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
            if position == .back {
                let switches = dev.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
                if let first = switches.first, dev.isVirtualDevice, dev.constituentDevices.first?.deviceType == .builtInUltraWideCamera {
                    oneX = first
                    stops.append(ZoomStop(label: ".5", factor: 1))
                }
                stops.append(ZoomStop(label: "1", factor: oneX))
                for m: CGFloat in [2, 4, 8] where oneX * m <= dev.maxAvailableVideoZoomFactor {
                    stops.append(ZoomStop(label: "\(Int(m))", factor: oneX * m))
                }
            }
            dev.videoZoomFactor = oneX
            dev.unlockForConfiguration()
        } catch {
            print("Device config error: \(error)")
        }
        lock.lock()
        _fovDegrees = Double(dev.activeFormat.videoFieldOfView)
        _zoom = oneX
        lock.unlock()
        let cb = onCameraChanged
        DispatchQueue.main.async { cb?(position, stops) }
    }

    /// While the phone is upright, the system's horizon-level angle is exactly the rotation the
    /// portrait-only app needs; keep it (session queue).
    private func learnPortraitAngle() {
        guard let c = rotationCoordinator else { return }
        lock.lock()
        let portrait = _deviceIsPortrait
        let changed = portrait && _portraitAngle != c.videoRotationAngleForHorizonLevelCapture
        if portrait {
            _portraitAngle = c.videoRotationAngleForHorizonLevelCapture
            _learnedAngles[_position.rawValue] = _portraitAngle
            UserDefaults.standard.set(Double(_portraitAngle), forKey: "rotationAngle\(_position.rawValue)")
        }
        lock.unlock()
        if changed {
            applyConnectionSettings()
            videoQueue.async { self.recentLock = RecentLock(); self.pipeline.reset() }
        }
    }

    private func applyConnectionSettings() {
        guard let conn = videoOutput.connection(with: .video) else { return }
        lock.lock(); let angle = _portraitAngle; lock.unlock()
        if conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle }
        lock.lock(); let mirror = _config.mirror && _position == .front; lock.unlock()
        if conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = mirror
        }
    }

    // MARK: - Snapshots

    private func blurredSnapshot() -> CIImage? {
        guard let img = latestImage else { return nil }
        let ext = img.extent
        let small = img.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
        let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: 10).cropped(to: small.extent)
        guard let cg = ciContext.createCGImage(blurred, from: small.extent) else { return nil }
        return CIImage(cgImage: cg)
            .transformed(by: CGAffineTransform(scaleX: ext.width / small.extent.width, y: ext.height / small.extent.height))
            .cropped(to: ext)
    }

    /// Maps a rectangle in the full-screen preview (aspect-filled) to normalized frame coordinates
    /// (origin top-left).
    func normalizedRect(viewRect: CGRect, viewSize: CGSize) -> CGRect {
        guard let ext = latestImage?.extent, ext.width > 0, viewSize.width > 0 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let s = max(viewSize.width / ext.width, viewSize.height / ext.height)
        let dw = ext.width * s, dh = ext.height * s
        let ox = (viewSize.width - dw) / 2, oy = (viewSize.height - dh) / 2
        let r = CGRect(x: (viewRect.minX - ox) / dw, y: (viewRect.minY - oy) / dh,
                       width: viewRect.width / dw, height: viewRect.height / dh)
        return r.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    /// Maps a point in the full-screen preview to normalized frame coordinates (origin top-left), clamped.
    func normalizedPoint(viewPoint p: CGPoint, viewSize: CGSize) -> CGPoint {
        guard let ext = latestImage?.extent, ext.width > 0, viewSize.width > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        let s = max(viewSize.width / ext.width, viewSize.height / ext.height)
        let dw = ext.width * s, dh = ext.height * s
        let ox = (viewSize.width - dw) / 2, oy = (viewSize.height - dh) / 2
        return CGPoint(x: min(max((p.x - ox) / dw, 0), 1), y: min(max((p.y - oy) / dh, 0), 1))
    }

    /// The picture currently on screen (fake card included), cropped to `crop`
    /// (normalized, origin top-left). Selfies are saved un-mirrored, like the built-in camera.
    func snapshot(crop: CGRect) -> UIImage? {
        guard var img = latestImage else { return nil }
        let ext = img.extent
        let r = CGRect(x: ext.minX + crop.minX * ext.width,
                       y: ext.minY + (1 - crop.maxY) * ext.height,
                       width: crop.width * ext.width,
                       height: crop.height * ext.height).integral.intersection(ext)
        lock.lock(); let unmirror = _config.mirror && _position == .front; lock.unlock()
        img = img.cropped(to: r)
        if unmirror {
            img = img.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -(r.minX * 2 + r.width), y: 0))
        }
        guard let cg = ciContext.createCGImage(img, from: img.extent,
                                               format: .RGBA8,
                                               colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: - Per-frame pipeline

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !testMode, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        handleFrame(pb, time: t)
    }

    /// Test runs (simulator, no camera): frames are fed in here instead of from the camera.
    var testMode = false
    /// Called after every frame in test runs: the pipeline's result and whether the trick was armed.
    var onTestFrame: ((FramePipeline.Output, Bool) -> Void)?

    /// Runs one test frame through exactly the same path as a camera frame (on the video queue).
    func processTestFrame(_ pb: CVPixelBuffer, time: Double) {
        videoQueue.sync { handleFrame(pb, time: time) }
    }

    private func handleFrame(_ pb: CVPixelBuffer, time t: Double) {
        lock.lock()
        guard !_switching else { lock.unlock(); return }
        let generation = _generation
        let reset = resetPicture
        let selected = choiceReady
        let cfg = _config
        let armed = _armed
        let mirrored = cfg.mirror && _position == .front
        let albedo = mirrored ? _albedoMirrored : _albedo
        let gating = _gateUntilReady
        let gateStart = _gateStart
        let gateImage = _gateImage
        let autoRearm = _onAutoRearm
        let fov = _fovDegrees, zoom = _zoom
        lock.unlock()

        // The camera's real focal length, as a fraction of the picture's short side.
        if fov > 20, fov < 160 {
            let w = Double(CVPixelBufferGetWidth(pb)), h = Double(CVPixelBufferGetHeight(pb))
            let f = max(w, h) / 2 / tan(fov / 2 * .pi / 180) * Double(max(zoom, 1))
            let frac = f / max(1, min(w, h))
            if frac > 0.4, frac < 4, abs(frac - PlanarTracker.focalFraction) > 0.005 { PlanarTracker.focalFraction = frac }
        }

        if lastFrameTime > 0, t > lastFrameTime { fps = 0.9 * fps + 0.1 / (t - lastFrameTime) }
        lastFrameTime = t

        let started = CACurrentMediaTime()
        // (whether the fake is painted is asked again just before the frame is shown, so a snap that
        // came while this frame was being analysed reveals the card on this very frame)
        let result = pipeline.process(pb, time: t, cfg: cfg, armed: armed, albedo: albedo,
                                      armedNow: { [weak self] in self?.isArmed ?? armed })
        processMs = 0.9 * processMs + 0.1 * (CACurrentMediaTime() - started) * 1000
        var out = result.image
        let extent = out.extent
        let now = CACurrentMediaTime()
        var visibleFake = result.drewOverlay
        var presentation = "live"
        if Tuning.protectedPreview {
            if previewGeneration != generation {
                previewGeneration = generation
                previewGuard = PreviewGuard()
                protectedFrame = nil
            }
            // Camera analysis continues under the voice gate and during the reveal.
            // Reuse evidence only. The new image must itself have a verified overlay.
            let measured = armed ? result.verified : result.measuredFace
            let stable = recentLock.record(measured ? result.quad?.points : nil, time: t)
            let action = previewGuard.next(armed: isArmed, verified: result.verified, time: t,
                                           warm: reset != nil, recentLock: stable && (selected || reset != nil),
                                           corners: result.quad?.points ?? [])
            presentation = action.rawValue
            let black = CIImage(color: .black).cropped(to: extent)
            visibleFake = action == .live || (action == .frozen && previewGuard.fadeFrames == 0)
            switch action {
            case .black:
                protectedFrame = nil
                out = reset ?? black
                if reset != nil { presentation = "reset" }
            case .revealed:
                protectedFrame = nil
            case .frozen:
                // Never put stale coordinates on a moving camera image.
                out = protectedFrame ?? black
            case .live, .fade:
                if action == .fade {
                    out = fade(black, over: result.image, alpha: CGFloat(previewGuard.fadeFrames) / 3, extent: extent)
                }
                protectedFrame = out
            }
        } else {
            // Start-up / camera-flip cover.
            if gating {
                let elapsed = now - gateStart
                let ready: Bool
                if armed {
                    // Opening the app: black until the fake is on the card and has held there for three
                    // frames. Never on a timer, so the real card can't show: with no card found it stays
                    // black (a reveal, the volume button, shows the camera). A camera flip still gives up
                    // after a moment, its blurred picture being no help to anyone.
                    ready = (result.drewOverlay && pipeline.tracker.stableFrames >= 3)
                        || (gateImage != nil && elapsed > 1.2)
                } else {
                    ready = elapsed > 0.35
                }
                if ready {
                    lock.lock(); _gateUntilReady = false; lock.unlock()
                    // (from black: two frames, like a real camera coming on; a camera flip keeps its
                    // slower dissolve from the blurred picture)
                    gateFade = gateImage == nil ? 2 : 6
                    gateFadeLength = gateImage == nil ? 3 : 6
                } else {
                    out = (gateImage ?? CIImage(color: .black)).cropped(to: extent)
                }
            }
            if gateFade > 0 {
                let cover = (gateImage ?? CIImage(color: .black)).cropped(to: extent)
                // (armed, a frame without the fake never shows through the fade: the last one with it)
                let base = (armed && !result.drewOverlay) ? (lastFakeOut ?? cover) : out
                out = fade(cover, over: base, alpha: CGFloat(gateFade) / CGFloat(gateFadeLength), extent: extent)
                gateFade -= 1
            }
            // (kept only while the cover is up or fading: a held camera frame ties up one of its buffers)
            if gating || gateFade > 0 {
                if result.drewOverlay { lastFakeOut = result.image }
            } else {
                lastFakeOut = nil
            }

        }

        // Auto re-arm once the real card has been out of view for two seconds (FramePipeline).
        let armedAfter = isArmed
        if pipeline.autoRearmDue(armed: armedAfter, now: t), let cb = autoRearm {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let valid = self._generation == generation && !self.choosing && !self._armed
                self.lock.unlock()
                if valid { cb() }
            }
        }

        lock.lock()
        guard generation == _generation, !_switching, !((choosing || choiceBlocked) && _armed) else { lock.unlock(); return }
        if presentation == "fade" || visibleFake {
            choiceReady = false
            opened = true
            resetPicture = nil
        }
        _latest = out
        _seq &+= 1
        if !visibleFake { gate.clearPicture() }
        displayTicket = DisplayTicket(generation: generation, seq: _seq,
            live: presentation == "live" && result.verified, visible: visibleFake, captured: started)
        let trigger = _trigger, snapCount = _snapCount, shownArmed = _armed
        lock.unlock()

        if let recorder = recorder {
            do {
                try recorder.append(pb, time: t, status: pipeline.currentInputStatus, output: result,
                                    preview: presentation, armed: shownArmed, trigger: trigger,
                                    snapCount: snapCount, focal: Double(PlanarTracker.focalFraction))
            } catch { endAttempt(error: error) }
        }

        if now - lastStatusSent > 0.2, let cb = onStatus {
            lastStatusSent = now
            let s = result.status
            lock.lock(); let rot = Int(_portraitAngle); lock.unlock()
            let info = "\(Int(extent.width))x\(Int(extent.height)) rot \(rot) \(Int(processMs.rounded())) ms  \(pipeline.tracker.lastDebug.prefix(70))"
            let st = EngineStatus(tracking: s.tracking, source: s.source, reason: presentation == "live" ? s.reason : presentation + " " + s.reason,
                                  cardness: s.cardness, armed: armed, fps: fps, info: info)
            DispatchQueue.main.async { cb(st) }
        }
        onTestFrame?(result, armed)
    }

    private func fade(_ top: CIImage, over base: CIImage, alpha: CGFloat, extent: CGRect) -> CIImage {
        let d = CIFilter.dissolveTransition()
        d.inputImage = base
        d.targetImage = top.cropped(to: extent)
        d.time = Float(alpha)
        return (d.outputImage ?? base).cropped(to: extent)
    }
}
