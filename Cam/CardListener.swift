import AVFoundation
import Speech

/// One bounded dictation session. All state transitions run on the main queue.
final class CardListener {
    private let microphone = AVAudioEngine()
    private static let sharedRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let repeatRequired: Bool
    private var consensus = CardConsensus()
    private(set) var repeated = false
    private(set) var closing = false
    private(set) var recordingStarted = false
    var prepare: ((SpokenCard) -> Void)?

    init(repeatRequired: Bool) { self.repeatRequired = repeatRequired }

    func release() {
        guard !finished, !closing else { return }
        guard request != nil else { cancel(); return }
        endAudio()
    }

    private var interruption: NSObjectProtocol?
    private var task: SFSpeechRecognitionTask?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var finished = false
    var ready: (() -> Void)?
    var completion: ((SpokenCard?, String) -> Void)?

    func start() {
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self, !self.finished else { return }
                guard status == .authorized else { self.finish("Allow Speech Recognition in Settings."); return }
                AVAudioApplication.requestRecordPermission { [weak self] granted in
                    DispatchQueue.main.async {
                        guard let self, !self.finished else { return }
                        if granted { self.listen() } else { self.finish("Allow microphone access in Settings.") }
                    }
                }
            }
        }
    }

    private func listen() {
        guard let recognizer = Self.sharedRecognizer, recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            finish("On-device US English speech is unavailable. Use the card picker.")
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement,
                                    options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try session.setActive(true)
            let input = microphone.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { finish("No microphone available."); return }
            let audio = SFSpeechAudioBufferRecognitionRequest()
            audio.requiresOnDeviceRecognition = true
            audio.contextualStrings = SpokenCard.phrases
            audio.shouldReportPartialResults = true
            request = audio
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                audio.append(buffer)
            }
            task = recognizer.recognitionTask(with: audio) { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self, !self.finished else { return }
                    // Prepare artwork speculatively. Only a settled final result may change the card.
                    if error == nil, let result, !result.isFinal {
                        if let card = self.consensus.observe(result.bestTranscription.formattedString) {
                            self.prepare?(card)
                        }
                        return
                    }
                    if error == nil, let result, result.isFinal,
                       self.consensus.observe(result.bestTranscription.formattedString) != nil,
                       let card = SpokenCard.resolve(result.bestTranscription.formattedString,
                           alternatives: result.transcriptions.map { $0.formattedString }) {
                        self.repeated = SpokenCard.parse(result.bestTranscription.formattedString, repeatRequired: true) != nil
                        self.finish("Selected", card)
                    } else if error != nil || result?.isFinal == true {
                        self.finish("No clear card heard. Try again.")
                    }
                }
            }
            interruption = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.finish("Audio interrupted. Repeat the card.") }
            try microphone.start()
            recordingStarted = true
            ready?()
            DispatchQueue.main.asyncAfter(deadline: .now() + (repeatRequired ? 6 : 4)) { [weak self] in self?.endAudio() }

        } catch { finish("Microphone unavailable. Try again.") }
    }

    private func endAudio() {
        guard let request else { return }
        closing = true
        microphone.stop()
        microphone.inputNode.removeTap(onBus: 0)
        request.endAudio()
        if !finished {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.finish("No final result. Retry or use a swipe.")
            }
        }
        self.request = nil
    }

    func cancel() { finish("Cancelled.") }

    private func finish(_ message: String, _ card: SpokenCard? = nil) {
        guard !finished else { return }
        finished = true
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
        endAudio()
        task?.cancel()
        task = nil
        completion?(card, message)
    }
}
