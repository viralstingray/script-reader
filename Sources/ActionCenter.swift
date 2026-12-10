import AppKit

/// How one cue is drawn in the script panel. One entry per `Script.cues` element.
enum CueVisual: Equatable {
    case note       // a plain stage direction
    case broken     // its commands did not parse: it never runs
    case idle       // an action cue while actions are off
    case pending    // armed, waiting for the reader to reach it
    case running
    case done
    case failed
    case skipped    // behind the cursor after a manual move: it will not fire
}

/// The settings behind action cues. Normal runs read them from the app's saved settings every
/// time they are needed, so a `defaults write` takes effect at the next arming or recording;
/// self-test runs use the defaults plus their launch flags and never touch saved settings.
struct ActionSettings {
    var lead = 1                                            // actionLeadWords, 0...5
    var pointerSpeed = 1.0                                  // pointerSpeed
    var pointerStyle = ActionRunner.PointerStyle.glide      // pointerStyle: glide | instant
    var recordPointer = true                                // recordPointer
    var findTimeout = 3.0                                   // actionFindTimeout
    var verifyPointer = true                                // verifyPointer

    static func current(_ options: LaunchOptions) -> ActionSettings {
        var settings = ActionSettings()
        if options.isDebug {
            if let lead = options.lead { settings.lead = lead }
            if let style = options.pointerStyle.flatMap(ActionRunner.PointerStyle.init(rawValue:)) { settings.pointerStyle = style }
            if let speed = options.pointerSpeed { settings.pointerSpeed = speed }
            if options.noRecordPointer { settings.recordPointer = false }
        } else {
            let defaults = UserDefaults.standard
            func number(_ key: String) -> Double? { (defaults.object(forKey: key) as? NSNumber)?.doubleValue }
            if let lead = number("actionLeadWords") { settings.lead = Int(lead) }
            if let speed = number("pointerSpeed") { settings.pointerSpeed = speed }
            if let style = defaults.string(forKey: "pointerStyle").flatMap(ActionRunner.PointerStyle.init(rawValue:)) {
                settings.pointerStyle = style
            }
            if let record = defaults.object(forKey: "recordPointer") as? Bool { settings.recordPointer = record }
            if let timeout = number("actionFindTimeout") { settings.findTimeout = timeout }
            if let verify = defaults.object(forKey: "verifyPointer") as? Bool { settings.verifyPointer = verify }
        }
        settings.lead = max(0, min(5, settings.lead))
        settings.pointerSpeed = max(0.1, min(5, settings.pointerSpeed))
        settings.findTimeout = max(0.2, min(30, settings.findTimeout))
        return settings
    }
}

/// Joins the script's action cues to the app: arming, deciding what fires as the cursor moves,
/// the queue the commands run on, the log, and `<take>.events.json`.
///
/// Main thread only, except where noted. Commands run one at a time on a private serial queue.
final class ActionCenter {
    enum Mode: String {
        case live       // commands really run
        case dry        // commands are only logged
    }

    /// What the Studio shows before a take. Cached: see `refreshReadiness`.
    struct Readiness {
        enum Mark { case yes, no, unknown }
        struct Line {
            var mark: Mark
            var text: String
        }
        var accessibility = Line(mark: .unknown, text: "Accessibility: not checked yet")
        var automation = Line(mark: .unknown, text: "Browser automation: not checked yet")
        var javascript = Line(mark: .unknown, text: "JavaScript from Apple Events: not checked yet")
        var cues = Line(mark: .unknown, text: "No cues")

        var lines: [Line] { [accessibility, automation, javascript, cues] }
    }

    enum CueResult {
        case done, failed, cancelled
    }

    private enum Run {
        case queued, running, done, failed
    }

    // Supplied by the app.
    var toast: ((String, TimeInterval) -> Void)?
    /// True while nothing may fire whatever the cursor does (the script editor is open).
    var isBlocked: () -> Bool = { false }
    /// true while actions are armed for real: the script panel lets the mouse through all that time.
    var setPanelPassThrough: ((Bool) -> Void)?

