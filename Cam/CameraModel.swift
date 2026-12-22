import SwiftUI
import AVFoundation
import AudioToolbox
import Combine
import Photos
import UIKit

/// Glue between the UI, the settings, the camera engine and the triggers.
final class CameraModel: ObservableObject {
    let engine = CameraEngine()
    let settings = AppSettings.shared
    private let snap = SnapDetector()
    private var bag = Set<AnyCancellable>()
    weak var previewView: PreviewView?

    private var e2e: E2ETest?
    @Published var capturingAttempt = false
    @Published var attemptMessage = ""

    func recordAttempt() {
        capturingAttempt = true
        attemptMessage = ""
        engine.recordAttempt { [weak self] message in
            self?.capturingAttempt = false
            self?.attemptMessage = message
        }
    }

    @Published var showSettings = false
    @Published var armed = true
    @Published var status = CameraEngine.EngineStatus(tracking: "searching", source: "none", reason: "",
                                                      cardness: 0, armed: true, fps: 0)
    @Published var snapLevel: Float = 0
    @Published var lastPhoto: UIImage?
    @Published var flash = false
    @Published var focusPoint: CGPoint?
    @Published var settingsVisible = false { didSet { updateMeter() } }

    // Camera chrome state (mostly cosmetic, like the built-in camera's toggles)
    @Published var position: AVCaptureDevice.Position = .front
    @Published var zoomStops: [CameraEngine.ZoomStop] = []
    @Published var zoomIndex = 0
    @Published var flashMode = 0          // 0 auto, 1 on, 2 off
    @Published var liveOn = true
    @Published var centerStageOn = true
    @Published var modeIndex = 4          // index into `modes`
    let modes = ["TIME-LAPSE", "SLO-MO", "CINEMATIC", "VIDEO", "PHOTO", "PORTRAIT", "PANO"]
    @Published var recording = false
    var isVideoMode: Bool { ["TIME-LAPSE", "SLO-MO", "CINEMATIC", "VIDEO"].contains(modes[modeIndex]) }

    /// Read from the audio thread; only feed the level meter when someone can see it.
    @Published private(set) var listening = false
    @Published private(set) var voiceMessage = ""
    private var listener: CardListener?

    @Published private(set) var needsChoice = false
    private var pendingReset = false
    private var crowd = CrowdConfirmation()
    private weak var heldListener: CardListener?
    private var prepared: (card: SpokenCard, filename: String?, image: CGImage)?

    func holdVoice(_ state: UIGestureRecognizer.State) {
        switch state {
        case .began:
            guard !listening, !settingsVisible else { return }
            toggleVoice()
            heldListener = listener
        case .ended: heldListener?.release()
        case .cancelled, .failed: heldListener?.cancel()
        default: break
        }
    }

    private func prepareVoiceFace(_ card: SpokenCard) {
        let key = SpokenCard.resource(rank: card.rank, suit: card.suit)
        let file = settings.voiceFaces[key]
        guard prepared?.card != card || prepared?.filename != file else { return }
        prepared = nil
        let image: CGImage?
        if let file { image = CardImporter.loadFace(named: file) }
        else { image = CardFaceRenderer.deckFace(rank: card.rank, suit: card.suit) }
        if let image { prepared = (card, file, image) }
    }

