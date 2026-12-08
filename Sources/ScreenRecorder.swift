import AVFoundation
import ScreenCaptureKit

/// Records a display with ScreenCaptureKit while explicitly excluding one application's windows.
///
/// NSWindow.sharingType = .none asks *other* recorders to leave a window out, and how well that
/// is honoured varies by macOS release and by recorder. Excluding the app in the capture filter
/// is different: the recorder itself never asks for those windows, so it holds on every release.
/// Individual windows of the excluded app (the camera bubble) can be let back in.
///
/// The file is written by the system's recording output as a fragmented movie: it is playable up
/// to the last second or so at any moment, so a crash does not cost the take, and nothing here
/// limits duration or file size.
final class ScreenRecorder: NSObject, SCStreamDelegate, SCStreamOutput, SCRecordingOutputDelegate {
    private(set) var isRecording = false
    private(set) var isStarting = false
    private(set) var startedAt: Date?
    /// True once the microphone has actually delivered audio to the current (or last) recording.
    private(set) var hasMicrophoneAudio = false
    private var microphoneSeen = false          // touched only on sampleQueue while a stream runs
    /// Called on the main queue when a recording ends: saved file (if any) and an error message (if any).
    var onFinished: ((URL?, String?) -> Void)?

    private var stream: SCStream?
    private var recordingOutput: SCRecordingOutput?
    private var outputURL: URL?
    private var finishing = false
    private let sampleQueue = DispatchQueue(label: "scriptreader.recorder.samples")

    /// True from the moment a recording is requested until its file has been closed.
    var isBusy: Bool { isRecording || isStarting || stream != nil }

