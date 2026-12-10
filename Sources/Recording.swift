import AppKit
import AVFoundation

enum RecordingMode: String, CaseIterable {
    case camera, screen, both

    var title: String {
        switch self {
        case .camera: return "Camera"
        case .screen: return "Screen"
        case .both: return "Screen + Camera"
        }
    }

    var usesCamera: Bool { self != .screen }
    var usesScreen: Bool { self != .camera }
}

/// Where the camera picture is in a Screen + Camera recording. Unlike the mode, it can be changed
/// at any moment, also in the middle of a take: all three are the same recording, the same file.
enum CameraLayout: String, CaseIterable {
    case full       // the camera fills the screen: the screen itself is not shown
    case bubble     // the screen, with the camera as a round bubble on it
    case hidden     // the screen alone; the camera stays on, ready to come back

    var title: String {
        switch self {
        case .full: return "Full Screen"
        case .bubble: return "Bubble"
        case .hidden: return "Hidden"
        }
    }
}

// MARK: - Camera bubble

/// The camera picture used in Screen + Camera recordings: a round bubble, or the whole screen. It
/// is an ordinary window sitting on the screen, and the one window of this app that the screen
/// recorder is told to keep, so what you see while recording is exactly what ends up in the video.
final class CameraBubble: NSPanel {
    static let sizes: [(name: String, diameter: CGFloat)] = [("Small", 160), ("Medium", 220), ("Large", 300)]
    /// As a bubble it floats just under the script panel.
    static let bubbleLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
    /// Filling the screen it has to cover the menu bar and its icons too. The script panel is above even that.
    static let fullLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)

    var onHide: (() -> Void)?
    var onResize: ((CGFloat) -> Void)?
    /// Asked for from the right-click menu: fill the screen (true) or go back to the bubble (false).
    var onFill: ((Bool) -> Void)?

    /// True while the picture covers a whole display instead of being the bubble.
    private(set) var fillsScreen = false
    private var restingFrame: NSRect?           // where the bubble was before it filled the screen

    private let preview: AVCaptureVideoPreviewLayer
    private let bubbleView: BubbleView

    init(session: AVCaptureSession, diameter: CGFloat, testColor: NSColor?) {
        preview = AVCaptureVideoPreviewLayer(session: session)
        let frame = NSRect(x: 0, y: 0, width: diameter, height: diameter)
        bubbleView = BubbleView(frame: frame)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)

        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        level = Self.bubbleLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true

        bubbleView.wantsLayer = true
        if let layer = bubbleView.layer {
            layer.backgroundColor = NSColor.black.cgColor
            layer.masksToBounds = true
            layer.borderWidth = 3
            layer.borderColor = NSColor(white: 1, alpha: 0.92).cgColor
            preview.videoGravity = .resizeAspectFill
            layer.addSublayer(preview)
            if let testColor {
                // Self-test stand-in for the camera picture, so a capture can be checked by colour.
                let fill = CALayer()
                fill.backgroundColor = testColor.cgColor
                layer.addSublayer(fill)
                bubbleView.extraLayer = fill
            }
        }
        bubbleView.previewLayer = preview
        bubbleView.menuProvider = { [weak self] in self?.contextMenu() }
        contentView = bubbleView

        if let screen = NSScreen.main?.visibleFrame {
            setFrameOrigin(NSPoint(x: screen.minX + 28, y: screen.minY + 28))
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    var windowID: CGWindowID? { windowNumber > 0 ? CGWindowID(windowNumber) : nil }

    func applyMirroring(_ mirrored: Bool) {
        if let connection = preview.connection, connection.isVideoMirroringSupported,
           connection.automaticallyAdjustsVideoMirroring || connection.isVideoMirrored != mirrored {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }
    }

    func show(mirrored: Bool) {
        applyMirroring(mirrored)
        // A bubble remembered on a display that has since been unplugged would be out of reach.
        let reachable = NSScreen.screens.contains { $0.frame.intersection(frame).width >= frame.width / 2 }
        if !fillsScreen, !reachable, let screen = NSScreen.main?.visibleFrame {
            setFrameOrigin(NSPoint(x: screen.minX + 28, y: screen.minY + 28))
        }
        orderFrontRegardless()
        invalidateShadow()
    }

    /// The whole of `screen` (menu bar, Dock and all), or back to the bubble where it was left.
    /// Changing shape never shows or hides the window.
    func setFillsScreen(_ fill: Bool, on screen: NSScreen?) {
        if fill, let screen {
            if !fillsScreen { restingFrame = frame }
            fillsScreen = true
            bubbleView.round = false
            hasShadow = false
            isMovableByWindowBackground = false
            level = Self.fullLevel
            if frame != screen.frame { setFrame(screen.frame, display: true) }
        } else if !fill, fillsScreen {
            fillsScreen = false
            bubbleView.round = true
            hasShadow = true
            isMovableByWindowBackground = true
            level = Self.bubbleLevel
            if ignoresMouseEvents { ignoresMouseEvents = false }
            if let restingFrame { setFrame(restingFrame, display: true) }
            invalidateShadow()
        }
    }

    func setDiameter(_ diameter: CGFloat) {
        let current = fillsScreen ? (restingFrame ?? frame) : frame
        let centre = NSPoint(x: current.midX, y: current.midY)
        let sized = NSRect(x: centre.x - diameter / 2, y: centre.y - diameter / 2, width: diameter, height: diameter)
        if fillsScreen {
            restingFrame = sized
            return
        }
        setFrame(sized, display: true)
        invalidateShadow()
    }

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
            return item
        }
        if fillsScreen {
            _ = add("Back to the Bubble  (\u{2303}\u{2325}\u{2318}F)", #selector(leaveFullScreen))
        } else {
            for (index, size) in Self.sizes.enumerated() {
                let item = add(size.name, #selector(pickSize(_:)))
                item.tag = index
                item.state = abs(frame.width - size.diameter) < 1 ? .on : .off
            }
            menu.addItem(.separator())
            _ = add("Fill the Screen  (\u{2303}\u{2325}\u{2318}F)", #selector(enterFullScreen))
        }
        _ = add("Hide the Camera  (\u{2303}\u{2325}\u{2318}C)", #selector(hideBubble))
        return menu
    }

    @objc private func pickSize(_ sender: NSMenuItem) {
        let diameter = Self.sizes[sender.tag].diameter
        setDiameter(diameter)
        onResize?(diameter)
    }

    @objc private func hideBubble() { onHide?() }
    @objc private func enterFullScreen() { onFill?(true) }
    @objc private func leaveFullScreen() { onFill?(false) }
}

private final class BubbleView: NSView {
    var previewLayer: CALayer?
    var extraLayer: CALayer?
    var menuProvider: (() -> NSMenu?)?
    /// A round bubble with a white rim that can be dragged about, or a plain rectangle that stays put.
    var round = true {
        didSet { needsLayout = true }
    }

    override var mouseDownCanMoveWindow: Bool { round }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = round ? bounds.width / 2 : 0
        layer?.borderWidth = round ? 3 : 0
        previewLayer?.frame = bounds
        extraLayer?.frame = bounds
        CATransaction.commit()
    }
}

// MARK: - Countdown

/// The 3-2-1 shown before a recording starts. It is gone before the first frame is captured.
final class CountdownHUD {
    private var panel: NSPanel?
    private let label = NSTextField(labelWithString: "")

    func show(_ number: Int, on screen: NSScreen?) {
        let side: CGFloat = 190
        let panel = self.panel ?? makePanel(side: side)
        self.panel = panel
        label.stringValue = "\(number)"
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(x: (side - label.frame.width) / 2, y: (side - label.frame.height) / 2))
        let area = (screen ?? NSScreen.main)?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setFrameOrigin(NSPoint(x: area.midX - side / 2, y: area.midY - side / 2))
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func makePanel(side: CGFloat) -> NSPanel {
        let frame = NSRect(x: 0, y: 0, width: side, height: side)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 3)     // above the script panel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.sharingType = .none
        panel.isReleasedWhenClosed = false
        let view = NSView(frame: frame)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor(white: 0, alpha: 0.72).cgColor
        view.layer?.cornerRadius = 40
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 110, weight: .semibold)
        label.textColor = .white
        view.addSubview(label)
        panel.contentView = view
        return panel
    }
}