    private(set) var armed = false
    private(set) var mode = Mode.live
    private(set) var cues: [ScriptCue] = []
    private(set) var readiness = Readiness()

    private let runner: ActionRunner
    private let bridge: BrowserBridge
    private let options: LaunchOptions
    private let queue = DispatchQueue(label: "scriptreader.actions", qos: .userInteractive)
    private let generation = Generation()
    private let takes = TakeLog()

    private var firing = CueFiring(cues: [], lead: 1)
    private var runs: [Int: Run] = [:]              // cue index -> what became of it since arming
    private var cursor = 0
    private var holdToken = 0
    private var readinessToken = 0
    private var takeToken = 0
    private var waitedForQuit = false
    private var inFlight = 0                        // cues handed to the action queue that have not come back
    private var browserChecked = false              // the readiness list holds an answer from the browser
    private var observers: [() -> Void] = []

    init(runner: ActionRunner, bridge: BrowserBridge, options: LaunchOptions) {
        self.runner = runner
        self.bridge = bridge
        self.options = options
    }

    func observe(_ block: @escaping () -> Void) {
        observers.append(block)
    }

    private func changed() {
        observers.forEach { $0() }
    }

    private func say(_ text: String, _ seconds: TimeInterval = 4) {
        toast?(text, seconds)
    }

    // MARK: What the UI reads

    var settings: ActionSettings { ActionSettings.current(options) }

    /// The script was written with commands somewhere (runnable or broken).
    var hasActionCues: Bool { cues.contains { $0.isAction } }
    var summary: String { CueReport.summary(cues) }

    private var needsBrowser: Bool {
        cues.contains { $0.isRunnable && $0.commands.contains { $0.needsBrowser } }
    }

    var cueVisuals: [CueVisual] {
        cues.indices.map { index in
            let cue = cues[index]
            guard cue.isAction else { return .note }
            guard cue.isRunnable else { return .broken }
            switch runs[index] {
            case .running: return .running
            case .done: return .done
            case .failed: return .failed
            case .queued: return armed ? .pending : .idle
            case nil: break
            }
            guard armed, index < firing.states.count else { return .idle }
            // Fired with nothing to show for it: it was cut short by a disarm. It will not run again.
            return firing.states[index] == .armed || firing.states[index] == .held ? .pending : .skipped
        }
    }

    // MARK: The script

    /// A new parse of the script. Returns true when this disarmed the actions.
    @discardableResult
    func setScript(cues new: [ScriptCue], cursor: Int, textChanged: Bool) -> Bool {
        self.cursor = cursor
        if !textChanged, new.count == cues.count {
            // Cues were shown or hidden: only their place in the display moved. Anchors are the
            // same either way, and what has already fired must stay fired.
            cues = new
            changed()
            return false
        }
        // A script is a macro someone else may have written: a new one never starts out armed.
        let disarmed = armed && textChanged
        if disarmed { disarm(reason: "script changed", toast: "Actions off: the script changed") }
        cues = new
        firing = CueFiring(cues: new, lead: settings.lead)
        firing.resync(cursor: cursor)
        runs.removeAll()
        holdToken += 1
        // The parse is all a new script needs: the browser is asked nothing until arming or the Studio.
        refreshReadiness(probe: false)
        return disarmed
    }

    // MARK: Cursor moves

    /// Voice tracking has begun (or a recorded file has started to play through the recogniser).
    func trackingStarted(cursor: Int) {
        self.cursor = cursor
        guard armed, !isBlocked() else { return }
        let fire = firing.trackingStarted(cursor: cursor)
        guard !fire.isEmpty else { return }
        fire.forEach { enqueue($0) }
        changed()
    }

    /// Voice tracking paused. Cues waiting on a jump to be confirmed will not fire behind the reader's back.
    func trackingStopped() {
        guard armed, firing.isHolding else { return }
        holdToken += 1
        // Armed again, not passed: they fire when the reader carries on. Nothing that fired is touched.
        firing.dropHolds()
        Log.write("HOLD dropped: tracking paused")
        changed()
    }

