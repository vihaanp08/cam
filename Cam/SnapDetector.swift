import AVFoundation
import QuartzCore

/// Listens to the microphone for a finger snap: a very short, sharp, high-frequency burst
/// that jumps far above the recent background level. Talking and music build up gradually
/// and are mostly low-frequency, so they don't trip it.
///
/// The audio is read straight from the microphone a few milliseconds at a time (a sink node on the
/// input). A tap on the input hands the audio over in chunks of up to a tenth of a second, and the
/// reveal waited for the next chunk; if the sink delivers nothing, the tap is used instead.
final class SnapDetector {
    /// Called on the audio thread the moment a snap is confirmed. Keep it short.
    var onSnapNow: (() -> Void)?
    var onLevel: ((Float) -> Void)?          // 0...1 meter for the debug view
    var sensitivity: Double = 0.55           // 0 = needs a loud snap, 1 = very touchy

    private let engine = AVAudioEngine()
    private var sink: AVAudioSinkNode?
    private var usingTap = false
    private var running = false
    private var observers: [NSObjectProtocol] = []
    /// Set from the audio thread when audio arrives (read by the start-up check on the main thread).
    private var heardAudio = false

    private var requested = false
    private var classifier = SnapClassifier()

    func start() {
        requested = true
        guard !running else { return }
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            guard granted else { return }
            DispatchQueue.main.async { self?.startEngine() }
        }
    }

    func stop() {
        requested = false
        stopEngine()
    }

    private func stopEngine() {
        guard running else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        if let s = sink {
            engine.disconnectNodeInput(s)
            engine.detach(s)
            sink = nil
        }
        running = false
    }

    private func startEngine() {
        guard requested, !running else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .measurement,
                                    options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
            try session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
        } catch {
            print("Audio session error: \(error)")
        }

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }
        let sampleRate = format.sampleRate
        // First-order high-pass around 2.5 kHz: snaps live up there, voices mostly don't.
        let rc = 1 / (2 * Float.pi * 2500)
        let dt = 1 / Float(sampleRate)
        let a = rc / (rc + dt)

        input.removeTap(onBus: 0)
        if let old = sink {
            engine.disconnectNodeInput(old)
            engine.detach(old)
            sink = nil
        }
        classifier = SnapClassifier()
        heardAudio = false
        if usingTap || format.commonFormat != .pcmFormatFloat32 {
            usingTap = true
            input.installTap(onBus: 0, bufferSize: 256, format: format) { [weak self] buf, _ in
                guard let ch = buf.floatChannelData?[0], buf.frameLength > 0 else { return }
                self?.process(ch, count: Int(buf.frameLength), step: format.isInterleaved ? Int(format.channelCount) : 1,
                              seconds: Double(buf.frameLength) / sampleRate, alpha: a)
            }
        } else {
            let node = AVAudioSinkNode { [weak self] _, frameCount, list -> OSStatus in
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
                guard frameCount > 0, let first = buffers.first, let raw = first.mData else { return noErr }
                // (non-interleaved: one channel per buffer; interleaved: take every n-th sample)
                let step = Int(max(1, first.mNumberChannels))
                self?.process(raw.assumingMemoryBound(to: Float.self), count: Int(frameCount), step: step,
                              seconds: Double(frameCount) / sampleRate, alpha: a)
                return noErr
            }
            engine.attach(node)
            engine.connect(input, to: node, format: format)
            sink = node
        }
        do {
            try engine.start()
            running = true
        } catch {
            print("Audio engine error: \(error)")
            // (the sink would not start: fall back to the tap)
            if !usingTap {
                usingTap = true
                if let s = sink { engine.disconnectNodeInput(s); engine.detach(s); sink = nil }
                startEngine()
            }
            return
        }
        // If the sink hears nothing in the first second, listen with the tap instead.
        if !usingTap {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self = self, self.running, !self.usingTap, !self.heardAudio else { return }
                self.usingTap = true
                self.restart()
            }
        }

        if observers.isEmpty {
            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                self?.restart()
            })
            observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                if type == .ended { self?.restart() }
            })
        }
    }

    private func restart() {
        guard requested else { return }
        stopEngine()
        startEngine()
    }

    private func process(_ ch: UnsafePointer<Float>, count n: Int, step: Int, seconds duration: Double, alpha a: Float) {
        guard n > 0, duration > 0 else { return }
        heardAudio = true
        // Tap fallback may deliver 100 ms together. Keep onset and tail separate.
        let chunks = max(1, Int((duration / 0.005).rounded()))
        let now = CACurrentMediaTime()
        for k in 0..<chunks {
            let start = n * k / chunks, end = n * (k + 1) / chunks
            let seconds = duration * Double(end - start) / Double(n)
            let t = now - duration * Double(n - end) / Double(n)
            let confirmed = classifier.process(ch.advanced(by: start * step), count: end - start, step: step,
                                               seconds: seconds, alpha: a, sensitivity: sensitivity, now: t)
            onLevel?(classifier.level)
            if confirmed { onSnapNow?() }
        }
    }
}