// MARK: - Coordinator

/// Runs a recording from button press to saved file, in any of the three modes, and looks after
/// everything a long take needs: the Mac is kept awake, the disk is watched and the recording is
/// closed cleanly before it fills, and a dead microphone is reported while there is time to fix it.
final class RecordingCoordinator: NSObject {
    enum Phase: Equatable {
        case idle, preparing, countdown(Int), starting, recording, finishing
    }

    private enum Key {
        static let mode = "recordingMode"
        static let camera = "cameraID"
        static let microphone = "microphoneID"
        static let display = "recordDisplayID"
        static let countdown = "countdownSeconds"
        static let fps = "recordingFPS"
        static let folder = "recordingsFolder"
        static let bubble = "bubbleDiameter"
        static let mirror = "mirrorCamera"
        static let bubbleFrame = "ScriptReaderBubble"
        static let layout = "cameraLayout"
    }

    /// A recording will not start with less than this free, and stops itself when this little is left.
    static let startBelowBytes: Int64 = 2_000_000_000
    static let stopBelowBytes: Int64 = 1_000_000_000

    // State, main queue only.
    private(set) var phase: Phase = .idle
    private(set) var mode: RecordingMode
    /// Where the camera picture is in a Screen + Camera recording; see `setCameraLayout`.
    private(set) var cameraLayout: CameraLayout
    private var lastShownLayout: CameraLayout = .bubble       // what "show the camera again" goes back to
    /// The take is paused: nothing is being recorded, and `elapsed` stands still. Only ever true while recording.
    private(set) var isPaused = false
    /// A pause or a resume has been asked for and is not finished yet.
    private(set) var pauseBusy = false
    private(set) var cameraID: String?
    private(set) var microphoneID: String?
    private(set) var displayID: CGDirectDisplayID?          // nil: whichever display the pointer is on
    private(set) var folder: URL
    private(set) var cameraProblem: String?
    private(set) var cameraPermissionDenied = false
    private(set) var notice: String?                        // latest message worth showing in the Studio
    private(set) var elapsed: TimeInterval = 0
    private(set) var bytesWritten: Int64 = 0
    private(set) var freeBytes: Int64 = 0
    private(set) var lastRecording: URL?

    let camera = CameraRecorder()
    private let screen = ScreenRecorder()
    private let hud = CountdownHUD()
    private let defaults = UserDefaults.standard
    private let persist: Bool
    private let outputOverride: URL?
    private let countdownOverride: Int?
    private let bubbleTestColor: NSColor?