    /// The tracker moved the cursor by voice.
    func voiceMoved(from old: Int, to new: Int) {
        cursor = new
        guard armed else { return }
        guard !isBlocked() else {
            // Not a manual move: what the cursor went past is passed over, what has fired stays fired.
            holdToken += 1
            firing.resyncKeepingFired(cursor: new)
            changed()
            return
        }
        let result = firing.voiceMoved(from: old, to: new)
        if result.startedHold {
            Log.write("HOLD cues \(numbers(where: .held))")
            holdToken += 1
            let token = holdToken
            DispatchQueue.main.asyncAfter(deadline: .now() + CueFiring.holdSeconds) { [weak self] in
                guard let self, self.armed, self.holdToken == token else { return }
                self.releaseHeld()
            }
        }
        result.fire.forEach { enqueue($0) }
        if result.startedHold || !result.fire.isEmpty { changed() }
    }

    private func releaseHeld() {
        let held = firing.states.indices.filter { firing.states[$0] == .held }
        let fire = firing.releaseHeld(cursor: cursor)
        let rearmed = held.filter { !fire.contains($0) }
        Log.write("RELEASE fired \(fire.map { $0 + 1 }) rearmed \(rearmed.map { $0 + 1 })")
        fire.forEach { enqueue($0) }
        changed()
    }

    /// A click on a word, previous / next sentence, restart: nothing fires, cues behind the cursor
    /// are passed over and the rest wait again. This (and a change to the script's text) is the only
    /// thing that lets a cue that has fired fire again, so it counts while the actions are off too.
    func manualMoved(to cursor: Int) {
        self.cursor = cursor
        holdToken += 1
        firing.resync(cursor: cursor)
        for index in firing.states.indices where firing.states[index] == .armed { runs[index] = nil }
        changed()
    }

    private func numbers(where state: CueFiring.State) -> [Int] {
        firing.states.indices.filter { firing.states[$0] == state }.map { $0 + 1 }
    }

    // MARK: Arming

    func toggle() {
        if armed {
            turnedOffByHand = true
            disarm(reason: "user", toast: "Actions off")
        } else {
            arm(.live)
        }
    }

    /// Actions are off at every launch and are never armed by loading a script.
    @discardableResult
    func arm(_ newMode: Mode = .live) -> Bool {
        guard !armed else { return true }
        let runnable = cues.filter { $0.isRunnable }.count
        guard runnable > 0 else {
            say(hasActionCues ? "No cue in this script can run: \(summary)" : "This script has no action cues: write [note -> key right]", 5)
            return false
        }
        if newMode == .live, !ActionRunner.canPostEvents(prompt: false) {
            // Without the permission macOS drops every key press and click without a word.
            _ = ActionRunner.canPostEvents(prompt: true)
            Log.write("arming refused: Accessibility is not granted")
            say("Actions need Accessibility: allow Script Reader in System Settings \u{203A} Privacy & Security \u{203A} Accessibility, then arm again", 10)
            refreshReadiness(probe: false)
            return false
        }
        let settings = self.settings
        var runnerSettings = ActionRunner.Settings()
        runnerSettings.pointerStyle = settings.pointerStyle
        runnerSettings.pointerSpeed = settings.pointerSpeed
        runnerSettings.findTimeout = settings.findTimeout
        runnerSettings.verifyPointer = settings.verifyPointer
        runner.settings = runnerSettings

        // Cues already behind the cursor are passed over, so nothing fires in a burst, and a cue that
        // has fired since the last manual move or script change stays fired: arming twice must not
        // advance a slide twice.
        firing.setLead(settings.lead)
        firing.resyncKeepingFired(cursor: cursor)
        runs = runs.filter { entry in
            entry.key < firing.states.count && firing.states[entry.key] == .fired && (entry.value == .done || entry.value == .failed)
        }
        holdToken += 1
        mode = newMode
        armed = true
        turnedOffByHand = false
        Log.write("ARMED mode=\(newMode.rawValue)")
        if newMode == .live {
            // (The panel lets the mouse through only while a pointer command runs.)
            holdPassThrough()
            // Key presses go to whatever has the keyboard, and that must not be this app.
            if runner.holdsKeyboard() { runner.giveUpKeyboard() }
        }
        let waiting = firing.states.filter { $0 == .armed }.count
        let broken = cues.filter { $0.isAction && !$0.isRunnable }.count
        var text = newMode == .dry ? "Actions armed (dry run: logged only)" : "Actions armed"
        text += " \u{00B7} \(waiting) of \(runnable) cue\(runnable == 1 ? "" : "s") ahead"
        if broken > 0 { text += " \u{00B7} \(broken) broken" }
        if newMode == .live {
            say(text + " \u{00B7} the panel ignores the mouse while armed \u{00B7} \u{2303}\u{2325}\u{2318}A turns them off", 7)
        } else {
            say(text + " \u{00B7} \u{2303}\u{2325}\u{2318}A turns them off", 5)
        }
        changed()
        // A dry run never touches the browser, so it has nothing to ask for (refreshReadiness sees to that).
        refreshReadiness(ask: newMode == .live, warn: newMode == .live)
        return true
    }

