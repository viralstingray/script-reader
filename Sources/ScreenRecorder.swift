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
///
/// Pausing really stops the capture and closes the file, so nothing at all is recorded while paused.
/// Carrying on starts a new capture into the next part ("<take> part 2.mp4"), and when the recording
/// ends the parts are joined, without re-encoding, into the one file the take is named after. A
/// recording that is never paused is written exactly as it always was: one capture, one file, no join.
final class ScreenRecorder: NSObject, SCStreamDelegate, SCStreamOutput, SCRecordingOutputDelegate {
    private(set) var isRecording = false
    private(set) var isStarting = false
    /// True between a pause and the resume after it: no capture is running and every part is closed.
    private(set) var isPaused = false
    private(set) var startedAt: Date?
    /// True once the microphone has actually delivered audio to the current (or last) recording.
    private(set) var hasMicrophoneAudio = false
    private var microphoneSeen = false          // touched only on sampleQueue while a stream runs
    /// Called on the main queue when a recording ends: saved file (if any) and an error message (if any).
    var onFinished: ((URL?, String?) -> Void)?
    /// Called on the main queue when a stop has captured its last frame (the file may still be closing).
    var onCaptureStopped: (() -> Void)?
    /// Called on the main queue when the parts of a paused recording start being joined.
    var onJoining: (() -> Void)?

    private var stream: SCStream?
    private var recordingOutput: SCRecordingOutput?
    private var outputURL: URL?                 // the file the running capture is writing
    private var finishing = false
    private let sampleQueue = DispatchQueue(label: "scriptreader.recorder.samples")

    /// What `start` was asked for, kept so that carrying on after a pause captures the same thing.
    private struct Request {
        var displayID: CGDirectDisplayID?
        var excludedProcess: pid_t
        var includedWindows: [CGWindowID]
        var microphone: Bool
        var microphoneID: String?
        var framesPerSecond: Int
        var showsCursor: Bool
    }
    private var request: Request?
    private var takeURL: URL?                   // the name the finished recording will have (and its first part has)
    private var parts: [URL] = []               // the closed parts of this recording, in order
    private var pauseCompletion: ((String?) -> Void)?
    private var joining = false

    /// True from the moment a recording is requested until its file has been closed.
    var isBusy: Bool { isRecording || isStarting || stream != nil || isPaused || joining }

