import AppKit
import Carbon.HIToolbox
import Speech

// MARK: - Launch options and logging (debug / self-test hooks)

struct LaunchOptions {
    var scriptPath: String?
    var audioFile: String?       // run a recorded file through the recogniser instead of the microphone
    var logPath: String?
    var snapshotPath: String?    // render the window to a PNG, then keep running (or exit with --exit-after)
    var snapshotAt: Double?      // seconds after launch for that picture (0.7 unless given)
    var cursor: Int?
    var frame: NSRect?
    var showToolbar = false
    var captureVisible = false
    var exitAfter: Double?
    var mode: String?               // camera | screen | both
    var recordSeconds: Double?      // start a recording by itself, stop it after this long, then quit
    var outputPath: String?         // where that recording goes (instead of the Movies folder)
    var countdown: Int?
    var studioSnapshotPath: String?
    var noStudio = false
    var bubbleTest = false          // camera bubble is a flat colour and the camera is never opened
    var marker = false              // script panel is a flat green, so captures can be checked by colour
    var lint = false                // print what every cue would do and exit, before the app starts
    var actionsMode: String?        // dry | live: action cues are armed at launch
    var fireAll: Double?            // fire every action cue in order, this many seconds apart, then quit
    var expectTitle: String?        // after --fire-all: the front browser tab's title must contain this
    var audioRealtime = false       // --audio-file is fed to the recogniser at the speed it was spoken
    var lead: Int?                  // words of lead for action cues (instead of the default 1)
    var pointerStyle: String?       // glide | instant
    var pointerSpeed: Double?
    var noRecordPointer = false     // screen recordings leave the pointer out
    var cameraLayout: String?       // full | bubble | hidden: the camera picture a Screen + Camera take starts with
    var during: String?             // "2=pause,4=resume,5=bubble": what to do, seconds into the --record take

    var isDebug: Bool {
        snapshotPath != nil || audioFile != nil || exitAfter != nil || scriptPath != nil || mode != nil
            || recordSeconds != nil || outputPath != nil || studioSnapshotPath != nil || noStudio || bubbleTest || marker
            || lint || actionsMode != nil || fireAll != nil || expectTitle != nil || audioRealtime
            || lead != nil || pointerStyle != nil || pointerSpeed != nil || noRecordPointer
            || cameraLayout != nil || during != nil
    }

    static func parse(_ arguments: [String]) -> LaunchOptions {
        var options = LaunchOptions()
        var i = 1
        func value() -> String? {
            i += 1
            return i < arguments.count ? arguments[i] : nil
        }
        while i < arguments.count {
            switch arguments[i] {
            case "--script": options.scriptPath = value()
            case "--audio-file": options.audioFile = value()
            case "--log": options.logPath = value()
            case "--snapshot": options.snapshotPath = value()
            case "--snapshot-at": options.snapshotAt = value().flatMap { Double($0) }
            case "--cursor": options.cursor = value().flatMap { Int($0) }
            case "--exit-after": options.exitAfter = value().flatMap { Double($0) }
            case "--frame":
                let parts = (value() ?? "").split(separator: ",").compactMap { Double($0) }
                if parts.count == 4 { options.frame = NSRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3]) }
            case "--toolbar": options.showToolbar = true
            case "--capture-visible": options.captureVisible = true
            case "--mode": options.mode = value()
            case "--record": options.recordSeconds = value().flatMap { Double($0) }
            case "--out": options.outputPath = value()
            case "--countdown": options.countdown = value().flatMap { Int($0) }
            case "--studio-snapshot": options.studioSnapshotPath = value()
            case "--no-studio": options.noStudio = true
            case "--bubble-test": options.bubbleTest = true
            case "--marker": options.marker = true
            case "--lint": options.lint = true
            case "--actions": options.actionsMode = value()
            case "--fire-all":
                // the gap is optional: "--fire-all" alone means one second
                if i + 1 < arguments.count, let gap = Double(arguments[i + 1]) {
                    options.fireAll = gap
                    i += 1
                } else {
                    options.fireAll = 1
                }
            case "--expect-title": options.expectTitle = value()
            case "--audio-realtime": options.audioRealtime = true
            case "--lead": options.lead = value().flatMap { Int($0) }
            case "--pointer": options.pointerStyle = value()
            case "--pointer-speed": options.pointerSpeed = value().flatMap { Double($0) }
            case "--no-record-pointer": options.noRecordPointer = true
            case "--camera-layout": options.cameraLayout = value()
            case "--during": options.during = value()
            default: break
            }
            i += 1
        }
        return options
    }
}