    /// The emergency stop: whatever is queued is dropped and a pointer move in progress ends at once.
    func disarm(reason: String, toast text: String? = nil) {
        guard armed else { return }
        generation.bump()
        holdToken += 1
        firing.dropHolds()
        armed = false
        holdPassThrough()
        runs = runs.filter { $0.value == .done || $0.value == .failed }      // what ran stays on show
        Log.write("DISARMED \(reason)")
        if let text { say(text) }
        changed()
    }

    /// Quitting: disarms, and when a command is still letting go of a key or a mouse button, returns
    /// true and calls `done` once it has (or after 200 ms, whichever comes first). Never blocks: the
    /// action queue calls into the main thread, so waiting on it from here would deadlock.
    func stopForQuit(_ done: @escaping () -> Void) -> Bool {
        disarm(reason: "quitting")
        guard inFlight > 0, !waitedForQuit else { return false }
        waitedForQuit = true            // once: `done` asks to quit again, and that time nothing holds it up
        let deadline = ProcessInfo.processInfo.systemUptime + 0.2
        func poll() {
            if inFlight == 0 || ProcessInfo.processInfo.systemUptime >= deadline {
                done()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { poll() }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { poll() }
        return true
    }

    // MARK: Firing

    /// Runs the next cue that has not fired, without moving the cursor.
    func fireNext() {
        guard armed else {
            say("Arm actions first (\u{2303}\u{2325}\u{2318}A)")
            return
        }
        guard !isBlocked() else { return }
        guard let index = firing.takeNext() else {
            say("No action cue is left to run")
            return
        }
        // The shortcut's own modifiers are still down; a key press sent now would arrive as ⌃⌥⌘-something.
        enqueue(index, afterModifiers: true)
        changed()
    }

    /// Self-test: every cue that is still waiting, in order, each one finished before the next starts.
    func fireAll(gap: Double, done: @escaping (_ ok: Int, _ failed: Int) -> Void) {
        var ok = 0
        var failed = 0
        func next() {
            guard armed, let index = firing.takeNext() else {
                Log.write("FIRE-ALL DONE ok=\(ok) failed=\(failed)")
                done(ok, failed)
                return
            }
            enqueue(index) { result in
                if result == .done { ok += 1 } else { failed += 1 }
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0, gap)) { next() }
            }
            changed()
        }
        next()
    }

