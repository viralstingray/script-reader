import AVFoundation

struct CaptureDeviceInfo: Equatable {
    let id: String
    let name: String
}

/// Owns the camera capture session: the live picture for the Studio and the camera bubble, and
/// camera-only recordings (camera + microphone straight into a QuickTime movie).
///
/// Recordings are written as fragmented movies, so the file on disk is playable up to the last
/// couple of seconds at every moment. A crash, a forced quit or a power cut in hour three costs
/// those seconds, not the take. Nothing here limits duration or file size.
///
/// Pausing closes the file being written, and carrying on starts the next part beside it; the parts
/// are joined into one movie when the recording ends (as in ScreenRecorder). The movie output has a
/// pause of its own, but that leaves the last moments of the pause in the file, hidden behind an edit,
/// and a picture that some players cannot decode at the join.
final class CameraRecorder: NSObject, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()

    /// True from the start of a recording to its end, paused or not.
    private(set) var isRecording = false
    private(set) var isStarting = false
    /// True between a pause and the resume after it: no file is open.
    private(set) var isPaused = false
    private(set) var startedAt: Date?
    private(set) var hasCamera = false
    private(set) var hasMicrophone = false
    /// True once the microphone has produced a signal above the noise floor in the current recording.
    private(set) var hasMicrophoneAudio = false

    /// Called on the main queue when a recording ends: saved file (if any) and a message (if any).
    var onFinished: ((URL?, String?) -> Void)?
    /// Called on the main queue when the session fails while running (camera unplugged, in use elsewhere).
    var onProblem: ((String) -> Void)?
    /// Called on the main queue when the parts of a paused recording start being joined.
    var onJoining: (() -> Void)?

    private let queue = DispatchQueue(label: "scriptreader.camera")
    private let movieOutput = AVCaptureMovieFileOutput()
    private var videoInput: AVCaptureDeviceInput?       // touched only on `queue`
    private var audioInput: AVCaptureDeviceInput?       // touched only on `queue`
    private var startCompletion: ((String?) -> Void)?   // main queue
    private var startToken = 0                          // main queue
    // A paused recording, main queue only: the name the finished movie will have (its first part has
    // it already), the parts closed so far, and whoever is waiting for a pause or a resume to happen.
    private var takeURL: URL?
    private var parts: [URL] = []
    private var pauseCompletion: ((String?) -> Void)?
    private var resumeCompletion: ((String?) -> Void)?
    private var resumeToken = 0
    private var joining = false

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(runtimeError(_:)),
                                               name: AVCaptureSession.runtimeErrorNotification, object: session)
    }

    // MARK: Devices

    static func cameras() -> [CaptureDeviceInfo] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                         mediaType: .video, position: .unspecified)
            .devices.map { CaptureDeviceInfo(id: $0.uniqueID, name: $0.localizedName) }
    }

    static func microphones() -> [CaptureDeviceInfo] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
            .devices.map { CaptureDeviceInfo(id: $0.uniqueID, name: $0.localizedName) }
    }

    private static func camera(_ id: String?) -> AVCaptureDevice? {
        if let id, let device = AVCaptureDevice(uniqueID: id), device.hasMediaType(.video) { return device }
        return AVCaptureDevice.userPreferredCamera ?? AVCaptureDevice.default(for: .video)
    }

    private static func microphone(_ id: String?) -> AVCaptureDevice? {
        if let id, let device = AVCaptureDevice(uniqueID: id), device.hasMediaType(.audio) { return device }
        return AVCaptureDevice.default(for: .audio)
    }

    // MARK: Session

    /// Chooses what feeds the session. A nil id means the system's preferred device; `microphone: false`
    /// leaves audio out (the screen recorder brings its own). Ignored while a recording is running.
    func configure(cameraID: String?, microphone: Bool, microphoneID: String?, completion: @escaping (String?) -> Void) {
        guard !isRecording, !isStarting else {
            completion(nil)
            return
        }
        queue.async { [self] in
            var problem: String?
            session.beginConfiguration()

            let camera = Self.camera(cameraID)
            if videoInput?.device.uniqueID != camera?.uniqueID || videoInput == nil {
                if let videoInput { session.removeInput(videoInput) }
                videoInput = nil
                if let camera {
                    do {
                        let input = try AVCaptureDeviceInput(device: camera)
                        if session.canAddInput(input) {
                            session.addInput(input)
                            videoInput = input
                        } else {
                            problem = "\(camera.localizedName) can\u{2019}t be used right now"
                        }
                    } catch {
                        problem = error.localizedDescription
                    }
                } else {
                    problem = "No camera was found"
                }
            }

            let mic = microphone ? Self.microphone(microphoneID) : nil
            if audioInput?.device.uniqueID != mic?.uniqueID {
                if let audioInput { session.removeInput(audioInput) }
                audioInput = nil
                if let mic, let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
                    session.addInput(input)
                    audioInput = input
                }
            }

            if !session.outputs.contains(movieOutput), session.canAddOutput(movieOutput) {
                session.addOutput(movieOutput)
            }
            for preset in [AVCaptureSession.Preset.hd1920x1080, .hd1280x720, .high] where session.canSetSessionPreset(preset) {
                session.sessionPreset = preset
                break
            }
            session.commitConfiguration()

            let cameraReady = videoInput != nil
            let microphoneReady = audioInput != nil
            DispatchQueue.main.async {
                self.hasCamera = cameraReady
                self.hasMicrophone = microphoneReady
                completion(problem)
            }
        }
    }

    /// Starts or stops the camera. Stopping is ignored while a recording is being written.
    func setRunning(_ run: Bool) {
        queue.async { [self] in
            if run {
                if !session.isRunning { session.startRunning() }
            } else if session.isRunning, !movieOutput.isRecording {
                session.stopRunning()
            }
        }
    }

    @objc private func runtimeError(_ note: Notification) {
        let message = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "The camera stopped"
        DispatchQueue.main.async { [weak self] in self?.onProblem?(message) }
    }

    // MARK: Recording

    func startRecording(to url: URL, completion: @escaping (String?) -> Void) {
        guard !isRecording, !isStarting, !joining else { return }
        isStarting = true
        hasMicrophoneAudio = false
        startCompletion = completion
        startToken += 1
        let token = startToken
        takeURL = url
        parts = []
        isPaused = false

        queue.async { [self] in
            if let problem = openFile(url) { failStart(token, problem) }
        }
        // The delegate normally answers within a second; never leave the UI stuck on "starting".
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            self?.failStart(token, "The camera didn\u{2019}t start recording")
        }
    }

    /// Starts writing a movie: the whole recording, or the next part of a paused one. On `queue`.
    /// Returns why it could not, or nil when the output has been asked to start.
    private func openFile(_ url: URL) -> String? {
        guard videoInput != nil else { return "No camera is available" }
        if !session.isRunning { session.startRunning() }
        guard let connection = movieOutput.connection(with: .video) else { return "The camera isn\u{2019}t delivering video" }
        // HEVC roughly halves the file for the same picture, which is what makes long takes cheap.
        // `defaults write local.scriptreader cameraCodec h264` switches to H.264 for older editors.
        let codec: AVVideoCodecType = UserDefaults.standard.string(forKey: "cameraCodec") == "h264" ? .h264 : .hevc
        movieOutput.setOutputSettings([AVVideoCodecKey: codec], for: connection)
        // Without fragments a movie's index is only written when recording stops, so a crash
        // would leave hours of video unreadable. With them, the index is rebuilt every 2 s.
        movieOutput.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        movieOutput.maxRecordedDuration = .invalid          // no time limit
        movieOutput.maxRecordedFileSize = 0                 // no size limit
        movieOutput.minFreeDiskSpaceLimit = 300 * 1024 * 1024
        movieOutput.startRecording(to: url, recordingDelegate: self)
        return nil
    }

    private func failStart(_ token: Int, _ message: String) {
        DispatchQueue.main.async { [self] in
            guard isStarting, token == startToken else { return }
            isStarting = false
            let completion = startCompletion
            startCompletion = nil
            queue.async { [self] in if movieOutput.isRecording { movieOutput.stopRecording() } }
            completion?(message)
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        if isPaused, resumeCompletion == nil {
            endTake(nil)        // paused: every part is closed already
            return
        }
        queue.async { [self] in movieOutput.stopRecording() }
    }

    /// Everything this recording has put on disk so far, all parts together.
    var bytesOnDisk: Int64 {
        var files = parts
        if !isPaused, let takeURL { files.append(parts.isEmpty ? takeURL : ScreenRecorder.partURL(takeURL, parts.count + 1)) }
        return files.reduce(0) { total, url in
            total + ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0)
        }
    }

    // MARK: Pause

    /// Closes the movie being written; nothing is recorded until `resumeRecording`. `completion`
    /// (main queue) hears nil once that is so, otherwise why not; if the recording ended instead,
    /// the usual `onFinished` follows.
    func pauseRecording(_ completion: @escaping (String?) -> Void) {
        guard isRecording, !isPaused, pauseCompletion == nil, resumeCompletion == nil else {
            completion("nothing is being recorded")
            return
        }
        pauseCompletion = completion
        queue.async { [self] in movieOutput.stopRecording() }
    }

    /// Starts the next part. On failure the recording stays paused and what there is stays untouched.
    func resumeRecording(_ completion: @escaping (String?) -> Void) {
        guard isRecording, isPaused, resumeCompletion == nil, let takeURL else {
            completion("the recording is not paused")
            return
        }
        resumeCompletion = completion
        resumeToken += 1
        let token = resumeToken
        let url = ScreenRecorder.partURL(takeURL, parts.count + 1)
        try? FileManager.default.removeItem(at: url)
        queue.async { [self] in
            if let problem = openFile(url) { failResume(token, problem) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            self?.failResume(token, "The camera didn\u{2019}t start recording again")
        }
    }

    private func failResume(_ token: Int, _ message: String) {
        DispatchQueue.main.async { [self] in
            guard token == resumeToken, let completion = resumeCompletion else { return }
            resumeCompletion = nil
            queue.async { [self] in if movieOutput.isRecording { movieOutput.stopRecording() } }
            completion(message)
        }
    }

    /// The recording is over (main queue). One part is the finished movie as it stands; several are joined first.
    private func endTake(_ message: String?) {
        let files = parts
        let destination = takeURL
        isRecording = false
        isPaused = false
        startedAt = nil
        parts = []
        takeURL = nil
        guard files.count > 1, let destination else {
            onFinished?(files.first, message)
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
                self.onFinished?(TakeJoiner.firstExisting(files), [message, TakeJoiner.explain(problem, files)].compactMap { $0 }.joined(separator: "; "))
            } else {
                Log.write("joined")
                self.onFinished?(destination, message)
            }
        }
    }

    /// Loudest microphone channel right now, in dB (0 is full scale); nil when there is no audio input.
    /// Also latches `hasMicrophoneAudio`, which is how a dead microphone is told from a quiet room.
    func sampleMicrophoneLevel() -> Float? {
        guard let channels = movieOutput.connection(with: .audio)?.audioChannels, !channels.isEmpty else { return nil }
        let peak = channels.map { $0.peakHoldLevel }.max() ?? -160
        // A live microphone in a silent room still sits far above this; only a dead input stays below.
        if peak > -100 { hasMicrophoneAudio = true }
        return peak
    }

    // MARK: AVCaptureFileOutputRecordingDelegate

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        DispatchQueue.main.async { [self] in
            if let resumed = resumeCompletion, isRecording, isPaused {
                // The next part of a paused recording is being written.
                resumeCompletion = nil
                isPaused = false
                resumed(nil)
                return
            }
            guard isStarting else {
                queue.async { [self] in movieOutput.stopRecording() }
                try? FileManager.default.removeItem(at: fileURL)
                return
            }
            isStarting = false
            isRecording = true
            startedAt = Date()
            let completion = startCompletion
            startCompletion = nil
            completion?(nil)
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        var message: String?
        if let error = error as NSError? {
            // "Disk full", "device disconnected" and friends still leave a complete, playable file.
            let complete = (error.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool) ?? false
            message = complete ? "Recording stopped early: \(error.localizedDescription)" : error.localizedDescription
        }
        DispatchQueue.main.async { [self] in
            let size = (try? FileManager.default.attributesOfItem(atPath: outputFileURL.path)[.size] as? Int64) ?? 0
            if isStarting {
                // It never got going: report why and leave no empty file behind.
                isStarting = false
                let completion = startCompletion
                startCompletion = nil
                if size < 1024 { try? FileManager.default.removeItem(at: outputFileURL) }
                completion?(message ?? "The camera didn\u{2019}t start recording")
                return
            }
            guard isRecording else {
                if size < 1024 { try? FileManager.default.removeItem(at: outputFileURL) }   // a part that was called off
                return
            }
            if let resumed = resumeCompletion {
                // The next part stopped before it was under way: still paused, with the parts so far.
                // Whatever it caught was caught while the reader was told "paused", so it is not kept.
                resumeCompletion = nil
                try? FileManager.default.removeItem(at: outputFileURL)
                resumed(message ?? "The camera didn\u{2019}t start recording again")
                return
            }
            if isPaused {
                // A part called off after its resume had been given up on: not part of the take either.
                try? FileManager.default.removeItem(at: outputFileURL)
                return
            }
            if size > 0 { parts.append(outputFileURL) }
            if let paused = pauseCompletion {
                pauseCompletion = nil
                if error == nil, size > 0 {
                    isPaused = true
                    paused(nil)
                    return
                }
                paused(message ?? "the recording stopped")       // it ended instead of pausing
            }
            endTake(message)
        }
    }
}