    func toggleVoice() {
        if let listener { listener.cancel(); return }
        guard active, engine.beginChoice() else {
            voiceMessage = "Reveal first to choose the next card."
            if settings.haptics { UINotificationFeedbackGenerator().notificationOccurred(.error) }
            return
        }
        listening = true
        updateMeter()
        snap.stop()
        voiceMessage = "Preparing microphone…"
        let session = CardListener(repeatRequired: settings.repeatCard)
        session.prepare = { [weak self] card in self?.prepareVoiceFace(card) }
        listener = session
        session.ready = { [weak self] in
            guard let self else { return }
            self.voiceMessage = self.settings.repeatCard ? "Listening for the same card twice…" : "Listening…"
            if self.settings.haptics { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        }
        session.completion = { [weak self, weak session] card, message in
            guard let self, let session, self.listener === session else { return }
            if self.settings.repeatCard {
                switch self.crowd.decide(card, repeated: session.repeated, now: CACurrentMediaTime()) {
                case .repeatName:
                    self.completeChoice(nil, "Heard once. Hold again and repeat within ten seconds.", waiting: true)
                    return
                case .reject:
                    self.completeChoice(nil, card == nil ? message : "Names differed. Start again.")
                    return
                case .accept: break
                }
            } else { self.crowd = CrowdConfirmation() }
            self.completeChoice(card, message)
        }
        session.start()
    }

    func selectSwipe(_ direction: String) {
        guard active, !settingsVisible, let phrase = settings.swipeCards[direction],
              let card = SpokenCard(phrase) else { return }
        crowd = CrowdConfirmation()
        if let listener {
            listener.completion = nil
            listener.cancel()
            self.listener = nil
            pendingReset = false
        } else if !engine.beginChoice() { return }
        completeChoice(card, "")
    }

    func usePickerChoice() {
        guard !listening, needsChoice else { return }
        crowd = CrowdConfirmation()
        refreshFace()
        needsChoice = false
        updateMeter()
        engine.endChoice(accepted: true)
        voiceMessage = "Picker selection ready."
    }

    private func completeChoice(_ card: SpokenCard?, _ message: String, waiting: Bool = false) {
        listener = nil
        voiceMessage = message
        if let card { prepareVoiceFace(card) }
        let accepted = card != nil && prepared != nil
        if let card, let face = prepared {
            settings.importedFace = face.filename
            settings.rank = card.rank
            settings.suit = card.suit
            engine.setFace(face.image)
            lastFaceKey = faceKey
            voiceMessage = "Selected " + AppSettings.rankNames[card.rank - 1] + AppSettings.suitSymbols[card.suit]
        } else if card != nil { voiceMessage = "Card photo unavailable. Check its assignment." }
        prepared = nil
        needsChoice = !accepted
        engine.endChoice(accepted: !needsChoice)
        listening = false
        let reset = pendingReset && accepted && active && !settingsVisible
        pendingReset = false
        if reset { rearm() }
        if active && settings.snapEnabled { snap.start() }
        updateMeter()
        if active && settings.haptics && !reset {
            UINotificationFeedbackGenerator().notificationOccurred(accepted ? .success : (waiting ? .warning : .error))
        }
    }

    private var active = false
    private var interrupted = false
    func pauseTriggers() {
        interrupted = true
        crowd = CrowdConfirmation()
        pendingReset = false
        updateMeter()
        if listener?.recordingStarted == true { listener?.cancel() }
    }
    private var meterActive = false
    private func updateMeter() {
        meterActive = settings.debug || settingsVisible
        let ready = active && !interrupted && !settingsVisible
        engine.allowSnap(ready && settings.snapEnabled && !listening && !needsChoice)
        MainActor.assumeIsolated { previewView?.setHardwareButtonsEnabled(ready && settings.buttonsEnabled) }
    }

    /// Screen size and the 3:4 photo area on it (set by the layout).
    var viewSize = CGSize(width: 402, height: 874)
    var photoRect = CGRect(x: 0, y: 128, width: 402, height: 536)

    init() {
        engine.onStatus = { [weak self] st in self?.status = st }
        engine.onCameraChanged = { [weak self] pos, stops in
            guard let self = self else { return }
            self.position = pos
            self.zoomStops = stops
            self.zoomIndex = stops.firstIndex { $0.label == "1" } ?? 0
        }
        // Layout checks in the simulator (no camera there): show the front or back camera controls.
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-demoBack") {
            position = .back
            zoomStops = [(".5", 1.0), ("1", 2.0), ("2", 4.0), ("4", 8.0), ("8", 16.0)].map { CameraEngine.ZoomStop(label: $0.0, factor: $0.1) }
            zoomIndex = 1
        } else if args.contains("-demoFront") {
            position = .front
        }
        // (the real card goes on screen straight from the audio thread, the moment the snap is
        // heard. Only accepted snaps update the controls on the main thread.)
        let cam = engine
        snap.onSnapNow = { [weak cam, weak self] in
            guard cam?.acceptSnap() == true else { return }
            DispatchQueue.main.async {
                guard let self = self, !self.engine.isArmed, self.armed else { return }
                self.armed = false
                if self.settings.haptics { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            }
        }
        snap.onLevel = { [weak self] lvl in
            guard let self = self, self.meterActive else { return }
            DispatchQueue.main.async { self.snapLevel = max(lvl, self.snapLevel * 0.85) }
        }

        settings.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.applySettings() }
            }
            .store(in: &bag)
        applySettings()
        loadLatestLibraryPhoto()
    }

    func applySettings() {
        if !settings.repeatCard { crowd = CrowdConfirmation() }
        engine.setConfig(settings.renderConfig)
        if settings.autoRearm {
            engine.onAutoRearm = { [weak self] in
                guard let self, self.active, self.settings.autoRearm, !self.settingsVisible else { return }
                self.rearm()
            }
        } else {
            engine.onAutoRearm = nil
        }
        Tuning.tiltHold = settings.steadyHold
        snap.sensitivity = settings.snapSensitivity
        if active && !listening && settings.snapEnabled { snap.start() } else { snap.stop() }
        updateMeter()
        refreshFace()
    }

    private var lastFaceKey = ""
    private var faceKey: String { "\(settings.rank)-\(settings.suit)-\(settings.importedFace ?? "")" }
    func refreshFace() {
        let key = faceKey
        guard key != lastFaceKey else { return }
        lastFaceKey = key
        if let name = settings.importedFace, let cg = CardImporter.loadFace(named: name) {
            engine.setFace(cg)
        } else if settings.importedFace != nil {
            settings.importedFace = nil
            refreshFace()
        } else if let cg = CardFaceRenderer.deckFace(rank: settings.rank, suit: settings.suit) {
            engine.setFace(cg)
        }
    }

    func start() {
        interrupted = false
        guard !active else { updateMeter(); return }
        active = true
        if settings.snapEnabled { snap.start() }
        updateMeter()
        // Opening the app always starts armed (the fake card ready).
        _ = engine.arm(opening: true)
        armed = true
        // Simulator end-to-end test: frames from a file instead of the camera.
        if let name = E2ETest.argument("-e2e") {
            guard e2e == nil else { return }
            let presses = Set((E2ETest.argument("-e2ePress") ?? "").split(separator: ",").compactMap { Int($0) })
            let test = E2ETest(engine: engine) { [weak self] in self?.hardwareButtonPressed() }
            e2e = test
            test.run(name: name, presses: presses)
            return
        }
        AVCaptureDeviceAuthorization.request { [weak self] ok in
            guard ok, let self = self, self.active else { return }
            self.engine.start()
        }
    }

    func stop() {
        active = false
        crowd = CrowdConfirmation()
        pendingReset = false
        listener?.cancel()
        updateMeter()
        snap.stop()
        engine.stop()
    }

    // MARK: - Triggers

    func trigger(source: String) {
        guard active, !interrupted, !listening, !needsChoice, !settingsVisible || source == "settings",
              engine.reveal(source: source) else { return }
        armed = false
        if settings.haptics {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    func rearm() {
        guard active, !interrupted, !needsChoice, !listening, engine.arm() else { return }
        armed = true
        if settings.haptics {
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }

    /// Volume up, volume down or Camera Control: a press reveals, the next press re-arms. A press
    /// within 0.4 s of the last change is ignored, so a quick double press does one thing only
    /// (revealed + double press = re-armed, and it stays armed).
    private var lastButtonChange: CFTimeInterval = -10
    func hardwareButtonPressed() {
        guard active, !interrupted, !settingsVisible, settings.buttonsEnabled else { return }
        let now = CACurrentMediaTime()
        // (also drops the same press arriving twice, once from each way of hearing the buttons: those
        // come within a tenth of a second; a quick second press to put the fake back is kept)
        guard now - lastButtonChange > 0.4 else { return }
        if listening {
            if listener?.closing == true && !engine.isArmed {
                pendingReset = true
                lastButtonChange = now
            }
            return
        }
        lastButtonChange = now
        if armed { trigger(source: "button") } else { rearm() }
    }

    /// `p` in view points, `size` the full preview size.
    func handleTap(at p: CGPoint, in size: CGSize) {
        withAnimation(.easeOut(duration: 0.15)) { focusPoint = p }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            withAnimation(.easeIn(duration: 0.25)) { self?.focusPoint = nil }
        }
        engine.focus(at: engine.normalizedPoint(viewPoint: p, viewSize: size))
        if settings.tapEnabled { trigger(source: "tap") }
    }

    // MARK: - Camera chrome

    func flipCamera() {
        engine.switchCamera()
    }

    func selectZoom(_ i: Int) {
        guard zoomStops.indices.contains(i) else { return }
        zoomIndex = i
        engine.setZoom(zoomStops[i].factor)
        UISelectionFeedbackGenerator().selectionChanged()
    }

    func selectMode(_ i: Int) {
        guard modes.indices.contains(i) else { return }
        recording = false
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { modeIndex = i }
        UISelectionFeedbackGenerator().selectionChanged()
    }

    func openPhotos() {
        if let url = URL(string: "photos-redirect://") {
            UIApplication.shared.open(url)
        }
    }

    private func loadLatestLibraryPhoto() {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] status in
            guard status == .authorized || status == .limited else { return }
            let opts = PHFetchOptions()
            opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            opts.fetchLimit = 1
            guard let asset = PHAsset.fetchAssets(with: .image, options: opts).firstObject else { return }
            let ro = PHImageRequestOptions()
            ro.deliveryMode = .highQualityFormat
            ro.isNetworkAccessAllowed = true
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 200, height: 200),
                                                  contentMode: .aspectFill, options: ro) { img, _ in
                guard let img = img else { return }
                DispatchQueue.main.async {
                    if self?.lastPhoto == nil { self?.lastPhoto = img }
                }
            }
        }
    }

    // MARK: - Shutter

    func takePhoto() {
        if isVideoMode {
            withAnimation(.easeInOut(duration: 0.2)) { recording.toggle() }
            return
        }
        AudioServicesPlaySystemSound(1108)   // the standard camera shutter sound
        withAnimation(.linear(duration: 0.05)) { flash = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            withAnimation(.easeOut(duration: 0.2)) { self?.flash = false }
        }
        guard let img = engine.snapshot(crop: engine.normalizedRect(viewRect: photoRect, viewSize: viewSize)) else { return }
        withAnimation(.easeOut(duration: 0.25)) { lastPhoto = img }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: img)
            } completionHandler: { _, err in
                if let err = err { print("Save failed: \(err)") }
            }
        }
    }
}

/// Camera permission helper.
enum AVCaptureDeviceAuthorization {
    static func request(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            done(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in DispatchQueue.main.async { done(ok) } }
        default:
            done(false)
        }
    }
}