    private func enqueue(_ index: Int, afterModifiers: Bool = false, completion: ((CueResult) -> Void)? = nil) {
        guard cues.indices.contains(index) else {
            completion?(.cancelled)
            return
        }
        let commands = cues[index].commands
        let number = index + 1
        if mode == .dry {
            for command in commands {
                Log.write("FIRE cue \(number): \(command.summary)")
                // A rehearsal during a recording is still written to the take's events.json.
                takes.record(began: Date(), cue: number, command: command.summary, result: "dry", duration: 0)
            }
            runs[index] = .done
            completion?(.done)
            return
        }

        runs[index] = .queued
        inFlight += 1
        let generation = self.generation
        let mine = generation.current
        let cancelled: () -> Bool = { generation.current != mine }
        let runner = self.runner
        let takes = self.takes
        queue.async { [weak self] in
            var failure: String?
            var stopped = cancelled()
            if !stopped, afterModifiers {
                Self.waitForModifiersUp(cancelled)
                stopped = cancelled()
            }
            if !stopped {
                DispatchQueue.main.async {
                    guard let self, generation.current == mine, self.runs[index] == .queued else { return }
                    self.runs[index] = .running
                    self.changed()
                }
            }
            for command in commands where !stopped && failure == nil {
                if cancelled() {
                    stopped = true
                    break
                }
                let summary = command.summary
                Log.write("FIRE cue \(number): \(summary)")
                let began = Date()
                let start = ProcessInfo.processInfo.systemUptime
                let outcome = runner.run(command, cancelled: cancelled)
                let duration = ProcessInfo.processInfo.systemUptime - start
                let result: String
                switch outcome {
                case .done:
                    Log.write("DONE cue \(number): \(summary) (\(String(format: "%.2f", duration))s)")
                    result = "ok"
                case .failed(let message):
                    Log.write("FAILED cue \(number): \(summary): \(message)")
                    result = "failed: \(message)"
                    failure = message
                case .cancelled:
                    Log.write("CANCELLED cue \(number): \(summary)")
                    result = "cancelled"
                    stopped = true
                }
                takes.record(began: began, cue: number, command: summary, result: result, duration: duration)
            }
            let wasStopped = stopped
            let message = failure
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlight -= 1
                guard generation.current == mine, !wasStopped else {
                    completion?(.cancelled)
                    return
                }
                // A manual move may have put the cue back in line while it ran: then it is waiting again.
                let waitingAgain = index < self.firing.states.count && self.firing.states[index] == .armed
                if waitingAgain {
                    self.runs[index] = nil
                } else {
                    self.runs[index] = message == nil ? .done : .failed
                }
                if let message { self.say("Cue \(number): \(message)", 7) }
                self.changed()
                completion?(message == nil ? .done : .failed)
            }
        }
    }

    /// Called on the action queue. Waits (at most a second) for ⌃, ⌥ and ⌘ to be let go.
    private static func waitForModifiersUp(_ cancelled: () -> Bool) {
        let held: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
        let deadline = ProcessInfo.processInfo.systemUptime + 1.0
        while !cancelled(), ProcessInfo.processInfo.systemUptime < deadline,
              !CGEventSource.flagsState(.hidSystemState).intersection(held).isEmpty {
            usleep(10_000)
        }
    }

    // MARK: Takes

    /// A recording has started: from now on every command that runs is written to `<take>.events.json`.
    /// The panel's buttons always work, armed or not, recording or not: it lets the mouse through only
    /// command by command, while a pointer command is on its way (ActionRunner.withPanelPassThrough).
    private var takeRunning = false
    private func holdPassThrough() { setPanelPassThrough?(false) }

    /// Set when the reader switches actions off by hand: only then does a take start without them.
    private var turnedOffByHand = false

    func takeStarted(url: URL, at date: Date) {
        // A take of a script that has action cues starts with them on: forgetting to arm ruins the take.
        if !armed, !options.isDebug, !turnedOffByHand, cues.contains(where: { $0.isRunnable }) {
            if arm(.live) { say("Actions on for this take \u{00B7} \u{2303}\u{2325}\u{2318}A turns them off", 5) }
        }
        takeRunning = true
        holdPassThrough()
        takeToken += 1
        takes.start(take: url, at: date, token: takeToken)
    }

    /// The recording is paused, or going again. Times in `<take>.events.json` are positions in the
    /// file, so the time spent paused is left out of them.
    func takePaused(at date: Date) { takes.pause(at: date) }
    func takeResumed(at date: Date) { takes.resume(at: date) }

    /// The recording is over (stopped, or it ended by itself). Actions stay on, and cues that have
    /// run stay run, so a recording can be made in several takes: stop, rest, start the next one.
    func takeFinished(url: URL?) {
        takeRunning = false
        holdPassThrough()
        Log.write("take finished; actions \(armed ? "stay armed" : "off")")
        // Behind whatever was running, so the command that was cut short is still written down.
        let token = takeToken
        queue.async { [takes] in takes.finish(token: token) }
    }

    // MARK: Readiness

    /// A dry rehearsal (the `--actions dry` flag, `--fire-all` on its own, or armed dry): nothing in
    /// it may reach the browser, not even to ask whether it would answer.
    private var isDryRun: Bool {
        if armed, mode == .dry { return true }
        if let flag = options.actionsMode { return flag == Mode.dry.rawValue }
        return options.fireAll != nil
    }

    /// Works out the Studio's readiness list again. Never on a timer: it is called when a script
    /// loads (`probe` false: the parse and Accessibility only, the browser is asked nothing), on
    /// arming, when the Studio is shown and from its Check Again button.
    ///
    /// `ask` lets macOS show its Automation prompt (arming only); `warn` toasts what is wrong.
    func refreshReadiness(ask: Bool = false, warn: Bool = false, probe: Bool = true) {
        let broken = cues.filter { $0.isAction && !$0.isRunnable }.count
        readiness.cues = Readiness.Line(mark: broken > 0 ? .no : (hasActionCues ? .yes : .unknown),
                                        text: summary.isEmpty ? "No cues" : "\(broken > 0 ? "Cues with errors" : "Cues parsed"): \(summary)")
        guard hasActionCues else {
            changed()
            return
        }
        readiness.accessibility = ActionRunner.canPostEvents(prompt: false)
            ? Readiness.Line(mark: .yes, text: "Accessibility granted")
            : Readiness.Line(mark: .no, text: "Accessibility not granted (System Settings \u{203A} Privacy & Security \u{203A} Accessibility)")
        guard needsBrowser else {
            browserChecked = false
            readiness.automation = Readiness.Line(mark: .unknown, text: "Browser automation: not needed by this script")
            readiness.javascript = Readiness.Line(mark: .unknown, text: "JavaScript from Apple Events: not needed by this script")
            changed()
            return
        }
        let unchecked = Readiness.Line(mark: .unknown, text: "JavaScript from Apple Events: not checked yet")
        if isDryRun {
            browserChecked = false
            readiness.automation = Readiness.Line(mark: .unknown, text: "Browser automation: not checked (dry run)")
            readiness.javascript = Readiness.Line(mark: .unknown, text: "JavaScript from Apple Events: not checked (dry run)")
            changed()
            return
        }
        guard probe else {
            // What the browser said last time still stands; a script that has only now come to need it has no answer yet.
            if !browserChecked {
                readiness.automation = Readiness.Line(mark: .unknown, text: "Browser automation: not checked yet")
                readiness.javascript = unchecked
            }
            changed()
            return
        }
        browserChecked = true
        readinessToken += 1         // only a new question to the browser makes an answer on its way stale
        let token = readinessToken
        guard let browser = bridge.browser() else {
            readiness.automation = Readiness.Line(mark: .unknown, text: "Browser automation: no supported browser is running")
            readiness.javascript = unchecked
            if warn { say(BrowserBridge.Failure.noBrowser.message, 7) }
            changed()
            return
        }
        changed()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // With `ask` this may sit behind the system's prompt, which is why it is not on the main thread.
            let status = BrowserBridge.automation(for: browser, ask: ask)
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.readinessToken == token else {
                    // Another check started while the system's prompt was up: it could not see the answer yet.
                    if ask { self.refreshReadiness(warn: warn) }
                    return
                }
                switch status {
                case .granted:
                    self.readiness.automation = Readiness.Line(mark: .yes, text: "Browser automation granted (\(browser.name))")
                    switch self.bridge.probe() {
                    case .success:
                        self.readiness.javascript = Readiness.Line(mark: .yes, text: "JavaScript from Apple Events is on")
                    case .failure(let failure):
                        if case .javascriptDisabled = failure {
                            self.readiness.javascript = Readiness.Line(
                                mark: .no, text: "JavaScript from Apple Events is off (\(browser.name): View \u{203A} Developer \u{203A} Allow JavaScript from Apple Events)")
                        } else {
                            self.readiness.javascript = Readiness.Line(mark: .unknown, text: "JavaScript from Apple Events: \(failure.message)")
                        }
                        if warn { self.say(failure.message, 8) }
                    }
                case .denied:
                    self.readiness.automation = Readiness.Line(
                        mark: .no, text: "Browser automation refused (System Settings \u{203A} Privacy & Security \u{203A} Automation)")
                    self.readiness.javascript = unchecked
                    if warn { self.say(BrowserBridge.Failure.automationDenied(browser.name).message, 8) }
                case .notAsked:
                    self.readiness.automation = Readiness.Line(mark: .unknown, text: "Browser automation: not asked yet (macOS asks when actions are armed)")
                    self.readiness.javascript = unchecked
                case .notRunning:
                    self.readiness.automation = Readiness.Line(mark: .unknown, text: "Browser automation: \(browser.name) is not running")
                    self.readiness.javascript = unchecked
                }
                self.changed()
            }
        }
    }

    // MARK: Geometry for ActionRunner.Host

    /// A Cocoa frame (origin bottom-left of the primary display, y up) in the global points that
    /// CGEvent uses (origin top-left of the primary display, y down).
    static func globalRect(_ frame: NSRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }
}