    private var bubble: CameraBubble?
    private var statusItem: NSStatusItem?
    private var timer: Timer?
    private var countdownTimer: Timer?
    private var noticeTimer: Timer?
    private var activity: NSObjectProtocol?
    private var startedAt: Date?
    private var pausedAt: Date?                 // when the pause that is on now began
    private var pausedTotal: TimeInterval = 0   // earlier pauses of this take, added up
    private var stopAfterPauseChange: String?   // a stop asked for while pausing or resuming; "" means no reason to report
    private var captureEnded = false            // the take's last frame has been captured (its file may still be closing)
    private var currentURL: URL?
    private var stopReason: String?
    private var stopWhenStarted: String?        // a stop asked for while still starting; "" means no reason to report
    private var warnedLowDisk = false
    private var askedCamera = false
    private var askedMicrophone = false
    private var studioHiddenForRecording = false
    private var quitContinuation: (() -> Void)?
    private var observers: [() -> Void] = []
    private var lastOtherApp: NSRunningApplication?
    private var takeOpen = false                // onTakeStarted has been called and onTakeFinished has not
    private var takeDisplay: CGDirectDisplayID? // the display the current take was started on; nil for a camera take

    // Supplied by the app.
    var toast: ((String, TimeInterval) -> Void)?
    var setPanelShareable: ((Bool) -> Void)?
    var studioIsVisible: (() -> Bool)?
    var setStudioVisible: ((Bool) -> Void)?
    var onDevicesChanged: (() -> Void)?
    var onFinished: ((URL?) -> Void)?
    /// Whether screen recordings show the pointer (the `recordPointer` setting); asked as each take starts.
    var recordPointer: (() -> Bool)?
    /// A take has begun: its file and the moment its clock started. Separate from `onFinished`,
    /// which the self-test hook owns.
    var onTakeStarted: ((URL, Date) -> Void)?
    /// The take is over: called once, the moment a stop is asked for, or when a recording ends by itself.
    var onTakeFinished: ((URL?) -> Void)?
    /// The take has been paused, or is being recorded again, at the given moment.
    var onTakePaused: ((Date) -> Void)?
    var onTakeResumed: ((Date) -> Void)?