    static var defaultDirectory: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Movies")
        return movies.appendingPathComponent("Script Reader", isDirectory: true)
    }

    /// - Parameters:
    ///   - displayID: display to record (falls back to the first display).
    ///   - excludedProcess: the app whose windows must never appear in the recording.
    ///   - includedWindows: windows of that app which should appear after all (the camera bubble).
    ///   - microphoneID: capture device to use; nil means the system default input.
    ///   - showsCursor: whether the pointer appears in the recording (the `recordPointer` setting).
    ///   - completion: nil on success, otherwise why recording could not start.
    func start(displayID: CGDirectDisplayID?, excludedProcess: pid_t, includedWindows: [CGWindowID] = [],
               microphone: Bool, microphoneID: String? = nil, framesPerSecond: Int, showsCursor: Bool,
               outputURL: URL, completion: @escaping (String?) -> Void) {
        guard !isBusy else {
            completion("the previous recording is still being saved")
            return
        }
        isStarting = true
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, error in
            DispatchQueue.main.async {
                guard let self else { return }
                func fail(_ message: String) {
                    self.isStarting = false
                    self.cleanUp()
                    completion(message)
                }
                guard let content else {
                    fail(error?.localizedDescription ?? "screen content is unavailable")
                    return
                }
                guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                    fail("no display to record")
                    return
                }
                // Refuse to record at all rather than risk recording the reader.
                let excluded = content.applications.filter { $0.processID == excludedProcess }
                guard !excluded.isEmpty else {
                    fail("could not identify the reader window to exclude, so nothing was recorded")
                    return
                }
                let kept = content.windows.filter { includedWindows.contains($0.windowID) }
                guard kept.count == includedWindows.count else {
                    fail("the camera bubble isn\u{2019}t on screen, so nothing was recorded")
                    return
                }
                do {
                    try self.begin(display: display, excluding: excluded, keeping: kept, microphone: microphone,
                                   microphoneID: microphoneID, framesPerSecond: framesPerSecond, showsCursor: showsCursor,
                                   url: outputURL, completion: completion)
                } catch {
                    fail(error.localizedDescription)
                }
            }
        }
    }

    private func begin(display: SCDisplay, excluding: [SCRunningApplication], keeping: [SCWindow], microphone: Bool,
                       microphoneID: String?, framesPerSecond: Int, showsCursor: Bool, url: URL,
                       completion: @escaping (String?) -> Void) throws {
        let filter = SCContentFilter(display: display, excludingApplications: excluding, exceptingWindows: keeping)

        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.width = Int(filter.contentRect.width * scale) & ~1
        configuration.height = Int(filter.contentRect.height * scale) & ~1
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, framesPerSecond)))
        configuration.showsCursor = showsCursor
        Log.write("screen capture showsCursor=\(showsCursor)")
        configuration.queueDepth = 6
        configuration.capturesAudio = false
        configuration.captureMicrophone = microphone
        if microphone, let microphoneID { configuration.microphoneCaptureDeviceID = microphoneID }

        let recording = SCRecordingOutputConfiguration()
        let wantsMOV = url.pathExtension.lowercased() == "mov"
        if !wantsMOV, recording.availableOutputFileTypes.contains(.mp4) {
            recording.outputFileType = .mp4
        } else {
            recording.outputFileType = .mov
        }
        if recording.availableVideoCodecTypes.contains(.hevc) { recording.videoCodecType = .hevc }
        recording.outputURL = url

        let output = SCRecordingOutput(configuration: recording, delegate: self)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        if microphone { try? stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: sampleQueue) }
        try stream.addRecordingOutput(output)

        self.stream = stream
        self.recordingOutput = output
        self.outputURL = url
        self.finishing = false
        self.hasMicrophoneAudio = false
        self.microphoneSeen = false

        stream.startCapture { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isStarting = false
                if let error {
                    self.cleanUp()
                    completion(error.localizedDescription)
                } else if self.stream !== stream || self.finishing {
                    // The recording output failed while capture was starting; there is nothing to stop later.
                    stream.stopCapture { _ in }
                    completion("the recording stopped as it started")
                } else {
                    self.isRecording = true
                    self.startedAt = Date()
                    completion(nil)
                }
            }
        }
    }

    func stop() {
        guard isRecording, let stream else {
            // Never leave the caller waiting for a file that is not being written.
            if !isStarting { finish(error: nil, force: true) }
            return
        }
        isRecording = false
        let url = outputURL
        stream.stopCapture { [weak self] error in
            DispatchQueue.main.async {
                self?.awaitFile(url, error: error?.localizedDescription, lastSize: -1, quiet: 0, waited: 0)
            }
        }
    }

    /// The recording output reports when the file has been closed. If that report never arrives,
    /// call the recording done once the file has stopped growing, however large it is.
    private func awaitFile(_ url: URL?, error: String?, lastSize: Int64, quiet: Int, waited: Int) {
        guard !finishing, let url, url == outputURL else { return }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        let nowQuiet = size == lastSize ? quiet + 1 : 0
        if nowQuiet >= 10 || waited >= 300 {
            finish(error: error)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.awaitFile(url, error: error, lastSize: size, quiet: nowQuiet, waited: waited + 1)
        }
    }

    private func finish(error: String?, force: Bool = false) {
        guard !finishing || force else { return }
        finishing = true
        let url = outputURL
        cleanUp()
        let saved = url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        onFinished?(saved, error)
    }

    private func cleanUp() {
        stream = nil
        recordingOutput = nil
        outputURL = nil
        isRecording = false
        startedAt = nil
    }

    // MARK: SCStreamOutput (the recording output writes the file; this only notes that the mic is alive)

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .microphone, !microphoneSeen, CMSampleBufferGetNumSamples(sampleBuffer) > 0 else { return }
        microphoneSeen = true
        DispatchQueue.main.async { [weak self] in self?.hasMicrophoneAudio = true }
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.stream === stream else { return }
            let wasRecording = self.isRecording
            self.isRecording = false
            // Stopped from outside: the menu bar's screen-recording control, a display change, sleep.
            let code = (error as NSError).code
            let byUser = (error as NSError).domain == SCStreamErrorDomain && code == SCStreamError.Code.userStopped.rawValue
            let message = !wasRecording ? nil : (byUser ? "stopped from the menu bar" : error.localizedDescription)
            // The recording output normally reports the file closed; otherwise wait for it to settle.
            let url = self.outputURL
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.stream === stream else { return }
                self.awaitFile(url, error: message, lastSize: -1, quiet: 0, waited: 0)
            }
        }
    }

    // MARK: SCRecordingOutputDelegate

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.recordingOutput === recordingOutput else { return }
            self.finish(error: nil)
        }
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.recordingOutput === recordingOutput else { return }
            self.isRecording = false
            self.finish(error: error.localizedDescription)
        }
    }
}