// MARK: - Pieces shared with the action queue

/// Bumped on every disarm. A command compares the value it started under with the current one.
private final class Generation {
    private let lock = NSLock()
    private var value = 0

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func bump() {
        lock.lock()
        value += 1
        lock.unlock()
    }
}

/// `<take name>.events.json`: one entry per command that ran while the take was being recorded.
/// The file is rewritten whole, atomically, after every command, so it is complete at any moment
/// and never exists for a take in which nothing ran. Safe from any thread.
final class TakeLog {
    private let lock = NSLock()
    private var file: URL?
    private var takeName = ""
    private var started = Date()
    private var token = 0
    private var entries: [String] = []
    private var pauses: [(from: Date, to: Date?)] = []      // when the recording was paused; `to` is nil while it still is

    func start(take: URL, at date: Date, token: Int) {
        lock.lock()
        defer { lock.unlock() }
        file = take.deletingPathExtension().appendingPathExtension("events.json")
        takeName = take.lastPathComponent
        started = date
        self.token = token
        entries = []
        pauses = []
    }

    func pause(at date: Date) {
        lock.lock()
        defer { lock.unlock() }
        guard file != nil, pauses.last.map({ $0.to != nil }) ?? true else { return }
        pauses.append((from: date, to: nil))
    }

    func resume(at date: Date) {
        lock.lock()
        defer { lock.unlock() }
        guard let last = pauses.indices.last, pauses[last].to == nil else { return }
        pauses[last].to = date
    }

