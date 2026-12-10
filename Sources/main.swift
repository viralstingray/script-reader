import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let options = LaunchOptions.parse(CommandLine.arguments)
    private var controller: PrompterController?
    private var recording: RecordingCoordinator?
    private var studio: StudioController?
    private var bridge: BrowserBridge?
    private var actions: ActionCenter?
    private var pendingFile: URL?

    private enum Tag: Int {
        case record = 1, panel, listen, folder, pause, modeCamera = 10, modeScreen, modeBoth
        case layoutFull = 20, layoutBubble, layoutHidden
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = PrompterController(options: options)
        let recording = RecordingCoordinator(
            persist: !options.isDebug,
            mode: options.mode.flatMap(RecordingMode.init(rawValue:)),
            outputOverride: options.outputPath.map { URL(fileURLWithPath: $0) },
            countdown: options.countdown ?? (options.isDebug ? 0 : nil),
            bubbleTestColor: options.bubbleTest ? NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1) : nil,
            cameraLayout: options.cameraLayout.flatMap(CameraLayout.init(rawValue:)))
        let studio = StudioController(recording: recording)
        self.controller = controller
        self.recording = recording
        self.studio = studio

        controller.onToggleRecording = { [weak recording] in recording?.toggle() }
        controller.onTogglePause = { [weak recording] in recording?.togglePause() }
        controller.onToggleCameraFull = { [weak recording] in recording?.toggleCameraFull() }
        controller.onToggleCameraShown = { [weak recording] in recording?.toggleCameraShown() }
        controller.onScriptChanged = { [weak studio] in studio?.refresh() }
        controller.onVisibilityChanged = { [weak studio] in studio?.refresh() }

        recording.toast = { [weak controller] text, seconds in controller?.toast(text, seconds: seconds) }
        recording.setPanelShareable = { [weak controller] shareable in controller?.setTemporarilyShareable(shareable) }
        recording.studioIsVisible = { [weak studio] in studio?.isVisible ?? false }
        recording.setStudioVisible = { [weak studio] visible in
            if visible { studio?.show() } else { studio?.hide() }
        }
        recording.onDevicesChanged = { [weak studio] in studio?.reloadDevices() }
        recording.observe { [weak controller, weak recording, weak studio] in
            guard let recording else { return }
            controller?.setRecordingBadge(recording.phase == .recording, paused: recording.isPaused,
                                          elapsed: RecordingCoordinator.clock(recording.elapsed))
            controller?.setCameraLayout(recording.mode == .both ? recording.cameraLayout : nil)
            studio?.refresh()
        }

        studio.onOpenScript = { [weak controller] in controller?.chooseFile() }
        studio.onPasteScript = { [weak controller] in controller?.pasteScript() }
        studio.onTogglePanel = { [weak controller] in controller?.toggleVisible() }
        studio.panelIsVisible = { [weak controller] in controller?.isPanelVisible ?? false }
        studio.scriptSummary = { [weak controller] in controller?.scriptSummary ?? "none" }

        if options.isDebug { recording.setDisplay(CGMainDisplayID()) }      // self-tests always record the main display
        wireActions(controller: controller, recording: recording, studio: studio)
        buildMenu()
        controller.registerHotKeys()
        controller.show()
        if let pendingFile { controller.openFile(pendingFile) }
        if options.noStudio {
            recording.refreshCamera()
        } else {
            studio.show(activate: false)
        }
        runDebugHooks()
    }

    /// Action cues: the browser bridge, the runner that posts events, and the centre that decides
    /// what fires. They are off at every launch (the `--actions` self-test flag aside).
    private func wireActions(controller: PrompterController, recording: RecordingCoordinator, studio: StudioController) {
        let bridge = BrowserBridge()
        let host = ActionRunner.Host(
            setPanelPassThrough: { [weak controller, weak recording] on in
                controller?.setActionPassThrough(on)
                recording?.setCameraPassThrough(on)     // a camera that fills the screen lets the pointer through too
            },
            obstructions: { [weak recording, weak studio] in
                var list: [(name: String, frame: CGRect)] = []
                if let frame = recording?.bubbleFrame { list.append((name: "the camera bubble", frame: ActionCenter.globalRect(frame))) }
                if let studio, studio.isInTheWay { list.append((name: "the Studio window", frame: ActionCenter.globalRect(studio.window.frame))) }
                return list
            },
            displayOrigin: { [weak recording] in
                // Not `targetScreen`, which follows the pointer: the pointer is what these commands move.
                let frame = (recording?.actionScreen ?? NSScreen.screens.first)?.frame ?? .zero
                return ActionCenter.globalRect(frame).origin
            },
            warn: { [weak controller] text in controller?.toast(text, seconds: 6) })
        let runner = ActionRunner(bridge: bridge, host: host)
        runner.giveUpKeyboard = { [weak controller, weak recording] in
            controller?.releaseKeyboard()
            // The Studio (or a sheet, or the menu bar) has it: go back to the app that was in front before.
            if NSApp.isActive { recording?.activateLastOtherApp() }
        }
        let actions = ActionCenter(runner: runner, bridge: bridge, options: options)
        self.bridge = bridge
        self.actions = actions

        actions.toast = { [weak controller] text, seconds in controller?.toast(text, seconds: seconds) }
        actions.setPanelPassThrough = { [weak controller] on in controller?.setArmedPassThrough(on) }
        actions.observe { [weak studio] in studio?.refresh() }
        controller.actions = actions
        studio.actions = actions

        recording.recordPointer = { [weak actions] in actions?.settings.recordPointer ?? true }
        recording.onTakeStarted = { [weak actions] url, date in actions?.takeStarted(url: url, at: date) }
        recording.onTakeFinished = { [weak actions, weak controller] url in
            actions?.takeFinished(url: url)
            controller?.recordingEnded()
        }
        recording.onTakePaused = { [weak actions, weak controller] date in
            actions?.takePaused(at: date)
            controller?.recordingPaused(true)
        }
        recording.onTakeResumed = { [weak actions, weak controller] date in
            actions?.takeResumed(at: date)
            controller?.recordingPaused(false)
        }

        // Self-tests only: armed from the first moment, so a recorded file can drive the cues.
        let mode = options.actionsMode.flatMap(ActionCenter.Mode.init(rawValue:)) ?? (options.fireAll != nil ? .dry : nil)
        if let mode { actions.arm(mode) }
    }

    /// `open -a "Script Reader" my-script.md`, or a file dropped on the app icon.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard !options.isDebug, let url = urls.first else { return }
        if let controller {
            controller.openFile(url)
            controller.reveal()
        } else {
            pendingFile = url
        }
    }

    /// Clicking the Dock icon brings back the Studio and the script panel.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        controller?.reveal()
        if recording?.phase != .recording { studio?.show() }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Let an in-progress recording finish writing its file before quitting.
    ///
    /// Quitting is cancelled and asked for again once the file is closed, rather than deferred:
    /// a deferred quit parks the app in a nested run loop, where the callbacks that close the
    /// file may never be delivered.
    ///
    /// Action cues go first, the same way: they are disarmed, and a command that is in the middle of
    /// a key press or a click gets a moment (200 ms at most) to let the key or the button go.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let actions, actions.stopForQuit({ NSApp.terminate(nil) }) {
            return .terminateCancel
        }
        guard let recording, recording.finishBeforeQuit({ NSApp.terminate(nil) }) else {
            return .terminateNow
        }
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutDown()
        recording?.shutDown()
    }

    // MARK: Menu bar

    private func buildMenu() {
        let main = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            let menu = NSMenu(title: title)
            item.submenu = menu
            main.addItem(item)
            return menu
        }
        @discardableResult
        func add(_ menu: NSMenu, _ title: String, _ action: Selector?, _ key: String = "",
                 _ modifiers: NSEvent.ModifierFlags = .command, mine: Bool = true, tag: Tag? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            if mine { item.target = self }
            if let tag { item.tag = tag.rawValue }
            menu.addItem(item)
            return item
        }

        let app = menu("Script Reader")
        add(app, "About Script Reader", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), mine: false)
        app.addItem(.separator())
        add(app, "Hide Script Reader", #selector(NSApplication.hide(_:)), "h", mine: false)
        add(app, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option], mine: false)
        add(app, "Show All", #selector(NSApplication.unhideAllApplications(_:)), mine: false)
        app.addItem(.separator())
        add(app, "Quit Script Reader", #selector(NSApplication.terminate(_:)), "q", mine: false)

        let file = menu("File")
        add(file, "Open Script\u{2026}", #selector(openScript), "o")
        add(file, "Paste Script", #selector(pasteScript), "v", [.command, .shift])
        file.addItem(.separator())
        add(file, "Start Recording", #selector(toggleRecording), "r", tag: .record)
        add(file, "Pause Recording", #selector(togglePause), tag: .pause)
        add(file, "Record Camera", #selector(pickMode(_:)), "1", tag: .modeCamera)
        add(file, "Record Screen", #selector(pickMode(_:)), "2", tag: .modeScreen)
        add(file, "Record Screen + Camera", #selector(pickMode(_:)), "3", tag: .modeBoth)
        file.addItem(.separator())
        add(file, "Show Last Take in Finder", #selector(showRecordings), "r", [.command, .shift])
        add(file, "Choose Recordings Folder\u{2026}", #selector(chooseFolder), tag: .folder)

        let edit = menu("Edit")
        add(edit, "Undo", Selector(("undo:")), "z", mine: false)
        add(edit, "Redo", Selector(("redo:")), "z", [.command, .shift], mine: false)
        edit.addItem(.separator())
        add(edit, "Cut", #selector(NSText.cut(_:)), "x", mine: false)
        add(edit, "Copy", #selector(NSText.copy(_:)), "c", mine: false)
        add(edit, "Paste", #selector(NSText.paste(_:)), "v", mine: false)
        add(edit, "Select All", #selector(NSText.selectAll(_:)), "a", mine: false)

        let view = menu("View")
        add(view, "Hide Script Panel", #selector(togglePanel), "p", [.command, .shift], tag: .panel)
        add(view, "Start Voice Tracking", #selector(toggleListening), "l", tag: .listen)
        view.addItem(.separator())
        add(view, "Bigger Text", #selector(biggerText), "+")
        add(view, "Smaller Text", #selector(smallerText), "-")
        view.addItem(.separator())
        // Screen + Camera recordings; these also work in the middle of a take.
        add(view, "Camera Fills the Screen", #selector(pickLayout(_:)), tag: .layoutFull)
        add(view, "Camera as a Bubble", #selector(pickLayout(_:)), tag: .layoutBubble)
        add(view, "Camera Hidden", #selector(pickLayout(_:)), tag: .layoutHidden)

        let window = menu("Window")
        add(window, "Studio", #selector(showStudio), "0")
        add(window, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m", mine: false)
        add(window, "Close", #selector(NSWindow.performClose(_:)), "w", mine: false)

        let help = menu("Help")
        add(help, "Keyboard Shortcuts", #selector(showShortcuts), "/")

        NSApp.mainMenu = main
        NSApp.windowsMenu = window
        NSApp.helpMenu = help
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let recording, let tag = Tag(rawValue: item.tag) else { return true }
        switch tag {
        case .record:
            switch recording.phase {
            case .idle: item.title = "Start Recording"
            case .preparing, .countdown: item.title = "Cancel Recording"
            case .recording: item.title = "Stop Recording"
            case .starting, .finishing:
                item.title = "Stop Recording"
                return false
            }
        case .pause:
            item.title = recording.isPaused ? "Resume Recording" : "Pause Recording"
            return recording.canPause
        case .layoutFull, .layoutBubble, .layoutHidden:
            item.state = recording.mode == .both && Self.layout(for: tag) == recording.cameraLayout ? .on : .off
            return recording.mode == .both
        case .panel:
            item.title = controller?.isPanelVisible == true ? "Hide Script Panel" : "Show Script Panel"
        case .folder:
            return recording.isIdle
        case .listen:
            item.title = controller?.isListening == true ? "Pause Voice Tracking" : "Start Voice Tracking"
        case .modeCamera, .modeScreen, .modeBoth:
            item.state = Self.mode(for: tag) == recording.mode ? .on : .off
            return recording.isIdle
        }
        return true
    }

    private static func mode(for tag: Tag) -> RecordingMode {
        switch tag {
        case .modeCamera: return .camera
        case .modeBoth: return .both
        default: return .screen
        }
    }

    private static func layout(for tag: Tag) -> CameraLayout {
        switch tag {
        case .layoutFull: return .full
        case .layoutHidden: return .hidden
        default: return .bubble
        }
    }

    @objc private func togglePause() { recording?.togglePause() }

    @objc private func pickLayout(_ sender: NSMenuItem) {
        guard let tag = Tag(rawValue: sender.tag) else { return }
        recording?.setCameraLayout(Self.layout(for: tag))
    }

    @objc private func openScript() { controller?.chooseFile() }
    @objc private func pasteScript() { controller?.pasteScript() }
    @objc private func toggleRecording() { recording?.toggle() }
    @objc private func togglePanel() { controller?.toggleVisible() }
    @objc private func toggleListening() { controller?.toggleListening() }
    @objc private func biggerText() { controller?.adjustFont(2) }
    @objc private func smallerText() { controller?.adjustFont(-2) }
    @objc private func showStudio() { studio?.show() }
    @objc private func showRecordings() { studio?.revealLast() }

    @objc private func pickMode(_ sender: NSMenuItem) {
        guard let tag = Tag(rawValue: sender.tag) else { return }
        recording?.setMode(Self.mode(for: tag))
        studio?.show()
    }

    @objc private func chooseFolder() {
        guard let recording, recording.isIdle else { return }
        let open = NSOpenPanel()
        open.title = "Where should recordings be saved?"
        open.message = "Long recordings are large. An external drive works too."
        open.prompt = "Save Recordings Here"
        open.canChooseFiles = false
        open.canChooseDirectories = true
        open.canCreateDirectories = true
        open.directoryURL = recording.folder
        NSApp.activate(ignoringOtherApps: true)
        open.begin { [weak recording] response in
            guard response == .OK, let url = open.url else { return }
            recording?.setFolder(url)
        }
    }

    @objc private func showShortcuts() {
        let alert = NSAlert()
        alert.messageText = "Shortcuts that work from any app"
        alert.informativeText = """
        \u{2303}\u{2325}\u{2318}S   start / stop recording
        \u{2303}\u{2325}\u{2318}P   pause / carry on recording
        \u{2303}\u{2325}\u{2318}F   camera fills the screen / back to the bubble
        \u{2303}\u{2325}\u{2318}C   camera out of / into the picture
        \u{2303}\u{2325}\u{2318}L   start / pause voice tracking
        \u{2303}\u{2325}\u{2318}\u{2191} \u{2193}   previous / next sentence
        \u{2303}\u{2325}\u{2318}R   back to the top of the script
        \u{2303}\u{2325}\u{2318}H   hide / show the script panel
        \u{2303}\u{2325}\u{2318}T   click-through (clicks pass to the app underneath)
        \u{2303}\u{2325}\u{2318}A   arm / disarm action cues (also the emergency stop)
        \u{2303}\u{2325}\u{2318}\u{2192}   run the next action cue by hand

        The two camera shortcuts are for Screen + Camera recordings and work in the middle of a take.
        While recording, the red timer in the menu bar also stops it.
        """
        alert.runModal()
    }

    // MARK: Self-test hooks

    private func runDebugHooks() {
        guard let recording, let studio else { return }
        if let seconds = options.recordSeconds {
            var scheduled = false
            // `--during "2=pause,4=resume,5=bubble"`: seconds into the take, then pause, resume, or a camera layout.
            let steps: [(Double, String)] = (options.during ?? "").split(separator: ",").compactMap { step in
                let pair = step.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard pair.count == 2, let at = Double(pair[0]) else { return nil }
                return (at, pair[1])
            }
            recording.observe { [weak recording] in
                guard let recording, !scheduled, recording.phase == .recording else { return }
                scheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { recording.stop() }
                for (at, what) in steps {
                    DispatchQueue.main.asyncAfter(deadline: .now() + at) {
                        Log.write("DURING \(what)")
                        switch what {
                        case "pause": if !recording.isPaused { recording.togglePause() }
                        case "resume": if recording.isPaused { recording.togglePause() }
                        default: if let layout = CameraLayout(rawValue: what) { recording.setCameraLayout(layout) }
                        }
                    }
                }
            }
            recording.onFinished = { url in
                Log.write("RECORDED \(url?.path ?? "nothing")")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { NSApp.terminate(nil) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { recording.toggle() }
        }
        if let path = options.studioSnapshotPath {
            DispatchQueue.main.asyncAfter(deadline: .now() + (options.snapshotAt ?? 2.0)) {
                guard let png = studio.snapshotPNG() else { return }
                try? png.write(to: URL(fileURLWithPath: path))
                Log.write("studio snapshot written")
            }
        }
        if let gap = options.fireAll, let actions {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                actions.fireAll(gap: gap) { _, failed in
                    // Give the page a moment to act on the last click before its title is read.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.finishFireAll(failed: failed) }
                }
            }
        }
    }

    private func finishFireAll(failed: Int) {
        var passed = failed == 0
        if let expected = options.expectTitle {
            if actions?.mode != .live {
                Log.write("TITLE not read (dry run)")       // a dry run clicked nothing and must not touch the browser
            } else {
                switch bridge?.frontTabTitle() {
                case .success(let title):
                    Log.write("TITLE \(title)")
                    if title.contains(expected) {
                        Log.write("PASS")
                    } else {
                        Log.write("FAIL expected \(expected)")
                        passed = false
                    }
                case .failure(let failure):
                    Log.write("TITLE unreadable: \(failure.message)")
                    Log.write("FAIL expected \(expected)")
                    passed = false
                case nil:
                    passed = false
                }
            }
        }
        if passed {
            NSApp.terminate(nil)
        } else {
            controller?.shutDown()
            recording?.shutDown()
            exit(1)
        }
    }
}

// `--lint --script <file>`: say what every cue would do, without starting the app.
do {
    let options = LaunchOptions.parse(CommandLine.arguments)
    if options.lint {
        guard let path = options.scriptPath else {
            FileHandle.standardError.write(Data("usage: ScriptReader --lint --script <file>\n".utf8))
            exit(1)
        }
        guard let text = PrompterController.readText(URL(fileURLWithPath: path)) else {
            FileHandle.standardError.write(Data("can't read \(path) as text\n".utf8))
            exit(1)
        }
        let report = CueReport.lint(ScriptParser.parse(text, showCues: true))
        print(report.text)
        exit(report.broken > 0 ? 1 : 0)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