    init(persist: Bool, mode: RecordingMode?, outputOverride: URL?, countdown: Int?, bubbleTestColor: NSColor?,
         cameraLayout: CameraLayout? = nil) {
        self.persist = persist
        self.outputOverride = outputOverride
        self.countdownOverride = countdown
        self.bubbleTestColor = bubbleTestColor
        let stored = persist ? defaults.string(forKey: Key.mode).flatMap(RecordingMode.init(rawValue:)) : nil
        self.mode = mode ?? stored ?? .screen
        let storedLayout = persist ? defaults.string(forKey: Key.layout).flatMap(CameraLayout.init(rawValue:)) : nil
        self.cameraLayout = cameraLayout ?? storedLayout ?? .bubble
        if self.cameraLayout != .hidden { lastShownLayout = self.cameraLayout }
        self.cameraID = persist ? defaults.string(forKey: Key.camera) : nil
        self.microphoneID = persist ? defaults.string(forKey: Key.microphone) : nil
        let display = persist ? defaults.integer(forKey: Key.display) : 0
        self.displayID = display > 0 ? CGDirectDisplayID(display) : nil
        if persist, let path = defaults.string(forKey: Key.folder), !path.isEmpty {
            self.folder = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            self.folder = ScreenRecorder.defaultDirectory
        }
        super.init()

        camera.onFinished = { [weak self] url, message in self?.finished(url: url, message: message) }
        screen.onFinished = { [weak self] url, message in self?.finished(url: url, message: message) }
        screen.onCaptureStopped = { [weak self] in
            guard let self, self.phase == .finishing else { return }
            self.captureEnded = true
            self.applyCamera()          // a camera that filled the screen can let go of it now
        }
        let joining: () -> Void = { [weak self] in
            guard let self, self.phase == .finishing else { return }
            self.report("Joining the parts of the recording\u{2026}", 4)
        }
        screen.onJoining = joining
        camera.onJoining = joining
        camera.onProblem = { [weak self] message in
            guard let self else { return }
            if self.phase == .recording {
                // A camera-only take reports its own ending; a screen take carries on without the camera.
                if self.mode == .both {
                    self.report("The camera stopped (\(message)) \u{2014} the screen is still recording, but the camera picture is frozen", 12)
                }
                return
            }
            self.cameraProblem = message
            self.applyCamera()
        }

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(appActivated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        let centre = NotificationCenter.default
        centre.addObserver(self, selector: #selector(devicesChanged), name: AVCaptureDevice.wasConnectedNotification, object: nil)
        centre.addObserver(self, selector: #selector(devicesChanged), name: AVCaptureDevice.wasDisconnectedNotification, object: nil)

        lastOtherApp = NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : $0 }
        freeBytes = Self.freeSpace(at: outputDirectory)
        if persist { lastRecording = Self.newestRecording(in: folder) }

        // Attaching a preview to a capture session while that session is starting on another
        // thread crashes inside AVFoundation, so every preview is attached here, before the
        // session can have been started, and only shown or hidden afterwards.
        let made = CameraBubble(session: camera.session, diameter: bubbleDiameter, testColor: bubbleTestColor)
        made.onHide = { [weak self] in self?.setCameraLayout(.hidden) }
        made.onFill = { [weak self] fill in self?.setCameraLayout(fill ? .full : .bubble) }
        made.onResize = { [weak self] diameter in
            guard let self, self.persist else { return }
            self.defaults.set(Double(diameter), forKey: Key.bubble)
        }
        if persist {
            let fresh = made.frame
            made.setFrameUsingName(Key.bubbleFrame)
            // Only ever a bubble: anything else that was remembered is not a place to come back to.
            if abs(made.frame.width - made.frame.height) > 1 || made.frame.width > 600 { made.setFrame(fresh, display: false) }
            // Remembered by hand, and only as a bubble: filling the screen must not become "where it was".
            centre.addObserver(self, selector: #selector(bubbleMoved), name: NSWindow.didMoveNotification, object: made)
            centre.addObserver(self, selector: #selector(bubbleMoved), name: NSWindow.didResizeNotification, object: made)
        }
        bubble = made
    }

    @objc private func bubbleMoved() {
        guard persist, let bubble, !bubble.fillsScreen else { return }
        bubble.saveFrame(usingName: Key.bubbleFrame)
    }

    func observe(_ block: @escaping () -> Void) {
        observers.append(block)
    }

    private func notify() {
        observers.forEach { $0() }
    }

    // MARK: Settings

    var isIdle: Bool { phase == .idle }

    /// False in self-test runs, which must not read or write the user's saved settings.
    var persistsSettings: Bool { persist }

    var countdownSeconds: Int {
        if let countdownOverride { return countdownOverride }
        return max(0, min(10, defaults.object(forKey: Key.countdown) as? Int ?? 3))
    }

    private var framesPerSecond: Int { defaults.object(forKey: Key.fps) as? Int ?? 30 }
    private var mirrorCamera: Bool { defaults.object(forKey: Key.mirror) as? Bool ?? true }
    private var bubbleDiameter: CGFloat { CGFloat(defaults.object(forKey: Key.bubble) as? Double ?? 220) }

    func setMode(_ new: RecordingMode) {
        guard isIdle, new != mode else { return }
        mode = new
        if persist { defaults.set(new.rawValue, forKey: Key.mode) }
        Log.write("mode \(new.rawValue)")
        refreshCamera()
    }

    /// Where the camera picture is in a Screen + Camera recording: filling the screen, the round bubble,
    /// or out of the picture. This is the one recording choice that also works in the middle of a take.
    func setCameraLayout(_ new: CameraLayout) {
        guard mode == .both else {
            report("The camera picture is part of Screen + Camera recordings \u{2014} choose that in the Studio first", 6)
            return
        }
        guard new != cameraLayout else { return }
        cameraLayout = new
        if new != .hidden { lastShownLayout = new }
        if persist { defaults.set(new.rawValue, forKey: Key.layout) }
        Log.write("camera layout \(new.rawValue)")
        refreshCamera()
        // Idle, a camera that will fill the screen is nowhere on it yet: say what the choice means.
        if phase == .idle, studioIsVisible?() != true {
            switch new {
            case .full: report("The camera will fill the screen when recording starts", 4)
            case .hidden: report("Camera hidden \u{2014} \u{2303}\u{2325}\u{2318}C brings it back", 4)
            case .bubble: break
            }
        }
    }

    /// Between the whole screen and the bubble (a hidden camera comes back filling the screen).
    func toggleCameraFull() {
        setCameraLayout(cameraLayout == .full ? .bubble : .full)
    }

    /// In and out of the picture; it comes back the way it was last shown.
    func toggleCameraShown() {
        setCameraLayout(cameraLayout == .hidden ? lastShownLayout : .hidden)
    }

    /// While an action cue moves the pointer, a camera that fills the screen lets the mouse through to
    /// the page behind it (the round bubble never does: a click under it is reported instead).
    func setCameraPassThrough(_ on: Bool) {
        guard let bubble else { return }
        // Only ever written when it changes: a window whose flag has been set by hand stops letting
        // clicks through its transparent corners, which the round bubble relies on.
        let wanted = on && bubble.fillsScreen
        if bubble.ignoresMouseEvents != wanted { bubble.ignoresMouseEvents = wanted }
    }

    func setCamera(_ id: String?) {
        guard isIdle else { return }
        cameraID = id
        if persist { defaults.set(id, forKey: Key.camera) }
        refreshCamera()
    }

    func setMicrophone(_ id: String?) {
        guard isIdle else { return }
        microphoneID = id
        if persist { defaults.set(id, forKey: Key.microphone) }
        refreshCamera()
    }

    func setDisplay(_ id: CGDirectDisplayID?) {
        guard isIdle else { return }
        displayID = id
        if persist { defaults.set(Int(id ?? 0), forKey: Key.display) }
        notify()
    }

    func setFolder(_ url: URL) {
        guard isIdle else { return }
        folder = url
        if persist { defaults.set(url.path, forKey: Key.folder) }
        freeBytes = Self.freeSpace(at: outputDirectory)
        lastRecording = Self.newestRecording(in: url)
        notify()
    }

    static func displays() -> [(id: CGDirectDisplayID, name: String)] {
        NSScreen.screens.compactMap { screen in
            displayNumber(screen).map { ($0, screen.localizedName) }
        }
    }

    private static func displayNumber(_ screen: NSScreen?) -> CGDirectDisplayID? {
        screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    /// The display a screen recording would capture right now.
    var targetScreen: NSScreen? {
        if let displayID, let chosen = NSScreen.screens.first(where: { Self.displayNumber($0) == displayID }) { return chosen }
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
    }

    /// The display that `click at X,Y` is measured on: while a take is open, the one that take is
    /// really recording (fixed when it started, wherever the pointer has gone since); otherwise the
    /// chosen display, or the main display when the choice is "where the pointer is".
    var actionScreen: NSScreen? {
        if takeOpen, let takeDisplay, let recorded = NSScreen.screens.first(where: { Self.displayNumber($0) == takeDisplay }) {
            return recorded
        }
        if let displayID, let chosen = NSScreen.screens.first(where: { Self.displayNumber($0) == displayID }) { return chosen }
        return NSScreen.screens.first       // the first screen is the main display, the one with the menu bar
    }

    /// Gives the keyboard back to the app that was in front before this one (a scripted key press
    /// must not land on Script Reader). Returns at once; the switch takes a moment.
    func activateLastOtherApp() {
        if let app = lastOtherApp, !app.isTerminated {
            app.activate(options: [])
        } else {
            NSApp.deactivate()
        }
    }

    private var outputDirectory: URL { outputOverride?.deletingLastPathComponent() ?? folder }

    /// Where the camera bubble is on screen (Cocoa coordinates), or nil while it is not shown as a bubble.
    var bubbleFrame: NSRect? {
        guard let bubble, bubble.isVisible, !bubble.fillsScreen else { return nil }
        return bubble.frame
    }

    // MARK: Numbers for the UI

    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        if total >= 3600 { return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60) }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func roughly(_ seconds: Double) -> String {
        if seconds >= 2 * 3600 { return "\(Int(seconds / 3600)) hours" }
        if seconds >= 3600 { return "an hour" }
        return "\(max(1, Int(seconds / 60))) min"
    }

    static func freeSpace(at url: URL) -> Int64 {
        // The folder may not exist yet; its nearest existing parent is on the same volume.
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" {
            probe = probe.deletingLastPathComponent()
        }
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // "Important usage" includes space macOS frees on demand (snapshots, cloud-backed files), as Finder does.
        return max(values?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(values?.volumeAvailableCapacity ?? 0))
    }

    static func fileSize(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
    }

    private static func newestRecording(in folder: URL) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        return files.filter { ["mp4", "mov"].contains($0.pathExtension.lowercased()) }
            .max { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da < db
            }
    }

    /// How much longer this recording can run before the disk guard stops it, at the rate so far.
    var remainingSeconds: Double? {
        guard phase == .recording, elapsed > 15, bytesWritten > 0, freeBytes > 0 else { return nil }
        let rate = Double(bytesWritten) / elapsed
        return max(0, Double(freeBytes - Self.stopBelowBytes) / rate)
    }

    // MARK: Camera

    private var cameraWanted: Bool {
        switch mode {
        case .screen: return false
        case .camera: return phase != .idle || (studioIsVisible?() ?? false)
        case .both:
            switch cameraLayout {
            case .bubble: return true
            case .full: return phase != .idle || (studioIsVisible?() ?? false)      // idle, only the Studio shows it
            case .hidden: return phase != .idle                                     // on for the whole take, ready to come back
            }
        }
    }

    /// True while a take is being counted in or recorded: the only time the camera may cover the screen.
    /// It keeps covering it until the last frame has been captured, so the screen behind is never caught.
    private var takeOnScreen: Bool {
        switch phase {
        case .countdown, .starting, .recording: return true
        case .finishing: return !captureEnded
        case .idle, .preparing: return false
        }
    }

    /// Turns the camera on or off to match the mode and what is on screen. Call when either changes.
    func refreshCamera() {
        guard phase == .idle || phase == .preparing else {
            applyCamera()       // mid-take: show or hide only, never touch the devices
            return
        }
        guard cameraWanted else {
            cameraProblem = nil
            applyCamera()
            return
        }
        bringUpCamera(announce: false, nil)
    }

    /// Self-test: the bubble is a flat colour and the real camera is never opened.
    private var cameraSimulated: Bool { bubbleTestColor != nil }

    /// True when there is a camera picture to show.
    var cameraReady: Bool { camera.hasCamera || cameraSimulated }

    /// Gets the camera authorised, configured and running; `done` hears whether it is usable.
    private func bringUpCamera(announce: Bool, _ done: ((Bool) -> Void)?) {
        if cameraSimulated {
            cameraProblem = nil
            applyCamera()
            done?(true)
            return
        }
        func fail(_ message: String) {
            cameraProblem = message
            if announce { report(message, 8) }
            applyCamera()
            done?(false)
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            cameraPermissionDenied = false
        case .notDetermined:
            guard !askedCamera else {
                done?(false)
                return
            }
            askedCamera = true
            AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
                DispatchQueue.main.async { self?.bringUpCamera(announce: announce, done) }
            }
            return
        default:
            cameraPermissionDenied = true
            fail("Camera access is off for Script Reader. Turn it on in System Settings \u{203A} Privacy & Security \u{203A} Camera.")
            return
        }
        // A camera-only recording carries its own microphone track, so settle that permission too.
        if mode == .camera, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined, !askedMicrophone {
            askedMicrophone = true
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                DispatchQueue.main.async { self?.bringUpCamera(announce: announce, done) }
            }
            return
        }
        guard !camera.isRecording, !camera.isStarting else {
            done?(true)
            return
        }
        let withMicrophone = mode == .camera && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        camera.configure(cameraID: cameraID, microphone: withMicrophone, microphoneID: microphoneID) { [weak self] problem in
            guard let self else { return }
            if let problem {
                fail(problem)
                return
            }
            self.cameraProblem = nil
            self.applyCamera()
            done?(self.camera.hasCamera)
        }
    }

