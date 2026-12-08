import AVFoundation
import Speech

/// Microphone -> on-device speech recognition -> a stream of partial transcripts.
final class SpeechEngine {
    enum State: Equatable {
        case idle
        case starting
        case listening
        case failed(String)
    }

    var onHypothesis: ((String) -> Void)?      // full text of the current partial transcript
    var onState: ((State) -> Void)?
    var onLevel: ((Float) -> Void)?            // 0...1 microphone level, ~12 Hz
    var contextualStrings: [String] = []       // product names etc. the recogniser should expect
    var localeIdentifier = "en-US"

    private(set) var state: State = .idle {
        didSet { if state != oldValue { onState?(state) } }
    }
    var isActive: Bool { state == .listening || state == .starting }
    private(set) var usesOnDeviceRecognition = false

    private let audioEngine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private let requestLock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?     // guarded by requestLock
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private var taskStartedAt = Date.distantPast
    private var lastHypothesisAt = Date.distantPast
    private var quickFailures = 0
    private var housekeeping: Timer?
    private var configObserver: NSObjectProtocol?
    private var tapInstalled = false
    private var lastLevelPost: TimeInterval = 0

    // MARK: Control

    func start() {
        guard !isActive else { return }
        state = .starting
        requestPermissions { [weak self] problem in
            guard let self, self.state == .starting else { return }
            if let problem {
                self.state = .failed(problem)
            } else {
                self.beginCapture()
            }
        }
    }

    func stop() {
        housekeeping?.invalidate()
        housekeeping = nil
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        stopAudio()
        generation += 1
        requestLock.lock()
        let old = request
        request = nil
        requestLock.unlock()
        old?.endAudio()
        task?.cancel()
        task = nil
        state = .idle
    }

    /// Forget everything heard so far (after a manual jump) without interrupting the microphone.
    func resetHypothesis() {
        guard state == .listening else { return }
        startTask()
    }

    // MARK: Permissions