    func finish(token: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard token == self.token else { return }       // a newer take has started since
        file = nil
        entries = []
        pauses = []
    }

    func record(began: Date, cue: Int, command: String, result: String, duration: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard let file else { return }
        // A position in the recording: the time spent paused before this moment is not in the file.
        let paused = pauses.reduce(0.0) { total, pause in
            total + max(0, min(pause.to ?? began, began).timeIntervalSince(pause.from))
        }
        let t = max(0, began.timeIntervalSince(started) - paused)
        entries.append("{\"t\": \(Self.number(t, 3)), \"cue\": \(cue), \"command\": \(Self.quoted(command)), "
            + "\"result\": \(Self.quoted(result)), \"duration\": \(Self.number(duration, 2))}")
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let text = "{\"take\": \(Self.quoted(takeName)), \"started\": \(Self.quoted(formatter.string(from: started))), \"events\": [\n  "
            + entries.joined(separator: ",\n  ") + "\n]}\n"
        do {
            try Data(text.utf8).write(to: file, options: .atomic)
        } catch {
            Log.write("events.json not written: \(error.localizedDescription)")
        }
    }

    private static func number(_ value: Double, _ places: Int) -> String {
        String(format: "%.\(places)f", locale: Locale(identifier: "en_US_POSIX"), value.isFinite ? value : 0)
    }

    private static func quoted(_ text: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return (try? encoder.encode(text)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }
}