    /// Camera running or not, bubble shown or not, to match the state right now.
    private func applyCamera() {
        let usable = cameraWanted && cameraProblem == nil && (camera.hasCamera || cameraSimulated)
        if usable, phase == .idle || phase == .preparing { bubble?.applyMirroring(mirrorCamera) }
        camera.setRunning(usable && !cameraSimulated)
        placeCameraPicture(usable: usable)
        notify()
    }

    /// The camera window as the layout wants it: the bubble, the whole display, or not on screen.
    private func placeCameraPicture(usable: Bool) {
        guard let bubble else { return }
        guard usable, mode == .both else {
            bubble.orderOut(nil)
            bubble.setFillsScreen(false, on: nil)
            return
        }
        switch cameraLayout {
        case .hidden:
            bubble.orderOut(nil)
        case .bubble:
            bubble.setFillsScreen(false, on: nil)
            // Brought back in the middle of a take, it has to be on the display that is being recorded.
            if takeOpen, let recorded = takeDisplay.flatMap({ id in NSScreen.screens.first { Self.displayNumber($0) == id } }),
               recorded.frame.intersection(bubble.frame).width < bubble.frame.width / 2 {
                bubble.setFrameOrigin(NSPoint(x: recorded.visibleFrame.minX + 28, y: recorded.visibleFrame.minY + 28))
            }
            showBubble()
        case .full:
            let display = takeDisplay.flatMap { id in NSScreen.screens.first { Self.displayNumber($0) == id } } ?? targetScreen
            if takeOnScreen, let display {
                bubble.setFillsScreen(true, on: display)
                showBubble()
            } else {
                // Idle, the Studio shows the camera instead: a window over everything would hide the Studio too.
                bubble.orderOut(nil)
                bubble.setFillsScreen(false, on: nil)
            }
        }
    }