    /// Everything this recording has put on disk so far, all parts together.
    var bytesOnDisk: Int64 {
        (parts + [outputURL].compactMap { $0 }).reduce(0) { total, url in
            total + ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0)
        }
    }

    /// "<take> part 2.mp4", beside the take.
    static func partURL(_ take: URL, _ number: Int) -> URL {
        let name = take.deletingPathExtension().lastPathComponent + " part \(number)"
        return take.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension(take.pathExtension)
    }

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
        request = Request(displayID: displayID, excludedProcess: excludedProcess, includedWindows: includedWindows,
                          microphone: microphone, microphoneID: microphoneID, framesPerSecond: framesPerSecond,
                          showsCursor: showsCursor)
        takeURL = outputURL
        parts = []
        hasMicrophoneAudio = false
        microphoneSeen = false
        capture(to: outputURL, resuming: false, completion: completion)
    }

    /// Starts one capture into `url`: the whole recording, or the next part of a paused one.
    private func capture(to url: URL, resuming: Bool, completion: @escaping (String?) -> Void) {
        guard let request else {
            isStarting = false
            completion("nothing to record")
            return
        }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, error in
            DispatchQueue.main.async {
                guard let self else { return }
                func fail(_ message: String) {
                    self.isStarting = false
                    // A part that will not start leaves the recording paused, with everything so far safe.
                    if resuming { self.dropStream() } else { self.cleanUp() }
                    completion(message)
                }
                guard let content else {
                    fail(error?.localizedDescription ?? "screen content is unavailable")
                    return
                }
                guard let display = content.displays.first(where: { $0.displayID == request.displayID }) ?? content.displays.first else {
                    fail("no display to record")
                    return
                }
                // Refuse to record at all rather than risk recording the reader.
                let excluded = content.applications.filter { $0.processID == request.excludedProcess }
                guard !excluded.isEmpty else {
                    fail("could not identify the reader window to exclude, so nothing was recorded")
                    return
                }
                let kept = content.windows.filter { request.includedWindows.contains($0.windowID) }
                guard kept.count == request.includedWindows.count else {
                    fail("the camera picture\u{2019}s window could not be found, so nothing was recorded")
                    return
                }
                do {
                    try self.begin(display: display, excluding: excluded, keeping: kept, request: request,
                                   url: url, resuming: resuming, completion: completion)
                } catch {
                    fail(error.localizedDescription)
                }
            }
        }
    }

    private func begin(display: SCDisplay, excluding: [SCRunningApplication], keeping: [SCWindow], request: Request,
                       url: URL, resuming: Bool, completion: @escaping (String?) -> Void) throws {
        let microphone = request.microphone
        let microphoneID = request.microphoneID
        let framesPerSecond = request.framesPerSecond
        let showsCursor = request.showsCursor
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

        stream.startCapture { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isStarting = false
                if let error {
                    if resuming { self.dropStream() } else { self.cleanUp() }
                    completion(error.localizedDescription)
                } else if self.stream !== stream || self.finishing {
                    // The recording output failed while capture was starting; there is nothing to stop later.
                    stream.stopCapture { _ in }
                    completion("the recording stopped as it started")
                } else {
                    self.isRecording = true
                    self.isPaused = false
                    if self.startedAt == nil { self.startedAt = Date() }
                    completion(nil)
                }
            }
        }
    }

    func stop() {
        if isPaused, stream == nil, !isStarting {
            // Paused: every part is already closed, so there is nothing to wait for.
            onCaptureStopped?()
            end(error: nil)
            return
        }
        // The recording has ended already and its parts are being joined, or a pause is closing the
        // file: `onFinished` is on its way, and a second ending would report a recording with no file.
        if joining || pauseCompletion != nil { return }
        guard isRecording, let stream else {
            // Never leave the caller waiting for a file that is not being written.
            if !isStarting { finish(error: nil, force: true) }
            return
        }
        isRecording = false
        let url = outputURL
        stream.stopCapture { [weak self] error in
            DispatchQueue.main.async {
                self?.onCaptureStopped?()
                self?.awaitFile(url, error: error?.localizedDescription, lastSize: -1, quiet: 0, waited: 0)
            }
        }
    }

    // MARK: Pause

    /// Stops the capture and closes the file being written. `completion` (main queue) hears nil once
    /// nothing is being recorded any more, otherwise why not; if the recording ended instead, the usual
    /// `onFinished` follows.
    func pause(_ completion: @escaping (String?) -> Void) {
        guard isRecording, !isPaused, pauseCompletion == nil, let stream else {
            completion("nothing is being recorded")
            return
        }
        pauseCompletion = completion
        isRecording = false
        let url = outputURL
        stream.stopCapture { [weak self] error in
            DispatchQueue.main.async {
                self?.awaitFile(url, error: error?.localizedDescription, lastSize: -1, quiet: 0, waited: 0)
            }
        }
    }

    /// Starts capturing again, into the next part. On failure the recording stays paused and what
    /// has been recorded so far is untouched.
    func resume(_ completion: @escaping (String?) -> Void) {
        guard isPaused, !isStarting, stream == nil, let takeURL else {
            completion("the recording is not paused")
            return
        }
        isStarting = true
        let url = Self.partURL(takeURL, parts.count + 1)
        try? FileManager.default.removeItem(at: url)
        capture(to: url, resuming: true, completion: completion)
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

    /// The file the capture was writing is closed (or never will be): a pause is complete, or the
    /// recording is over.
    private func finish(error: String?, force: Bool = false) {
        guard !finishing || force else { return }
        finishing = true
        let saved = outputURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        dropStream()
        if let saved { parts.append(saved) }

        if let paused = pauseCompletion {
            pauseCompletion = nil
            if error == nil, saved != nil {
                isPaused = true
                paused(nil)
                return
            }
            // It ended instead of pausing. The ending comes first, so that whoever asked for the
            // pause finds the recording already over (or being joined) and does not end it again.
            end(error: error)
            paused(error ?? "the recording stopped")
            return
        }
        end(error: error)
    }

    /// The recording is over. One part is the finished file as it stands; several are joined first.
    private func end(error: String?) {
        // An empty part (a capture that stopped as it started) would make the whole join fail.
        let sized = parts.filter { ((try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int64) ?? 0) > 0 }
        let files = parts.count > 1 ? sized : parts
        if parts.count > 1 { for empty in parts where !sized.contains(empty) { try? FileManager.default.removeItem(at: empty) } }
        let destination = takeURL
        cleanUp()
        guard files.count > 1, let destination else {
            onFinished?(files.first, error)
            return
        }
        joining = true
        onJoining?()
        Log.write("joining \(files.count) parts into \(destination.lastPathComponent)")
        TakeJoiner.join(files, into: destination) { [weak self] problem in
            guard let self else { return }
            self.joining = false
            if let problem {
                Log.write("join failed: \(problem)")
                self.onFinished?(TakeJoiner.firstExisting(files), [error, TakeJoiner.explain(problem, files)].compactMap { $0 }.joined(separator: "; "))
            } else {
                Log.write("joined")
                self.onFinished?(destination, error)
            }
        }
    }

    /// Forgets the capture that was running; the recording as a whole (its parts, its name) is kept.
    private func dropStream() {
        stream = nil
        recordingOutput = nil
        outputURL = nil
        isRecording = false
    }

    private func cleanUp() {
        dropStream()
        startedAt = nil
        request = nil
        takeURL = nil
        parts = []
        isPaused = false
        pauseCompletion = nil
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

// MARK: - Joining the parts of a paused recording

/// Puts recordings made one after another with the same settings end to end in one file, copying
/// the compressed video and audio as they are (no re-encoding, so it takes seconds and loses nothing).
enum TakeJoiner {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// What to tell the reader when a join failed: where the recording is now.
    static func explain(_ problem: String, _ parts: [URL]) -> String {
        let left = parts.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !left.isEmpty else { return problem }
        return "the parts could not be joined (\(problem)) and are saved separately: " + left.map { $0.lastPathComponent }.joined(separator: ", ")
    }

    static func firstExisting(_ parts: [URL]) -> URL? {
        parts.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// `destination` may be one of the parts (it is: the first). On success only `destination` is
    /// left; on failure every part is exactly where it was. `completion` is called on the main queue.
    static func join(_ parts: [URL], into destination: URL, completion: @escaping (String?) -> Void) {
        Task.detached(priority: .userInitiated) {
            var problem: String?
            do {
                try await run(parts, destination)
            } catch {
                problem = error.localizedDescription
            }
            let message = problem
            DispatchQueue.main.async { completion(message) }
        }
    }

    private static func run(_ parts: [URL], _ destination: URL) async throws {
        let composition = AVMutableComposition()
        var tracks: [AVMediaType: AVMutableCompositionTrack] = [:]
        var cursor = CMTime.zero
        for part in parts {
            let asset = AVURLAsset(url: part, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let duration = try await asset.load(.duration)
            guard duration.isNumeric, duration > .zero else { throw Failure(message: "\(part.lastPathComponent) is empty") }
            for type in [AVMediaType.video, .audio] {
                guard let source = try await asset.loadTracks(withMediaType: type).first else { continue }
                let range = try await source.load(.timeRange)
                guard range.duration.isNumeric, range.duration > .zero else { continue }
                let track: AVMutableCompositionTrack
                if let existing = tracks[type] {
                    track = existing
                } else {
                    guard let made = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                        throw Failure(message: "could not add a \(type.rawValue) track")
                    }
                    tracks[type] = made
                    track = made
                }
                // Each track keeps its own offset inside its part, so picture and sound stay together.
                try track.insertTimeRange(range, of: source, at: cursor + range.start)
            }
            cursor = cursor + duration
        }
        guard tracks[.video] != nil else { throw Failure(message: "the parts have no video") }

        let type: AVFileType = destination.pathExtension.lowercased() == "mov" ? .mov : .mp4
        let joined = destination.deletingPathExtension().appendingPathExtension("joining").appendingPathExtension(destination.pathExtension)
        try? FileManager.default.removeItem(at: joined)
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw Failure(message: "no exporter for these files")
        }
        do {
            try await export.export(to: joined, as: type)
            // Nothing is thrown away until the joined file has been read back and is the right length.
            let check = AVURLAsset(url: joined, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let length = try await check.load(.duration).seconds
            let expected = cursor.seconds
            guard try await !check.loadTracks(withMediaType: .video).isEmpty, length.isFinite,
                  abs(length - expected) <= 0.5 + 0.25 * Double(parts.count) else {
                throw Failure(message: "the joined file is \(String(format: "%.1f", length)) s long, not \(String(format: "%.1f", expected)) s")
            }
        } catch {
            try? FileManager.default.removeItem(at: joined)
            throw error
        }
        // The joined file has been checked, so the parts can go; then it takes the take's name. No part is
        // ever compared with `destination` by path: the same file can be named in two ways (/tmp and
        // /private/tmp), and a part mistaken for "another file" would be the joined file itself.
        for part in parts { try? FileManager.default.removeItem(at: part) }
        do {
            try FileManager.default.moveItem(at: joined, to: destination)
        } catch {
            throw Failure(message: "the joined recording is complete but is still named \(joined.lastPathComponent): \(error.localizedDescription)")
        }
    }
}