enum Log {
    static var path: String?
    private static let lock = NSLock()      // action commands log from their own queue

    static func write(_ line: String) {
        guard let path, let data = String(format: "%9.3f  ", ProcessInfo.processInfo.systemUptime).appending(line + "\n").data(using: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            handle.closeFile()
        } else {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }
}

// MARK: - Panel

/// Borderless floating panel: stays above every app and Space, never takes focus from the app
/// being demoed, and can still become key when the script editor needs the keyboard.
final class PrompterPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect      // allow parking it right under the camera, over the menu bar
    }

    /// The panel can be key while another app is active, when that app's menu bar is the one on
    /// screen, so the editing shortcuts are routed by hand.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard event.type == .keyDown, let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        var action: Selector?
        if modifiers == .command {
            switch key {
            case "x": action = #selector(NSText.cut(_:))
            case "c": action = #selector(NSText.copy(_:))
            case "v": action = #selector(NSText.paste(_:))
            case "a": action = #selector(NSText.selectAll(_:))
            case "z": action = Selector(("undo:"))
            case "q": action = #selector(NSApplication.terminate(_:))
            default: break
            }
        } else if modifiers == [.command, .shift], key == "z" {
            action = Selector(("redo:"))
        }
        guard let action else { return false }
        return NSApp.sendAction(action, to: nil, from: self)
    }
}

// MARK: - Controller

final class PrompterController: NSObject {
    private enum Key {
        static let fontSize = "fontSize"
        static let opacity = "opacity"
        static let showCues = "showCues"
        static let locale = "locale"
        static let scriptName = "scriptName"
        static let frameName = "ScriptReaderPanel"
    }

    private let options: LaunchOptions
    private let panel: PrompterPanel
    private let view: PrompterView
    private let speech = SpeechEngine()
    private let defaults = UserDefaults.standard

    private var rawScript = ""
    private var script = Script()
    private var tracker = Tracker(tokens: [])
    private var hints: [String]?
    private var fontSize: CGFloat
    private var opacity: CGFloat
    private var showCues: Bool
    private var captureHidden: Bool
    private var clickThrough = false
    private var trackingHeldForPause = false    // voice tracking was on when the recording was paused
    private var actionPassThrough = false       // a pointer command is on its way to something under the panel
    private var armedPassThrough = false        // actions are armed for real: the mouse goes through all that time
    private var lastHeard = ""
    private var paceSamples: [(time: TimeInterval, cursor: Int)] = []
    private var scriptName = "Welcome"

    /// Recording belongs to the app, not the panel; the panel's record button and hotkey ask for it.
    var onToggleRecording: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onToggleCameraFull: (() -> Void)?
    var onToggleCameraShown: (() -> Void)?
    var onScriptChanged: (() -> Void)?
    var onVisibilityChanged: (() -> Void)?

    /// Action cues: handed over by the app once it has built the runner. Told about every cursor
    /// move from here; nothing in this file runs a command.
    var actions: ActionCenter? {
        didSet {
            guard let actions else { return }
            actions.isBlocked = { [weak self] in self?.view.isEditing ?? false }
            actions.observe { [weak self] in self?.actionsChanged() }
            actions.setScript(cues: script.cues, cursor: tracker.cursor, textChanged: true)
            actionsChanged()
        }
    }

    private static let opacityLevels: [CGFloat] = [0.65, 0.78, 0.90, 1.0]

    // MARK: Lifecycle

