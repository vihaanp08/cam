import AVFoundation
import Speech

/// One bounded dictation session. All state transitions run on the main queue.
final class CardListener {
    private let microphone = AVAudioEngine()
    private static let sharedRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let cue: Bool
    private var closing = false
    var prepare: ((SpokenCard) -> Void)?

    init(cue: Bool) { self.cue = cue }

    func release() {
        guard !finished, !closing else { return }
        guard request != nil else { cancel(); return }
        endAudio()
    }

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
            audio.contextualStrings = cue ? SpokenCard.phrases.map { "show " + $0 } : SpokenCard.phrases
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
                        if let card = SpokenCard.parse(result.bestTranscription.formattedString, cue: self.cue) {
                            self.prepare?(card)
                        }
                        return
                    }
                    if error == nil, let result, result.isFinal,
                       let card = SpokenCard.resolve(result.bestTranscription.formattedString,
                           alternatives: result.transcriptions.map { $0.formattedString }, cue: self.cue) {
                        self.finish("Selected", card)
                    } else if error != nil || result?.isFinal == true {
                        self.finish("No clear card heard. Try again.")
                    }
                }
            }
            try microphone.start()
            ready?()
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.endAudio() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self] in self?.finish("Timed out. Try again.") }
        } catch { finish("Microphone unavailable. Try again.") }
    }

    private func endAudio() {
        guard let request else { return }
        closing = true
        microphone.stop()
        microphone.inputNode.removeTap(onBus: 0)
        request.endAudio()
        self.request = nil
    }

    func cancel() { finish("Cancelled.") }

    private func finish(_ message: String, _ card: SpokenCard? = nil) {
        guard !finished else { return }
        finished = true
        endAudio()
        task?.cancel()
        task = nil
        completion?(card, message)
    }
}
