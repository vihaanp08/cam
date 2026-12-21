import AVFoundation
import Speech

/// One bounded dictation session. All state transitions run on the main queue.
final class CardListener {
    private let microphone = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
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
        guard let recognizer, recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            finish("On-device US English speech is unavailable. Use the card picker.")
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement,
                                    options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
            try session.setActive(true)
            let input = microphone.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { finish("No microphone available."); return }
            let audio = SFSpeechAudioBufferRecognitionRequest()
            audio.requiresOnDeviceRecognition = true
            audio.contextualStrings = SpokenCard.phrases
            audio.shouldReportPartialResults = false
            request = audio
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                audio.append(buffer)
            }
            task = recognizer.recognitionTask(with: audio) { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self, !self.finished else { return }
                    if let result, result.isFinal, let card = SpokenCard(result.bestTranscription.formattedString),
                       !result.transcriptions.compactMap({ SpokenCard($0.formattedString) }).contains(where: { $0 != card }) {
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