    init(options: LaunchOptions) {
        self.options = options
        Log.path = options.logPath
        fontSize = CGFloat(defaults.object(forKey: Key.fontSize) as? Double ?? 30)
        opacity = CGFloat(defaults.object(forKey: Key.opacity) as? Double ?? 0.90)
        showCues = defaults.object(forKey: Key.showCues) as? Bool ?? true
        captureHidden = !options.captureVisible

        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = NSSize(width: min(780, screen.width - 80), height: 290)
        let frame = options.frame ?? NSRect(x: screen.midX - size.width / 2, y: screen.maxY - size.height - 10,
                                            width: size.width, height: size.height)
        panel = PrompterPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable],
                              backing: .buffered, defer: false)
        view = PrompterView(frame: NSRect(origin: .zero, size: frame.size), fontSize: fontSize, backgroundOpacity: opacity)
        super.init()

        panel.contentView = view
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = true
        // After isFloatingPanel, which would otherwise reset it to .floating. Above the camera even when
        // that fills the screen (CameraBubble.fullLevel), so the script can always be read.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 600, height: 150)         // room for every toolbar button
        panel.contentMinSize = NSSize(width: 600, height: 150)
        applyCaptureVisibility()
        if !options.isDebug {
            panel.setFrameUsingName(Key.frameName)
            // A frame remembered from a display that is no longer attached would leave the window unreachable.
            let reachable = NSScreen.screens.contains { screen in
                let overlap = screen.frame.intersection(panel.frame)
                return overlap.width >= 120 && overlap.height >= 60
            }
            if !reachable { panel.setFrame(frame, display: false) }
            if panel.frame.width < panel.minSize.width {
                var wider = panel.frame
                wider.size.width = panel.minSize.width
                panel.setFrame(wider, display: false)
            }
            panel.setFrameAutosaveName(Key.frameName)
        }

        view.onAction = { [weak self] action in self?.handle(action) }
        view.setCuesShown(showCues)
        view.setCaptureHidden(captureHidden)
        view.setClickThrough(false)
        view.setRecording(false)
        view.setActions(armed: false, dry: false)
        if options.showToolbar { view.pinToolbar(true) }
        if options.marker {
            let marker = NSView(frame: view.bounds)
            marker.autoresizingMask = [.width, .height]
            marker.wantsLayer = true
            marker.layer?.backgroundColor = NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1).cgColor
            view.addSubview(marker)
        }

        speech.localeIdentifier = Self.preferredLocale(defaults.string(forKey: Key.locale))
        speech.onState = { [weak self] _ in self?.speechStateChanged() }
        speech.onHypothesis = { [weak self] text in self?.heard(text) }
        speech.onLevel = { [weak self] level in self?.view.setMicLevel(level) }

        loadInitialScript()
        if let cursor = options.cursor { tracker.jump(to: cursor) }
        applyCursor(animated: false)
        refreshStatus()
    }

    func show() {
        panel.orderFrontRegardless()
        if let actions, actions.hasActionCues, !actions.armed {
            view.showToast("\(scriptName) \u{00B7} \(actions.summary)", seconds: 5)
        }
        runDebugHooks()
    }

    func shutDown() {
        speech.stop()
    }

    // MARK: What the rest of the app needs from the panel

    var isPanelVisible: Bool { panel.isVisible }
    var isListening: Bool { speech.isActive }

    var scriptSummary: String {
        script.words.isEmpty ? "none loaded" : "\(scriptName) \u{00B7} \(script.words.count) words"
    }

    func toast(_ text: String, seconds: TimeInterval) {
        view.showToast(text, seconds: seconds)
    }

    func setRecordingBadge(_ recording: Bool, paused: Bool = false, elapsed: String) {
        view.setRecording(recording, paused: paused, elapsed: elapsed)
    }

    /// The camera buttons in the toolbar; nil when this is not a Screen + Camera recording.
    func setCameraLayout(_ layout: CameraLayout?) {
        view.setCameraLayout(layout)
    }

    /// A paused take is on hold altogether: voice tracking stops with it, so nothing said in the
    /// meantime moves the script or fires a cue, and starts again when the recording does.
    func recordingPaused(_ paused: Bool) {
        if paused {
            trackingHeldForPause = speech.isActive
            if speech.isActive { speech.stop() }
        } else {
            let held = trackingHeldForPause
            trackingHeldForPause = false
            if held, !speech.isActive { toggleListening() }
        }
        Log.write("recording \(paused ? "paused" : "resumed"); tracking \(speech.isActive ? "on" : "off")")
    }

    /// The take ended (perhaps while paused): tracking is left as it is.
    func recordingEnded() {
        trackingHeldForPause = false
    }

    /// The capture filter is built from the window list, which only reliably includes shareable
    /// windows: be shareable for that moment, then go back to whatever the eye button says.
    func setTemporarilyShareable(_ shareable: Bool) {
        if shareable { panel.sharingType = .readOnly } else { applyCaptureVisibility() }
    }

    /// While a pointer command runs the panel must not swallow the click meant for what is under it.
    /// This is the runner's own claim, command by command; turning it off does not end the armed one below.
    func setActionPassThrough(_ on: Bool) {
        actionPassThrough = on
        applyMousePassThrough()
    }

    /// For as long as actions are armed in live mode the panel ignores the mouse, so no command has
    /// to win a race with it. The hotkey, the Studio and the menu still turn actions off.
    func setArmedPassThrough(_ on: Bool) {
        armedPassThrough = on
        applyMousePassThrough()
        Log.write("armedPassThrough=\(on)")
    }

    private func applyMousePassThrough() {
        panel.ignoresMouseEvents = clickThrough || actionPassThrough || armedPassThrough
    }

    /// Gives the keyboard back if the panel has it (it takes it for the script editor, and as a
    /// non-activating panel it can hold it while another app is the active one).
    func releaseKeyboard() {
        if !view.isEditing { panel.makeFirstResponder(nil) }
        guard panel.isKeyWindow else { return }
        // A panel that is key stays key until it leaves the screen or another window is clicked:
        // taking it off and putting it straight back hands the keyboard to the active app's window.
        let visible = panel.isVisible
        panel.orderOut(nil)
        if visible { panel.orderFrontRegardless() }
        Log.write("panel gave up the keyboard (key now: \(panel.isKeyWindow))")
    }

    private func actionsChanged() {
        guard let actions else { return }
        view.setActions(armed: actions.armed, dry: actions.mode == .dry)
        view.setCueStates(actions.cueVisuals)
    }

    func registerHotKeys() {
        let bindings: [(String, Int, () -> Void)] = [
            ("L", kVK_ANSI_L, { [weak self] in self?.toggleListening() }),
            ("\u{2191}", kVK_UpArrow, { [weak self] in self?.moveSentence(-1) }),
            ("\u{2193}", kVK_DownArrow, { [weak self] in self?.moveSentence(1) }),
            ("R", kVK_ANSI_R, { [weak self] in self?.restart() }),
            ("H", kVK_ANSI_H, { [weak self] in self?.toggleVisible() }),
            ("T", kVK_ANSI_T, { [weak self] in self?.toggleClickThrough() }),
            ("S", kVK_ANSI_S, { [weak self] in self?.onToggleRecording?() }),
            ("P", kVK_ANSI_P, { [weak self] in self?.onTogglePause?() }),
            ("F", kVK_ANSI_F, { [weak self] in self?.onToggleCameraFull?() }),
            ("C", kVK_ANSI_C, { [weak self] in self?.onToggleCameraShown?() }),
            ("A", kVK_ANSI_A, { [weak self] in self?.actions?.toggle() }),
            ("\u{2192}", kVK_RightArrow, { [weak self] in self?.actions?.fireNext() }),
        ]
        var taken: [String] = []
        for (name, keyCode, handler) in bindings where !HotKeyCenter.shared.register(keyCode: keyCode, handler: handler) {
            taken.append(name)
        }
        Log.write("hotkeys registered; unavailable: \(taken)")
        if !taken.isEmpty {
            // Another app already owns these combinations; the toolbar buttons still work.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.view.showToast("Shortcut \u{2303}\u{2325}\u{2318}\(taken.joined(separator: "/")) is taken by another app", seconds: 5)
            }
        }
    }

    private static func preferredLocale(_ stored: String?) -> String {
        if let stored, !stored.isEmpty { return stored }
        let current = Locale.current
        if current.language.languageCode?.identifier == "en", SFSpeechRecognizer(locale: current) != nil {
            return current.identifier.replacingOccurrences(of: "_", with: "-")
        }
        return "en-US"
    }

    // MARK: Actions

    private func handle(_ action: PrompterAction) {
        Log.write("action \(action)")
        switch action {
        case .toggleListening: toggleListening()
        case .restart: restart()
        case .moveSentence(let delta): moveSentence(delta)
        case .jumpToWord(let word): setCursor(script.cursor(forWord: word))
        case .fontDelta(let delta): adjustFont(delta)
        case .cycleOpacity: cycleOpacity()
        case .toggleCues: toggleCues()
        case .toggleClickThrough: toggleClickThrough()
        case .toggleCaptureHidden: toggleCaptureHidden()
        case .toggleRecording: onToggleRecording?()
        case .togglePause: onTogglePause?()
        case .toggleCameraFull: onToggleCameraFull?()
        case .toggleCameraShown: onToggleCameraShown?()
        case .toggleActions: actions?.toggle()
        case .openFile: chooseFile()
        case .pasteScript: pasteScript()
        case .toggleEditor: toggleEditor()
        case .quit: NSApp.terminate(nil)
        case .dropFile(let url): openFile(url)
        case .dropText(let text): loadScript(text, announce: "Script loaded")
        }
    }

    func toggleListening() {
        if speech.isActive {
            speech.stop()
            return
        }
        guard !tracker.tokens.isEmpty else {
            view.showToast("Load a script first")
            return
        }
        if view.isEditing { toggleEditor() }
        // Starting again from the end is a restart by hand: every cue waits again. Nothing fires here;
        // a cue before the first word fires once, when tracking really starts at the top (trackingStarted).
        if tracker.cursor >= tracker.tokens.count { setCursor(0) }
        if hints == nil { hints = vocabularyHints() }
        speech.contextualStrings = hints ?? []
        speech.start()
    }

    private func restart() {
        setCursor(0)
    }

    private func moveSentence(_ delta: Int) {
        guard !script.sentences.isEmpty else { return }
        let word = script.wordIndex(forCursor: tracker.cursor)
        let count = script.sentences.count
        let current = word < script.words.count ? script.words[word].sentence : count
        var target = delta > 0 ? current + 1 : current
        func cursor(_ sentence: Int) -> Int {
            sentence >= count ? tracker.tokens.count : script.cursor(forWord: script.sentences[max(0, sentence)].lowerBound)
        }
        // "Previous" first returns to the start of this sentence, then steps back a sentence.
        if delta < 0, cursor(target) >= tracker.cursor { target -= 1 }
        setCursor(cursor(max(0, min(count, target))))
    }

    func adjustFont(_ delta: CGFloat) {
        fontSize = max(16, min(80, fontSize + delta))
        defaults.set(Double(fontSize), forKey: Key.fontSize)
        view.setFontSize(fontSize)
    }

    private func cycleOpacity() {
        let levels = Self.opacityLevels
        let index = levels.firstIndex { $0 > opacity + 0.01 } ?? 0
        opacity = levels[index]
        defaults.set(Double(opacity), forKey: Key.opacity)
        view.setBackgroundOpacity(opacity)
    }

    private func toggleCues() {
        showCues.toggle()
        defaults.set(showCues, forKey: Key.showCues)
        view.setCuesShown(showCues)
        rebuildScript(keepPosition: true, textChanged: false)
    }

    private func toggleClickThrough() {
        clickThrough.toggle()
        applyMousePassThrough()
        view.setClickThrough(clickThrough)
        Log.write("clickThrough=\(clickThrough)")
        view.showToast(clickThrough ? "Click-through on \u{2014} \u{2303}\u{2325}\u{2318}T to turn it off" : "Click-through off")
    }

    private func toggleCaptureHidden() {
        captureHidden.toggle()
        applyCaptureVisibility()
        view.setCaptureHidden(captureHidden)
        view.showToast(captureHidden ? "Hidden from screen recordings" : "Now VISIBLE in screen recordings")
    }

    private func applyCaptureVisibility() {
        panel.sharingType = captureHidden ? .none : .readOnly
    }

    func toggleVisible() {
        if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
        Log.write("visible=\(panel.isVisible)")
        onVisibilityChanged?()
    }

    func reveal() {
        panel.orderFrontRegardless()
        onVisibilityChanged?()
    }

    // MARK: Cursor

    private func setCursor(_ cursor: Int) {
        tracker.jump(to: cursor)
        speech.resetHypothesis()      // words heard before a manual jump must not drag the cursor back
        paceSamples.removeAll()
        lastHeard = ""
        view.setHeard("")
        actions?.manualMoved(to: tracker.cursor)      // manual moves never fire a cue
        applyCursor(animated: true)
        refreshStatus()
        Log.write("cursor set to \(tracker.cursor)/\(tracker.tokens.count) (word \(script.wordIndex(forCursor: tracker.cursor)))")
    }

    private func applyCursor(animated: Bool) {
        view.setProgress(word: script.wordIndex(forCursor: tracker.cursor), animated: animated)
    }

    private func heard(_ text: String) {
        let before = tracker.cursor
        let tail = TextNormalizer.tokens(String(text.suffix(220)))
        if tracker.update(hypothesisTail: tail) {
            Log.write("cursor \(before) -> \(tracker.cursor)/\(tracker.tokens.count)   heard: \u{2026}\(text.suffix(60))")
            actions?.voiceMoved(from: before, to: tracker.cursor)      // before any drawing: a cue should start within milliseconds
            notePace()
            applyCursor(animated: true)
        }
        lastHeard = String(text.suffix(70))
        view.setHeard(lastHeard)
        refreshStatus()
    }

    // MARK: Status

    private func speechStateChanged() {
        if case .failed(let message) = speech.state {
            Log.write("speech failed: \(message)")
            view.showToast(message, seconds: 7)       // the status line is only visible on hover
        }
        if speech.state == .listening {
            Log.write("listening (\(speech.localeIdentifier), \(speech.usesOnDeviceRecognition ? "on-device" : "server"))")
            actions?.trackingStarted(cursor: tracker.cursor)
        } else if speech.state != .starting {
            actions?.trackingStopped()
        }
        refreshStatus()
    }

    private func refreshStatus() {
        var text: String
        var warning = false
        switch speech.state {
        case .idle: text = "Paused"
        case .starting: text = "Starting\u{2026}"
        case .listening: text = "Listening"
        case .failed(let message):
            text = message
            warning = true
        }
        if !warning {
            let remaining = tracker.tokens.count - tracker.cursor
            if tracker.tokens.isEmpty {
                text = "No script \u{2014} drop a file here or paste one"
            } else if remaining <= 0 {
                text += " \u{00B7} end of script"
            } else {
                let seconds = Int((Double(remaining) / wordsPerSecond()).rounded())
                text += String(format: " \u{00B7} %d:%02d left", seconds / 60, seconds % 60)
            }
        }
        view.setStatus(text, warning: warning)
        view.setListening(speech.state == .listening, failed: warning)
    }

    private func notePace() {
        let now = ProcessInfo.processInfo.systemUptime
        paceSamples.append((now, tracker.cursor))
        paceSamples.removeAll { now - $0.time > 25 }
    }

    /// Reading pace over the last few seconds, falling back to ~155 words per minute.
    private func wordsPerSecond() -> Double {
        guard let first = paceSamples.first, let last = paceSamples.last else { return 2.6 }
        let elapsed = last.time - first.time
        let advanced = Double(last.cursor - first.cursor)
        guard elapsed > 5, advanced > 10 else { return 2.6 }
        return min(4.5, max(1.2, advanced / elapsed))
    }

    // MARK: Script loading

    private var savedScriptURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return support.appendingPathComponent("Script Reader", isDirectory: true).appendingPathComponent("last-script.txt")
    }

    private func loadInitialScript() {
        if let path = options.scriptPath, let text = Self.readText(URL(fileURLWithPath: path)) {
            rawScript = text
            scriptName = URL(fileURLWithPath: path).lastPathComponent
        } else if !options.isDebug, let saved = try? String(contentsOf: savedScriptURL, encoding: .utf8), !saved.isEmpty {
            rawScript = saved
            scriptName = defaults.string(forKey: Key.scriptName) ?? "Last script"
        } else {
            rawScript = Self.welcomeScript
        }
        rebuildScript(keepPosition: false, textChanged: true)
    }

    private func loadScript(_ text: String, announce: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            view.showToast("That script is empty")
            return
        }
        rawScript = text
        scriptName = announce ?? scriptName
        if scriptName == "Pasted" || scriptName == "Script loaded" { scriptName = "Pasted script" }
        if scriptName == "Script updated" { scriptName = "Edited script" }
        let disarmed = rebuildScript(keepPosition: false, textChanged: true)
        if !options.isDebug {
            defaults.set(scriptName, forKey: Key.scriptName)
            try? FileManager.default.createDirectory(at: savedScriptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? text.write(to: savedScriptURL, atomically: true, encoding: .utf8)
        }
        if let announce {
            var text = "\(announce) \u{00B7} \(script.words.count) words"
            let hasActions = script.cues.contains { $0.isAction }
            if hasActions { text += " \u{00B7} \(CueReport.summary(script.cues))" }
            if disarmed { text += " \u{00B7} actions are off" }
            view.showToast(text, seconds: hasActions || disarmed ? 5 : 2.4)
        }
    }

    /// Returns true when action cues were armed and the new text switched them off.
    @discardableResult
    private func rebuildScript(keepPosition: Bool, textChanged: Bool) -> Bool {
        let previous = tracker.cursor
        script = ScriptParser.parse(rawScript, showCues: showCues)
        tracker = Tracker(tokens: script.tokenStrings)
        if keepPosition { tracker.jump(to: previous) }      // cues are never tokens, so positions survive
        hints = nil
        paceSamples.removeAll()
        // Cues come from Script.cues whether or not they are on show, so hiding them never stops them firing.
        let disarmed = actions?.setScript(cues: script.cues, cursor: tracker.cursor, textChanged: textChanged) ?? false
        view.setScript(script, word: script.wordIndex(forCursor: tracker.cursor), cueStates: actions?.cueVisuals ?? [])
        if speech.isActive {
            hints = vocabularyHints()
            speech.contextualStrings = hints ?? []
            speech.resetHypothesis()
        }
        refreshStatus()
        onScriptChanged?()
        return disarmed
    }

    func openFile(_ url: URL) {
        guard let text = Self.readText(url) else {
            view.showToast("Couldn\u{2019}t read \(url.lastPathComponent) as text")
            return
        }
        loadScript(text, announce: url.lastPathComponent)
    }

    /// Also used by `--lint`, before the app exists.
    static func readText(_ url: URL) -> String? {
        let richTypes: Set<String> = ["rtf", "rtfd", "doc", "docx", "odt", "html", "htm"]
        if richTypes.contains(url.pathExtension.lowercased()) {
            return (try? NSAttributedString(url: url, options: [:], documentAttributes: nil))?.string
        }
        guard let data = try? Data(contentsOf: url), data.count < 4_000_000 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func chooseFile() {
        let open = NSOpenPanel()
        open.title = "Open a script"
        open.message = "Text, Markdown, Word, or a demo-studio script.json"
        open.allowsMultipleSelection = false
        open.canChooseDirectories = false
        open.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 3)
        NSApp.activate(ignoringOtherApps: true)
        open.begin { [weak self] response in
            guard response == .OK, let url = open.url else { return }
            self?.openFile(url)
        }
    }

    func pasteScript() {
        guard let text = NSPasteboard.general.string(forType: .string) else {
            view.showToast("The clipboard has no text")
            return
        }
        if view.isEditing { _ = closeEditor() }
        loadScript(text, announce: "Pasted")
    }

    private func toggleEditor() {
        if view.isEditing {
            let text = closeEditor()
            if text != rawScript { loadScript(text, announce: "Script updated") }
        } else {
            if speech.isActive { speech.stop() }
            view.beginEditing(rawScript)
        }
    }

    /// The editor took the keyboard; closing it gives the keyboard back, so that a key press from a
    /// cue goes to the app being demoed and not to this panel.
    private func closeEditor() -> String {
        let text = view.endEditing()
        releaseKeyboard()
        return text
    }

    /// Names and jargon from the script, handed to the recogniser so it expects them.
    private func vocabularyHints() -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        func add(_ phrase: String) {
            let key = phrase.lowercased()
            guard phrase.count >= 3, result.count < 100, !seen.contains(key) else { return }
            seen.insert(key)
            result.append(phrase)
        }
        let text = script.display as NSString
        func core(_ index: Int) -> String {
            text.substring(with: script.words[index].range).trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        }

        // Capitalised runs inside a sentence ("Unity Catalog") and oddly-cased words ("script.json", "DBUs").
        for sentence in script.sentences {
            var run: [String] = []
            func flush() {
                if run.count >= 2 { add(run.joined(separator: " ")) } else if let only = run.first { add(only) }
                run.removeAll()
            }
            for index in sentence {
                let raw = text.substring(with: script.words[index].range)
                let word = core(index)
                guard let first = word.first else { flush(); continue }
                if word.dropFirst().contains(where: { $0.isUppercase }) { add(word) }
                if first.isUppercase, index != sentence.lowerBound {
                    run.append(word)
                    if let last = raw.last, !last.isLetter, !last.isNumber { flush() }
                } else {
                    flush()
                }
            }
            flush()
        }
        // Anything the spell checker doesn't know is probably a product name.
        let unknown = NSSpellChecker.shared.check(script.display, range: NSRange(location: 0, length: text.length),
                                                  types: NSTextCheckingResult.CheckingType.spelling.rawValue,
                                                  options: nil, inSpellDocumentWithTag: 0, orthography: nil, wordCount: nil)
        for result in unknown {
            add(text.substring(with: result.range))
        }
        return result
    }

    // MARK: Debug hooks

    private func runDebugHooks() {
        if let path = options.snapshotPath {
            DispatchQueue.main.asyncAfter(deadline: .now() + (options.snapshotAt ?? 0.7)) { [weak self] in
                guard let self, let png = self.view.snapshotPNG() else { return }
                try? png.write(to: URL(fileURLWithPath: path))
                Log.write("snapshot written")
            }
        }
        if let audio = options.audioFile {
            hints = vocabularyHints()
            speech.contextualStrings = hints ?? []
            Log.write("transcribing \(audio); \(tracker.tokens.count) tokens; hints: \(hints ?? [])")
            actions?.trackingStarted(cursor: tracker.cursor)
            speech.transcribeFile(URL(fileURLWithPath: audio), realtime: options.audioRealtime) { [weak self] error in
                guard let self else { return }
                Log.write("DONE cursor=\(self.tracker.cursor)/\(self.tracker.tokens.count) error=\(error ?? "none")")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
            }
        }
        if let seconds = options.exitAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { NSApp.terminate(nil) }
        }
    }

    // MARK: Welcome

    private static let welcomeScript = """
    # Script Reader

    Welcome to Script Reader. This window floats above everything on your screen, and it is left out of screen recordings.

    [\u{2303}\u{2325}\u{2318}L starts and pauses listening. Lines in brackets like this one are cues for you, and are never tracked.]

    Click the microphone below, then read this out loud. The words you have already said fade away, and the next word lights up, so you always know exactly where you are.

    If you go off script for a moment, nothing happens. Come back, and the highlight picks you up again. If you fluff a line, just say it again from the start of the sentence.

    To load your own script, drop a file onto this window, or copy the text and press the clipboard button. Plain text, Markdown, Word documents, and script.json files all work.
    """
}