    private func requestPermissions(_ done: @escaping (String?) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            guard status == .authorized else {
                DispatchQueue.main.async {
                    done("Speech Recognition is off for Script Reader (System Settings \u{203A} Privacy & Security)")
                }
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    done(granted ? nil : "Microphone is off for Script Reader (System Settings \u{203A} Privacy & Security)")
                }
            }
        }
    }

    // MARK: Capture

    private func beginCapture() {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier))
                ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")) else {
            state = .failed("No speech recogniser for \(localeIdentifier)")
            return
        }
        guard recognizer.isAvailable else {
            state = .failed("Speech recognition is unavailable right now")
            return
        }
        self.recognizer = recognizer
        usesOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        do {
            try startAudio()
        } catch {
            state = .failed("Microphone error: \(error.localizedDescription)")
            return
        }
        quickFailures = 0
        startTask()
        state = .listening

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main
        ) { [weak self] _ in self?.audioConfigurationChanged() }

        // A recognition task that has run for a while is swapped for a fresh one during a
        // pause in speech, so the transcript never grows without bound.
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, self.state == .listening else { return }
            let now = Date()
            if now.timeIntervalSince(self.taskStartedAt) > 75, now.timeIntervalSince(self.lastHypothesisAt) > 1.4 {
                self.startTask()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        housekeeping = timer
    }

    private func startAudio() throws {
        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "ScriptReader", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "no microphone input is available"])
        }
        if tapInstalled {
            input.removeTap(onBus: 0)
            tapInstalled = false
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            self.requestLock.lock()
            let current = self.request
            self.requestLock.unlock()
            current?.append(buffer)
            self.meter(buffer)
        }
        tapInstalled = true
        audioEngine.prepare()
        try audioEngine.start()
    }

    private func stopAudio() {
        if audioEngine.isRunning { audioEngine.stop() }
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
    }

    private func audioConfigurationChanged() {
        // Input device changed (AirPods connected, etc.): rebuild the tap with the new format.
        guard state == .listening else { return }
        stopAudio()
        do {
            try startAudio()
            startTask()
        } catch {
            stop()
            state = .failed("Microphone error: \(error.localizedDescription)")
        }
    }

    private func meter(_ buffer: AVAudioPCMBuffer) {
        guard let samples = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }
        var sum: Float = 0
        var used: Float = 0
        var i = 0
        while i < count {
            sum += samples[i] * samples[i]
            used += 1
            i += 4
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastLevelPost > 0.08 else { return }
        lastLevelPost = now
        let level = min(1, (sum / used).squareRoot() * 14)
        DispatchQueue.main.async { [weak self] in self?.onLevel?(level) }
    }

    // MARK: Recognition

    private func startTask() {
        guard let recognizer else { return }
        generation += 1
        let myGeneration = generation

        let next = SFSpeechAudioBufferRecognitionRequest()
        next.shouldReportPartialResults = true
        next.taskHint = .dictation
        next.addsPunctuation = false
        next.contextualStrings = contextualStrings
        if recognizer.supportsOnDeviceRecognition { next.requiresOnDeviceRecognition = true }

        requestLock.lock()
        let previous = request
        request = next
        requestLock.unlock()
        previous?.endAudio()
        task?.cancel()

        taskStartedAt = Date()
        lastHypothesisAt = Date()
        task = recognizer.recognitionTask(with: next) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let finished = error != nil || (result?.isFinal ?? false)
            let failure = error?.localizedDescription
            DispatchQueue.main.async {
                guard let self, myGeneration == self.generation, self.state == .listening else { return }
                if let text, !text.isEmpty {
                    self.lastHypothesisAt = Date()
                    self.quickFailures = 0
                    self.onHypothesis?(text)
                }
                if finished { self.taskEnded(failure: failure) }
            }
        }
    }

    private func taskEnded(failure: String?) {
        // Tasks end naturally (silence, server limits). Start another, but don't spin on a hard error.
        if Date().timeIntervalSince(taskStartedAt) < 1.0 { quickFailures += 1 } else { quickFailures = 0 }
        if quickFailures >= 8 {
            stop()
            state = .failed("Speech recognition keeps stopping" + (failure.map { ": \($0)" } ?? ""))
            return
        }
        let expected = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.state == .listening, self.generation == expected else { return }
            self.startTask()
        }
    }

    // MARK: Test hook

    /// Runs a recorded audio file through the same recogniser (used by --audio-file for end-to-end checks).
    func transcribeFile(_ url: URL, realtime: Bool = false, done: @escaping (String?) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                guard status == .authorized else {
                    done("speech recognition not authorised (status \(status.rawValue))")
                    return
                }
                guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: self.localeIdentifier)),
                      recognizer.isAvailable else {
                    done("recogniser unavailable")
                    return
                }
                self.recognizer = recognizer
                self.usesOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
                if realtime {
                    self.feedInRealTime(url, recognizer: recognizer, done: done)
                    return
                }
                let fileRequest = SFSpeechURLRecognitionRequest(url: url)
                fileRequest.shouldReportPartialResults = true
                fileRequest.addsPunctuation = false
                fileRequest.contextualStrings = self.contextualStrings
                if recognizer.supportsOnDeviceRecognition { fileRequest.requiresOnDeviceRecognition = true }
                var finished = false
                self.task = recognizer.recognitionTask(with: fileRequest) { result, error in
                    DispatchQueue.main.async {
                        if let result { self.onHypothesis?(result.bestTranscription.formattedString) }
                        guard !finished else { return }
                        if let error {
                            finished = true
                            done(error.localizedDescription)
                        } else if result?.isFinal == true {
                            finished = true
                            done(nil)
                        }
                    }
                }
            }
        }
    }

    /// Plays a file to the recogniser at the speed it was spoken, the way a microphone delivers it,
    /// so that the times in the log can be compared with the audio (--audio-realtime).
    ///
    /// Logs `AUDIO-START` as the first samples go in: from then on, log time minus that time is the
    /// position in the audio. When recognition finishes it logs one `WORD <n> <start> <end> <text>`
    /// line per recognised word, in seconds of audio, which is when each word was really said.
    private func feedInRealTime(_ url: URL, recognizer: SFSpeechRecognizer, done: @escaping (String?) -> Void) {
        guard let file = try? AVAudioFile(forReading: url) else {
            done("couldn\u{2019}t read \(url.lastPathComponent) as audio")
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.addsPunctuation = false
        request.contextualStrings = contextualStrings
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }

        var finished = false
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let result { self.onHypothesis?(result.bestTranscription.formattedString) }
                guard !finished else { return }
                if let result, result.isFinal {
                    finished = true
                    for (index, segment) in result.bestTranscription.segments.enumerated() {
                        Log.write(String(format: "WORD %d %.3f %.3f %@", index, segment.timestamp,
                                         segment.timestamp + segment.duration, segment.substring))
                    }
                    done(nil)
                } else if let error {
                    finished = true
                    done(error.localizedDescription)
                }
            }
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let format = file.processingFormat
            let chunk = AVAudioFrameCount(max(256, format.sampleRate * 0.04))
            DispatchQueue.main.sync { Log.write("AUDIO-START") }
            let start = ProcessInfo.processInfo.systemUptime
            var fed = 0.0
            func pace(_ frames: AVAudioFrameCount) {
                fed += Double(frames) / format.sampleRate
                let wait = start + fed - ProcessInfo.processInfo.systemUptime
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            }
            while let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) {
                guard (try? file.read(into: buffer, frameCount: chunk)) != nil, buffer.frameLength > 0 else { break }
                request.append(buffer)
                pace(buffer.frameLength)
            }
            // A live microphone keeps delivering silence after the last word; without it the
            // recogniser would be told the audio is over before it has reported that word.
            for _ in 0..<38 {
                guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { break }
                silence.frameLength = chunk
                request.append(silence)
                pace(chunk)
            }
            request.endAudio()
        }
    }
}
