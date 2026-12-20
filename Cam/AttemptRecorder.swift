import AVFoundation

enum BuildInfo {
    static let revision: String = {
        guard let url = Bundle.main.url(forResource: "CamRevision", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "local" }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }()
}

/// One user-initiated recording, owned by the camera's serial video queue.
/// Raw here means camera input before any graphics. H.264 is lossy. No microphone input.
final class AttemptRecorder {
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adapter: AVAssetWriterInputPixelBufferAdaptor?
    private var start = 0.0
    private var rows = Data()
    private var written = 0
    private var dropped = 0
    private let complete: (String) -> Void

    init(complete: @escaping (String) -> Void) { self.complete = complete }

    private func open(_ buffer: CVPixelBuffer, time: Double) throws {
        let fm = FileManager.default
        let folder = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Attempts", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("attempt-\(UUID().uuidString).mov")
        let movie = try AVAssetWriter(outputURL: url, fileType: .mov)
        let track = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: CVPixelBufferGetWidth(buffer),
            AVVideoHeightKey: CVPixelBufferGetHeight(buffer)
        ])
        track.expectsMediaDataInRealTime = true
        guard movie.canAdd(track) else { throw CocoaError(.fileWriteUnknown) }
        movie.add(track)
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: track, sourcePixelBufferAttributes: nil)
        guard movie.startWriting() else { throw movie.error ?? CocoaError(.fileWriteUnknown) }
        movie.startSession(atSourceTime: .zero)
        start = time
        writer = movie
        input = track
        adapter = pixels
    }

    func append(_ buffer: CVPixelBuffer, time: Double, status: FramePipeline.Status,
                output: FramePipeline.Output, preview: String, armed: Bool, trigger: String,
                snapCount: Int, focal: Double) throws {
        if writer == nil { try open(buffer, time: time) }
        let pts = CMTime(seconds: time - start, preferredTimescale: 60000)
        let ready = input?.isReadyForMoreMediaData == true
        if ready {
            guard adapter?.append(buffer, withPresentationTime: pts) == true else {
                throw writer?.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        let row: [String: Any] = [
            "build": BuildInfo.revision, "seconds": pts.seconds, "videoIndex": ready ? written : -1,
            "tracking": status.tracking, "detector": status.source, "reason": status.reason,
            "paper": status.cardness, "details": status.debug, "focal": focal,
            "armed": armed, "latestTrigger": trigger, "snapDetections": snapCount,
            "preview": preview, "outputSeconds": output.time - start, "outputReason": output.status.reason
        ]
        rows.append(try JSONSerialization.data(withJSONObject: row))
        rows.append(10)
        if ready { written += 1 } else { dropped += 1 }
    }

    func finish(error: Error? = nil) {
        guard let movie = writer, written > 0, error == nil else {
            writer?.cancelWriting()
            complete(error?.localizedDescription ?? "No frames recorded.")
            return
        }
        input?.markAsFinished()
        movie.finishWriting { [self] in
            guard movie.status == .completed else {
                complete(movie.error?.localizedDescription ?? "Could not save video.")
                return
            }
            do {
                try rows.write(to: movie.outputURL.deletingPathExtension().appendingPathExtension("jsonl"), options: .atomic)
                complete("Saved in Files → Camera → Attempts. \(written) frames, \(dropped) skipped.")
            } catch {
                complete("Movie saved, tracking log failed. " + error.localizedDescription)
            }
        }
    }
}