    private func showBubble() {
        guard let bubble, !bubble.isVisible else { return }
        bubble.show(mirrored: mirrorCamera)
        do { let frame = bubble.frame; Log.write("bubble frame \(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width)),\(Int(frame.height))") }
    }

    @objc private func devicesChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onDevicesChanged?()
            if self.isIdle { self.refreshCamera() }
        }
    }

    // MARK: Start

    /// The one button: start (with a countdown), cancel the countdown, or stop.
    func toggle() {
        switch phase {
        case .idle: prepare()
        case .preparing, .countdown: cancelStart()
        case .recording: stop()
        case .starting, .finishing: break
        }
    }

    private func prepare() {
        let directory = outputDirectory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            report("Can\u{2019}t save to \(directory.path): \(error.localizedDescription)", 8)
            return
        }
        freeBytes = Self.freeSpace(at: directory)
        guard freeBytes >= Self.startBelowBytes else {
            report("Only \(Self.size(freeBytes)) free on that disk \u{2014} make room before recording", 8)
            return
        }
        if mode.usesScreen, !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            report("Allow Script Reader under Screen Recording in System Settings, then quit and reopen it", 9)
            return
        }
        phase = .preparing
        takeDisplay = nil       // the last take's display says nothing about this one
        notify()

        let proceed: () -> Void = { [weak self] in
            guard let self, self.phase == .preparing else { return }
            guard self.mode.usesCamera else {
                self.beginCountdown()
                return
            }
            self.bringUpCamera(announce: true) { [weak self] usable in
                guard let self, self.phase == .preparing else { return }
                if usable {
                    self.beginCountdown()
                } else {
                    self.phase = .idle
                    if self.cameraProblem == nil { self.report("The camera isn\u{2019}t ready", 5) }
                    self.applyCamera()
                }
            }
        }
        // Ask for the microphone before the take, not during it: a prompt that appears mid-start
        // leaves the first recording silent.
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in DispatchQueue.main.async(execute: proceed) }
        } else {
            proceed()
        }
    }

    private func beginCountdown() {
        // The Studio would only be in the way of what is about to be recorded; hand the screen
        // back to whichever app was in front.
        if mode.usesScreen, studioIsVisible?() == true {
            studioHiddenForRecording = true
            setStudioVisible?(false)
            lastOtherApp?.activate(options: [])
        }
        var remaining = countdownSeconds
        guard remaining > 0 else {
            start()
            return
        }
        phase = .countdown(remaining)
        hud.show(remaining, on: targetScreen)
        applyCamera()       // a camera that fills the screen takes its place now, under the countdown
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            guard let self, case .countdown = self.phase else {
                timer.invalidate()
                return
            }
            remaining -= 1
            if remaining > 0 {
                self.phase = .countdown(remaining)
                self.hud.show(remaining, on: self.targetScreen)
                self.notify()
            } else {
                timer.invalidate()
                self.countdownTimer = nil
                self.hud.hide()
                self.start()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        countdownTimer = timer
    }

    private func cancelStart() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        hud.hide()
        phase = .idle
        restoreStudio()
        applyCamera()
    }

    private func start() {
        phase = .starting
        captureEnded = false
        notify()
        let url = nextURL()
        currentURL = url
        Log.write("recording starting mode=\(mode.rawValue)\(mode == .both ? " camera=\(cameraLayout.rawValue)" : "") -> \(url.lastPathComponent)")

        takeDisplay = nil
        if mode == .camera {
            camera.startRecording(to: url) { [weak self] error in self?.didStart(error) }
            return
        }
        takeDisplay = Self.displayNumber(targetScreen)      // worked out once: the pointer may be elsewhere a moment later
        var included: [CGWindowID] = []
        if mode == .both {
            if cameraLayout == .bubble, let bubble, let target = targetScreen,
               target.frame.intersection(bubble.frame).width < bubble.frame.width / 2 {
                bubble.setFrameOrigin(NSPoint(x: target.visibleFrame.minX + 28, y: target.visibleFrame.minY + 28))
                report("Moved the camera bubble onto the display being recorded", 5)
            }
            applyCamera()       // a camera that fills the screen fills the display that is about to be recorded
            // Hidden, the window is still let into the recording, so the camera can come back mid-take.
            guard let bubble, let id = bubble.windowID, cameraLayout == .hidden || bubble.isVisible else {
                didStart("the camera picture isn\u{2019}t on screen")
                return
            }
            included = [id]
        }
        let microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        // The window list only reliably includes shareable windows, so the script panel is
        // shareable for the moment it takes to build the exclusion filter, then hidden again.
        setPanelShareable?(true)
        screen.start(displayID: takeDisplay, excludedProcess: ProcessInfo.processInfo.processIdentifier,
                     includedWindows: included, microphone: microphone, microphoneID: microphoneID,
                     framesPerSecond: framesPerSecond, showsCursor: recordPointer?() ?? true,
                     outputURL: url) { [weak self] error in
            self?.setPanelShareable?(false)
            self?.didStart(error)
        }
    }

    private func nextURL() -> URL {
        if let outputOverride {
            try? FileManager.default.removeItem(at: outputOverride)
            return outputOverride
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let name = "\(mode == .camera ? "Camera" : "Screen") \(formatter.string(from: Date()))"
        return folder.appendingPathComponent(name).appendingPathExtension(mode == .camera ? "mov" : "mp4")
    }

    private func didStart(_ error: String?) {
        if let error {
            Log.write("recording failed to start: \(error)")
            stopWhenStarted = nil
            phase = .idle
            currentURL = nil
            report("Couldn\u{2019}t record: \(error)", 8)
            restoreStudio()
            applyCamera()
            if let quit = quitContinuation {
                quitContinuation = nil
                quit()
            }
            return
        }
        phase = .recording
        let began = Date()
        startedAt = began
        if let url = currentURL {
            takeOpen = true
            onTakeStarted?(url, began)
        }
        if let reason = stopWhenStarted {
            stopWhenStarted = nil
            DispatchQueue.main.async { [weak self] in self?.stop(reason: reason.isEmpty ? nil : reason) }
        }
        elapsed = 0
        bytesWritten = 0
        warnedLowDisk = false
        stopReason = nil
        isPaused = false
        pauseBusy = false
        pausedAt = nil
        pausedTotal = 0
        stopAfterPauseChange = nil
        // Hours of talking to a camera involve no keyboard or mouse: without this the display,
        // and then the Mac, would go to sleep in the middle of the take.
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled],
                                                         reason: "Recording video")
        showStatusItem()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        Log.write("recording started")
        var what = mode == .camera ? "Recording the camera" : "Recording the screen \u{2014} this panel is left out"
        if mode == .both, cameraLayout == .full { what = "Recording your camera, full screen" }
        report("\(what) \u{00B7} \u{2303}\u{2325}\u{2318}S stops, \u{2303}\u{2325}\u{2318}P pauses", 4)
        // A take with no narration is worse than no take: say so while there is still time to fix it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { [weak self] in
            guard let self, self.phase == .recording, !self.isPaused, !self.pauseBusy, !self.microphoneAlive else { return }
            Log.write("recording: no microphone audio after 4.5s")
            self.report("No microphone audio is arriving \u{2014} this take is video only so far", 9)
        }
        tick()
    }

    private var microphoneAlive: Bool {
        mode == .camera ? camera.hasMicrophoneAudio : screen.hasMicrophoneAudio
    }

    // MARK: While recording

    /// How much has been recorded: the time since the take started, less the time spent paused.
    private func recordedSeconds() -> TimeInterval {
        guard let startedAt else { return elapsed }
        return max(0, (pausedAt ?? Date()).timeIntervalSince(startedAt) - pausedTotal)
    }

    private func tick() {
        guard phase == .recording, startedAt != nil else { return }
        elapsed = recordedSeconds()
        bytesWritten = mode == .camera ? camera.bytesOnDisk : screen.bytesOnDisk     // every part, when the take has been paused
        if mode == .camera { _ = camera.sampleMicrophoneLevel() }
        if Int(elapsed) % 5 == 0 { freeBytes = Self.freeSpace(at: outputDirectory) }

        if freeBytes > 0, freeBytes < Self.stopBelowBytes {
            stop(reason: "the disk is nearly full")
            return
        }
        if !warnedLowDisk, let remaining = remainingSeconds, remaining < 600 {
            warnedLowDisk = true
            report("About \(max(1, Int(remaining / 60))) minutes of disk space left", 9)
        }
        updateStatusItem()
        notify()
    }

    func stop(reason: String? = nil) {
        guard phase == .recording else { return }
        if pauseBusy {
            // Half way into or out of a pause: stop the moment that has finished.
            stopAfterPauseChange = reason ?? ""
            return
        }
        phase = .finishing
        stopReason = reason
        Log.write("recording stopping \(reason ?? "")\(isPaused ? " (while paused)" : "")")
        announceTakeEnd()
        notify()
        if mode == .camera { camera.stopRecording() } else { screen.stop() }
    }

    // MARK: Pause

    /// True when the pause button would do something.
    var canPause: Bool { phase == .recording && !pauseBusy }

    /// Pause the take, or carry on with it. Paused, nothing is recorded at all; the finished take is
    /// still one file, with the paused time simply not in it.
    func togglePause() {
        guard canPause else { return }
        pauseBusy = true
        notify()
        if isPaused { resume() } else { pause() }
    }

    private func pause() {
        let asked = Date()
        Log.write("recording pausing")
        let done: (String?) -> Void = { [weak self] error in
            guard let self else { return }
            self.pauseBusy = false
            guard self.phase == .recording else { return }      // the recording ended instead
            if let error {
                Log.write("pause failed: \(error)")
                self.report("Couldn\u{2019}t pause: \(error) \u{2014} still recording", 8)
            } else {
                self.isPaused = true
                self.pausedAt = asked
                self.onTakePaused?(asked)
                Log.write("recording paused at \(String(format: "%.2f", self.recordedSeconds()))")
                self.report("Paused \u{2014} nothing is being recorded \u{00B7} \u{2303}\u{2325}\u{2318}P carries on, \u{2303}\u{2325}\u{2318}S stops", 6)
            }
            self.afterPauseChange()
        }
        if mode == .camera { camera.pauseRecording(done) } else { screen.pause(done) }
    }

    private func resume() {
        Log.write("recording resuming")
        let done: (String?) -> Void = { [weak self] error in
            guard let self else { return }
            self.pauseBusy = false
            guard self.phase == .recording else { return }
            if let error {
                Log.write("resume failed: \(error)")
                self.report("Couldn\u{2019}t carry on recording: \(error) \u{2014} still paused; \u{2303}\u{2325}\u{2318}S saves what there is", 10)
            } else {
                let now = Date()
                if let pausedAt = self.pausedAt { self.pausedTotal += now.timeIntervalSince(pausedAt) }
                self.pausedAt = nil
                self.isPaused = false
                self.onTakeResumed?(now)
                Log.write("recording resumed")
                self.report("Recording again", 3)
            }
            self.afterPauseChange()
        }
        if mode == .camera {
            camera.resumeRecording(done)
        } else {
            // As at the start: the script panel is shareable for the moment the exclusion filter is built.
            setPanelShareable?(true)
            screen.resume { [weak self] error in
                self?.setPanelShareable?(false)
                done(error)
            }
        }
    }

    private func afterPauseChange() {
        elapsed = recordedSeconds()
        updateStatusItem()
        notify()
        if let reason = stopAfterPauseChange {
            stopAfterPauseChange = nil
            stop(reason: reason.isEmpty ? nil : reason)
        }
    }

    private func finished(url: URL?, message: String?) {
        guard phase == .recording || phase == .finishing else { return }
        timer?.invalidate()
        timer = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        removeStatusItem()
        if startedAt != nil { elapsed = recordedSeconds() }
        let silent = !microphoneAlive
        let why = stopReason ?? message
        announceTakeEnd()       // a recording that ended by itself never went through stop()
        phase = .idle
        startedAt = nil
        currentURL = nil
        stopReason = nil
        isPaused = false
        pauseBusy = false
        pausedAt = nil
        pausedTotal = 0
        stopAfterPauseChange = nil
        captureEnded = false
        Log.write("recording finished: \(url?.path ?? "no file") length=\(Self.clock(elapsed)) microphone=\(!silent) \(why ?? "")")

        if let url {
            lastRecording = url
            bytesWritten = Self.fileSize(url)
            var text = "Saved \(url.lastPathComponent) \u{00B7} \(Self.clock(elapsed)) \u{00B7} \(Self.size(bytesWritten))"
            if let why { text = "Stopped because \(why). " + text }
            if silent { text += " \u{2014} WITHOUT microphone audio; check the Microphone permission" }
            report(text, (why != nil || silent) ? 10 : 5)
            // With the Studio closed there is nowhere else to find the take.
            if !studioHiddenForRecording, studioIsVisible?() != true, outputOverride == nil {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        } else {
            report("Recording failed: \(why ?? "no file was written")", 9)
        }
        restoreStudio()
        applyCamera()
        onFinished?(url)
        if let quit = quitContinuation {
            quitContinuation = nil
            quit()
        }
    }

    private func announceTakeEnd() {
        guard takeOpen else { return }
        takeOpen = false
        onTakeFinished?(currentURL)
    }

    private func restoreStudio() {
        guard studioHiddenForRecording else { return }
        studioHiddenForRecording = false
        setStudioVisible?(true)
    }

    /// Returns true if quitting has to wait for a recording to be written; `done` is called when it has.
    func finishBeforeQuit(_ done: @escaping () -> Void) -> Bool {
        switch phase {
        case .recording:
            quitContinuation = done
            stop()
            return true
        case .finishing:
            quitContinuation = done
            return true
        case .preparing, .countdown:
            cancelStart()
            return false
        case .starting:
            quitContinuation = done
            stopWhenStarted = ""
            return true
        case .idle:
            return false
        }
    }

    func shutDown() {
        camera.setRunning(false)
    }

    /// The Mac is about to sleep (lid closed, battery flat): close the file properly while there is time.
    @objc private func willSleep() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch self.phase {
            case .preparing, .countdown: self.cancelStart()       // or the take would start by itself on wake
            case .starting: self.stopWhenStarted = "the Mac went to sleep"
            default: self.stop(reason: "the Mac went to sleep")
            }
        }
    }

    @objc private func appActivated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        lastOtherApp = app
    }

    // MARK: Messages

    private func report(_ text: String, _ seconds: TimeInterval) {
        Log.write("notice: \(text)")
        notice = text
        noticeTimer?.invalidate()
        noticeTimer = Timer.scheduledTimer(withTimeInterval: max(seconds, 6), repeats: false) { [weak self] _ in
            self?.notice = nil
            self?.notify()
        }
        toast?(text, seconds)
        notify()
    }

    // MARK: Menu bar item (visible while recording; click to stop)

    private func showStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.toolTip = "Script Reader is recording \u{2014} click to stop"
        statusItem = item
        updateStatusItem()
    }

    private func updateStatusItem() {
        statusItem?.button?.attributedTitle = NSAttributedString(
            string: "\(isPaused ? "\u{2016}" : "\u{25CF}") \(Self.clock(elapsed))",
            attributes: [.foregroundColor: isPaused ? NSColor.systemOrange : NSColor.systemRed,
                         .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)])
        statusItem?.button?.toolTip = isPaused ? "Script Reader is paused \u{2014} click to stop and save"
                                               : "Script Reader is recording \u{2014} click to stop"
    }

    private func removeStatusItem() {
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
    }

    @objc private func statusItemClicked() {
        stop()
    }
}
