import AppKit
import AVFoundation

// MARK: - Preview

/// The big rectangle in the Studio: the live camera, or a plain-language note on what will be recorded.
final class StudioPreviewView: NSView {
    var onAction: (() -> Void)?

    private let videoView = NSView()
    private let previewLayer: AVCaptureVideoPreviewLayer
    private let icon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let actionButton = NSButton(title: "", target: nil, action: nil)
    private let placeholder = NSStackView()

    init(session: AVCaptureSession) {
        previewLayer = AVCaptureVideoPreviewLayer(session: session)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.06, alpha: 1).cgColor
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(white: 1, alpha: 0.08).cgColor

        videoView.wantsLayer = true
        videoView.translatesAutoresizingMaskIntoConstraints = false
        previewLayer.videoGravity = .resizeAspectFill
        videoView.layer?.addSublayer(previewLayer)
        addSubview(videoView)

        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 40, weight: .regular)
        icon.contentTintColor = NSColor(white: 1, alpha: 0.55)
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.textColor = .white
        detailLabel.font = .systemFont(ofSize: 13)
        detailLabel.textColor = NSColor(white: 1, alpha: 0.62)
        detailLabel.alignment = .center
        detailLabel.preferredMaxLayoutWidth = 430
        actionButton.bezelStyle = .rounded
        actionButton.target = self
        actionButton.action = #selector(actionPressed)

        placeholder.orientation = .vertical
        placeholder.alignment = .centerX
        placeholder.spacing = 10
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        [icon, titleLabel, detailLabel, actionButton].forEach { placeholder.addArrangedSubview($0) }
        placeholder.setCustomSpacing(14, after: detailLabel)
        addSubview(placeholder)

        NSLayoutConstraint.activate([
            videoView.leadingAnchor.constraint(equalTo: leadingAnchor),
            videoView.trailingAnchor.constraint(equalTo: trailingAnchor),
            videoView.topAnchor.constraint(equalTo: topAnchor),
            videoView.bottomAnchor.constraint(equalTo: bottomAnchor),
            placeholder.centerXAnchor.constraint(equalTo: centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: centerYAnchor),
            detailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 430),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = videoView.bounds
        CATransaction.commit()
    }

    func showCamera(mirrored: Bool) {
        if let connection = previewLayer.connection, connection.isVideoMirroringSupported,
           connection.automaticallyAdjustsVideoMirroring || connection.isVideoMirrored != mirrored {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }
        videoView.isHidden = false
        placeholder.isHidden = true
    }

    func showNote(symbol: String, title: String, detail: String, action: String? = nil) {
        videoView.isHidden = true
        placeholder.isHidden = false
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        titleLabel.stringValue = title
        detailLabel.stringValue = detail
        actionButton.isHidden = action == nil
        if let action { actionButton.title = action }
    }

    @objc private func actionPressed() { onAction?() }
}

// MARK: - Record button

/// Drawn by hand so it stays red (or grey for Stop) whether or not the window is active;
/// a tinted system button goes grey the moment another app is in front.
final class RecordButton: NSButton {
    private var fill = NSColor.systemRed

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 9
        setContentHuggingPriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func set(title: String, fill: NSColor, enabled: Bool) {
        self.fill = fill
        isEnabled = enabled
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(enabled ? 1 : 0.55),
        ])
        needsDisplay = true
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = fill.withAlphaComponent(isEnabled ? (isHighlighted ? 0.75 : 1) : 0.45).cgColor
    }

    override var intrinsicContentSize: NSSize { NSSize(width: 140, height: 36) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Studio window

/// The app's main window: pick what to record, see it, press Record. Everything a recording
/// needs is also reachable without it (⌃⌥⌘S, the script panel's record button, the menu bar item).
final class StudioController: NSObject, NSWindowDelegate {
    let window: NSWindow

    var onOpenScript: (() -> Void)?
    var onPasteScript: (() -> Void)?
    var onTogglePanel: (() -> Void)?
    var panelIsVisible: (() -> Bool)?
    var scriptSummary: (() -> String)?
    /// Action cues: the row that arms them and says what they still need. Set once by the app.
    var actions: ActionCenter? {
        didSet { refresh() }
    }

    private let recording: RecordingCoordinator
    private let modeControl = NSSegmentedControl()
    private let preview: StudioPreviewView
    private let cameraPopup = NSPopUpButton()
    private let microphonePopup = NSPopUpButton()
    private let displayPopup = NSPopUpButton()
    private var cameraPair = NSStackView()
    private var microphonePair = NSStackView()
    private var displayPair = NSStackView()
    private let recordButton = RecordButton(frame: .zero)
    private let pauseButton = RecordButton(frame: .zero)
    private let layoutControl = NSSegmentedControl()
    private var layoutRow = NSStackView()
    private let timeLabel = NSTextField(labelWithString: "0:00")
    private let detailLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(wrappingLabelWithString: "")
    private let lastLabel = NSTextField(labelWithString: "")
    private let playButton = NSButton(title: "Play", target: nil, action: nil)
    private let revealButton = NSButton(title: "Show in Finder", target: nil, action: nil)
    private let scriptLabel = NSTextField(labelWithString: "")
    private let panelButton = NSButton(title: "Hide Script", target: nil, action: nil)
    private let actionsRow = NSStackView()
    private let armButton = NSButton(title: "Arm Actions", target: nil, action: nil)
    private let checkButton = NSButton(title: "Check Again", target: nil, action: nil)
    private var readinessLabels: [NSTextField] = []

    private static let contentWidth: CGFloat = 640
    private static let margin: CGFloat = 20

    init(recording: RecordingCoordinator) {
        self.recording = recording
        preview = StudioPreviewView(session: recording.camera.session)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.contentWidth, height: 640),
                          styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init()

        window.title = "Script Reader"
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(white: 0.11, alpha: 1)
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.delegate = self
        buildContent()
        if let content = window.contentView { window.setContentSize(content.fittingSize) }
        window.center()
        if recording.persistsSettings { window.setFrameAutosaveName("ScriptReaderStudio") }

        preview.onAction = { [weak self] in self?.previewAction() }
        reloadDevices()
        refresh()
    }

    // MARK: Layout

    private func buildContent() {
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .centerX
        root.spacing = 14
        root.edgeInsets = NSEdgeInsets(top: 38, left: Self.margin, bottom: 18, right: Self.margin)
        root.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor(white: 0.11, alpha: 1).cgColor
        content.addSubview(root)
        window.contentView = content
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: Self.contentWidth),
        ])
        let fullWidth = Self.contentWidth - 2 * Self.margin
        func addRow(_ view: NSView, fill: Bool = true) {
            root.addArrangedSubview(view)
            if fill { view.widthAnchor.constraint(equalToConstant: fullWidth).isActive = true }
        }

        // What to record.
        modeControl.segmentCount = RecordingMode.allCases.count
        for (index, mode) in RecordingMode.allCases.enumerated() {
            modeControl.setLabel(mode.title, forSegment: index)
            modeControl.setWidth(mode == .both ? 150 : 110, forSegment: index)
        }
        modeControl.trackingMode = .selectOne
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        addRow(modeControl, fill: false)

        // Screen + Camera only: where the camera picture starts. It can be changed while recording too.
        let layoutLabel = NSTextField(labelWithString: "Camera picture")
        layoutLabel.font = .systemFont(ofSize: 12)
        layoutLabel.textColor = .secondaryLabelColor
        layoutControl.segmentCount = CameraLayout.allCases.count
        for (index, layout) in CameraLayout.allCases.enumerated() {
            layoutControl.setLabel(layout.title, forSegment: index)
            layoutControl.setWidth(96, forSegment: index)
        }
        layoutControl.trackingMode = .selectOne
        layoutControl.controlSize = .small
        layoutControl.font = .systemFont(ofSize: 12)
        layoutControl.target = self
        layoutControl.action = #selector(layoutChanged)
        layoutControl.toolTip = "Full Screen: only your camera is recorded, the screen is not shown  (\u{2303}\u{2325}\u{2318}F switches)\n"
            + "Bubble: the screen, with you in a corner\nHidden: the screen alone  (\u{2303}\u{2325}\u{2318}C switches)"
        layoutRow = NSStackView(views: [layoutLabel, layoutControl])
        layoutRow.spacing = 8
        layoutRow.isHidden = true
        addRow(layoutRow, fill: false)

        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.heightAnchor.constraint(equalTo: preview.widthAnchor, multiplier: 9.0 / 16.0).isActive = true
        addRow(preview)

        // Devices.
        func pair(_ title: String, _ popup: NSPopUpButton, _ action: Selector) -> NSStackView {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
            popup.target = self
            popup.action = action
            popup.controlSize = .small
            popup.font = .systemFont(ofSize: 12)
            popup.widthAnchor.constraint(lessThanOrEqualToConstant: 122).isActive = true
            (popup.cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingTail
            let stack = NSStackView(views: [label, popup])
            stack.spacing = 5
            return stack
        }
        cameraPair = pair("Camera", cameraPopup, #selector(cameraChanged))
        microphonePair = pair("Microphone", microphonePopup, #selector(microphoneChanged))
        displayPair = pair("Display", displayPopup, #selector(displayChanged))
        let devices = NSStackView(views: [cameraPair, microphonePair, displayPair])
        devices.spacing = 12
        addRow(devices, fill: false)

        // Record.
        recordButton.target = self
        recordButton.action = #selector(recordPressed)
        recordButton.widthAnchor.constraint(equalToConstant: 140).isActive = true
        recordButton.heightAnchor.constraint(equalToConstant: 36).isActive = true
        pauseButton.target = self
        pauseButton.action = #selector(pausePressed)
        pauseButton.toolTip = "Pause or carry on  (\u{2303}\u{2325}\u{2318}P)"
        pauseButton.widthAnchor.constraint(equalToConstant: 96).isActive = true
        pauseButton.heightAnchor.constraint(equalToConstant: 36).isActive = true
        pauseButton.isHidden = true
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 24, weight: .medium)
        timeLabel.textColor = .white
        detailLabel.font = .systemFont(ofSize: 12)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.alignment = .right
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let recordRow = NSStackView(views: [recordButton, pauseButton, timeLabel, detailLabel])
        recordRow.spacing = 14
        recordRow.alignment = .centerY
        addRow(recordRow)

        hintLabel.font = .systemFont(ofSize: 12)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.maximumNumberOfLines = 2
        hintLabel.preferredMaxLayoutWidth = fullWidth
        hintLabel.heightAnchor.constraint(equalToConstant: 32).isActive = true
        addRow(hintLabel)

        let separator = NSBox()
        separator.boxType = .separator
        addRow(separator)

        // Takes and script.
        func line(_ label: NSTextField, _ buttons: [NSButton]) -> NSStackView {
            label.font = .systemFont(ofSize: 12)
            label.textColor = .labelColor
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            for button in buttons {
                button.setContentHuggingPriority(.required, for: .horizontal)
                button.bezelStyle = .rounded
                button.controlSize = .small
                button.font = .systemFont(ofSize: 12)
                button.target = self
            }
            let stack = NSStackView(views: [label] + buttons)
            stack.spacing = 8
            return stack
        }
        playButton.action = #selector(playLast)
        revealButton.action = #selector(revealLast)
        addRow(line(lastLabel, [playButton, revealButton]))

        let openButton = NSButton(title: "Open Script\u{2026}", target: nil, action: #selector(openScript))
        let pasteButton = NSButton(title: "Paste Script", target: nil, action: #selector(pasteScript))
        panelButton.action = #selector(togglePanel)
        addRow(line(scriptLabel, [openButton, pasteButton, panelButton]))

        // Action cues. Only there when the script has any; the window grows and shrinks around it.
        let actionsSeparator = NSBox()
        actionsSeparator.boxType = .separator
        let readinessList = NSStackView()
        readinessList.orientation = .vertical
        readinessList.alignment = .leading
        readinessList.spacing = 4
        readinessList.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        for _ in 0..<4 {
            let label = NSTextField(labelWithString: "")
            label.font = .systemFont(ofSize: 12)
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            readinessLabels.append(label)
            readinessList.addArrangedSubview(label)
        }
        armButton.action = #selector(toggleActions)
        checkButton.action = #selector(checkActions)
        for button in [armButton, checkButton] {
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = .systemFont(ofSize: 12)
            button.target = self
        }
        armButton.toolTip = "Cues written [note -> command] run as you read  (\u{2303}\u{2325}\u{2318}A)"
        let actionButtons = NSStackView(views: [armButton, checkButton])
        actionButtons.orientation = .vertical
        actionButtons.alignment = .trailing
        actionButtons.spacing = 6
        let actionsBody = NSStackView(views: [readinessList, actionButtons])
        actionsBody.spacing = 12
        actionsBody.alignment = .top
        actionsRow.orientation = .vertical
        actionsRow.alignment = .leading
        actionsRow.spacing = 14
        actionsRow.addArrangedSubview(actionsSeparator)
        actionsRow.addArrangedSubview(actionsBody)
        actionsSeparator.widthAnchor.constraint(equalToConstant: fullWidth).isActive = true
        actionsBody.widthAnchor.constraint(equalToConstant: fullWidth).isActive = true
        actionsRow.isHidden = true
        addRow(actionsRow)
    }

    // MARK: Showing

    var isVisible: Bool { window.isVisible && !window.isMiniaturized }
    /// Visible and on the Space being looked at: with the browser in full screen the Studio is on another
    /// Space and covers nothing.
    var isInTheWay: Bool { isVisible && window.isOnActiveSpace }

    func show(activate: Bool = true) {
        reloadDevices()
        refresh()
        actions?.refreshReadiness()
        if window.isMiniaturized { window.deminiaturize(nil) }
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            // After a recording stopped by hotkey another app is in front, and macOS may decline
            // to activate this one; the window should still come to the top with the result.
            window.orderFrontRegardless()
        } else {
            // At launch: a normal launch is brought forward by the system anyway, and a background
            // launch (`open -g`) should not take the keyboard away from whatever is in use.
            window.makeKeyAndOrderFront(nil)
        }
        recording.refreshCamera()
    }

    func hide() {
        window.orderOut(nil)
        recording.refreshCamera()
    }

    func windowWillClose(_ notification: Notification) {
        // Closing the window while only previewing must turn the camera (and its light) off.
        DispatchQueue.main.async { [weak self] in self?.recording.refreshCamera() }
    }

    func windowDidMiniaturize(_ notification: Notification) { recording.refreshCamera() }
    func windowDidDeminiaturize(_ notification: Notification) { recording.refreshCamera() }

    // MARK: Content

    func reloadDevices() {
        func fill(_ popup: NSPopUpButton, _ first: String, _ devices: [CaptureDeviceInfo], selected: String?) {
            popup.removeAllItems()
            popup.addItem(withTitle: first)
            popup.lastItem?.representedObject = nil
            for device in devices {
                popup.addItem(withTitle: device.name)       // addItem(withTitle:) replaces an equal title, so
                popup.lastItem?.representedObject = device.id   // identical names collapse; ids stay correct
            }
            let index = popup.itemArray.firstIndex { ($0.representedObject as? String) == selected && selected != nil }
            popup.selectItem(at: index ?? 0)
        }
        fill(cameraPopup, "Automatic", CameraRecorder.cameras(), selected: recording.cameraID)
        fill(microphonePopup, "System default", CameraRecorder.microphones(), selected: recording.microphoneID)

        displayPopup.removeAllItems()
        displayPopup.addItem(withTitle: "Where the pointer is")
        displayPopup.lastItem?.tag = 0
        for display in RecordingCoordinator.displays() {
            displayPopup.addItem(withTitle: display.name)
            displayPopup.lastItem?.tag = Int(display.id)
        }
        displayPopup.selectItem(withTag: Int(recording.displayID ?? 0))
        if displayPopup.selectedItem == nil { displayPopup.selectItem(at: 0) }
    }

    func refresh() {
        let mode = recording.mode
        let phase = recording.phase
        let idle = phase == .idle

        modeControl.selectedSegment = RecordingMode.allCases.firstIndex(of: mode) ?? 0
        modeControl.isEnabled = idle
        layoutControl.selectedSegment = CameraLayout.allCases.firstIndex(of: recording.cameraLayout) ?? 0
        if layoutRow.isHidden != (mode != .both) {
            layoutRow.isHidden = mode != .both
            fitWindow()
        }
        cameraPair.isHidden = !mode.usesCamera
        displayPair.isHidden = !mode.usesScreen
        [cameraPopup, microphonePopup, displayPopup].forEach { $0.isEnabled = idle }

        let live = phase == .recording || phase == .finishing
        let grey = NSColor(white: 0.36, alpha: 1)
        switch phase {
        case .idle: recordButton.set(title: "Record", fill: .systemRed, enabled: true)
        case .preparing: recordButton.set(title: "Cancel", fill: grey, enabled: true)
        case .countdown(let seconds): recordButton.set(title: "Cancel (\(seconds))", fill: grey, enabled: true)
        case .starting: recordButton.set(title: "Starting\u{2026}", fill: grey, enabled: false)
        case .recording: recordButton.set(title: "Stop", fill: grey, enabled: true)
        case .finishing: recordButton.set(title: "Saving\u{2026}", fill: grey, enabled: false)
        }
        let paused = recording.isPaused
        pauseButton.isHidden = phase != .recording
        pauseButton.set(title: paused ? "Resume" : "Pause", fill: paused ? .systemOrange : grey, enabled: recording.canPause)
        timeLabel.stringValue = live ? RecordingCoordinator.clock(recording.elapsed) : "0:00"
        timeLabel.textColor = live ? (paused ? .systemOrange : .systemRed) : NSColor(white: 1, alpha: 0.45)

        if live {
            var text = "\(RecordingCoordinator.size(recording.bytesWritten)) written"
            if paused {
                text = "Paused \u{00B7} " + text
            } else if let remaining = recording.remainingSeconds {
                text += " \u{00B7} disk has room for about \(RecordingCoordinator.roughly(remaining)) more"
            }
            detailLabel.stringValue = text
        } else {
            detailLabel.stringValue = "No time limit \u{00B7} \(RecordingCoordinator.size(recording.freeBytes)) free"
        }

        if let notice = recording.notice {
            hintLabel.stringValue = notice
            hintLabel.textColor = .labelColor
        } else {
            hintLabel.stringValue = Self.hint(mode, recording.cameraLayout)
            hintLabel.textColor = .secondaryLabelColor
        }

        refreshPreview(mode)

        if let last = recording.lastRecording, FileManager.default.fileExists(atPath: last.path) {
            lastLabel.stringValue = "Last take: \(last.lastPathComponent) \u{00B7} \(RecordingCoordinator.size(RecordingCoordinator.fileSize(last)))"
            playButton.isEnabled = !live
        } else {
            lastLabel.stringValue = "No takes yet \u{00B7} saving to \(Self.tilde(recording.folder.path))"
            playButton.isEnabled = false
        }
        scriptLabel.stringValue = "Script: \(scriptSummary?() ?? "none")"
        panelButton.title = (panelIsVisible?() ?? true) ? "Hide Script" : "Show Script"
        refreshActions()
    }

    private func refreshActions() {
        let wanted = actions?.hasActionCues ?? false
        if let actions, wanted {
            armButton.title = actions.armed ? "Disarm Actions" : "Arm Actions"
            for (label, line) in zip(readinessLabels, actions.readiness.lines) {
                switch line.mark {
                case .yes:
                    label.stringValue = "\u{2713}  \(line.text)"
                    label.textColor = .systemGreen
                case .no:
                    label.stringValue = "\u{2715}  \(line.text)"
                    label.textColor = .systemRed
                case .unknown:
                    label.stringValue = "\u{2013}  \(line.text)"
                    label.textColor = .secondaryLabelColor
                }
                label.toolTip = line.text
            }
        }
        guard actionsRow.isHidden == wanted else { return }
        actionsRow.isHidden = !wanted
        fitWindow()
    }

    /// Fits the window to its content again (a row has come or gone), keeping the title bar where it is.
    private func fitWindow() {
        guard let content = window.contentView else { return }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content.fittingSize))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        window.setFrame(frame, display: true)
    }

    private func refreshPreview(_ mode: RecordingMode) {
        switch mode {
        case .screen:
            let name = recording.displayID == nil ? "the display your pointer is on" : (recording.targetScreen?.localizedName ?? "the display")
            preview.showNote(symbol: "display", title: "Records \(name)",
                             detail: "Everything on that display, with your microphone. Script Reader itself is left out: the script panel and this window never appear in the video.")
        case .camera, .both:
            if let problem = recording.cameraProblem {
                preview.showNote(symbol: "video.slash", title: "The camera isn\u{2019}t available", detail: problem,
                                 action: recording.cameraPermissionDenied ? "Open Privacy Settings" : nil)
            } else if mode == .both, recording.cameraLayout == .hidden {
                // Idle, a hidden camera is switched off, so there is nothing to wait for.
                preview.showNote(symbol: "display", title: "Screen only, to begin with",
                                 detail: "The camera stays out of the picture until you bring it in: \u{2303}\u{2325}\u{2318}C shows it, \u{2303}\u{2325}\u{2318}F makes it fill the screen. Both work while recording.")
            } else if !recording.cameraReady {
                preview.showNote(symbol: "video", title: "Starting the camera\u{2026}", detail: "")
            } else if mode == .camera {
                preview.showCamera(mirrored: true)
            } else {
                switch recording.cameraLayout {
                case .full:
                    // What will be recorded: the camera, and nothing of the screen.
                    preview.showCamera(mirrored: true)
                case .bubble:
                    preview.showNote(symbol: "pip", title: "Screen, with you in the corner",
                                     detail: "Your camera is the round bubble on the screen. Drag it where you want it and right-click it to resize. It is the only part of Script Reader that is recorded.")
                case .hidden:
                    preview.showNote(symbol: "display", title: "Screen only, to begin with",
                                     detail: "The camera stays out of the picture until you bring it in: \u{2303}\u{2325}\u{2318}C shows it, \u{2303}\u{2325}\u{2318}F makes it fill the screen. Both work while recording.")
                }
            }
        }
    }

    private static func hint(_ mode: RecordingMode, _ layout: CameraLayout) -> String {
        switch mode {
        case .camera:
            return "Records your camera and microphone. Park the script panel just under the lens and read: your eyes stay on the camera. \u{2303}\u{2325}\u{2318}S starts and stops from anywhere, \u{2303}\u{2325}\u{2318}P pauses."
        case .screen:
            return "This window steps aside when recording starts. Stop with \u{2303}\u{2325}\u{2318}S, the red timer in the menu bar, or the script panel\u{2019}s record button. \u{2303}\u{2325}\u{2318}P pauses."
        case .both:
            switch layout {
            case .full:
                return "Starts with your camera filling the screen, so the screen itself is not shown. While recording, \u{2303}\u{2325}\u{2318}F switches to the bubble, \u{2303}\u{2325}\u{2318}C hides the camera, \u{2303}\u{2325}\u{2318}P pauses, \u{2303}\u{2325}\u{2318}S stops."
            case .bubble:
                return "This window steps aside when recording starts; the camera bubble stays. While recording, \u{2303}\u{2325}\u{2318}F makes the camera fill the screen, \u{2303}\u{2325}\u{2318}C hides it, \u{2303}\u{2325}\u{2318}P pauses, \u{2303}\u{2325}\u{2318}S stops."
            case .hidden:
                return "Starts with the screen alone. While recording, \u{2303}\u{2325}\u{2318}C brings the camera in, \u{2303}\u{2325}\u{2318}F makes it fill the screen, \u{2303}\u{2325}\u{2318}P pauses, \u{2303}\u{2325}\u{2318}S stops."
            }
        }
    }

    private static func tilde(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    // MARK: Actions

    @objc private func modeChanged() {
        let index = modeControl.selectedSegment
        guard RecordingMode.allCases.indices.contains(index) else { return }
        recording.setMode(RecordingMode.allCases[index])
    }

    @objc private func cameraChanged() {
        recording.setCamera(cameraPopup.selectedItem?.representedObject as? String)
    }

    @objc private func microphoneChanged() {
        recording.setMicrophone(microphonePopup.selectedItem?.representedObject as? String)
    }

    @objc private func displayChanged() {
        let tag = displayPopup.selectedItem?.tag ?? 0
        recording.setDisplay(tag > 0 ? CGDirectDisplayID(tag) : nil)
    }

    @objc private func recordPressed() { recording.toggle() }
    @objc private func pausePressed() { recording.togglePause() }

    @objc private func layoutChanged() {
        let index = layoutControl.selectedSegment
        guard CameraLayout.allCases.indices.contains(index) else { return }
        recording.setCameraLayout(CameraLayout.allCases[index])
    }

    @objc private func playLast() {
        guard let url = recording.lastRecording else { return }
        NSWorkspace.shared.open(url)
    }

    @objc func revealLast() {
        if let url = recording.lastRecording, FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            try? FileManager.default.createDirectory(at: recording.folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(recording.folder)
        }
    }

    @objc private func toggleActions() { actions?.toggle() }
    @objc private func checkActions() { actions?.refreshReadiness() }

    @objc private func openScript() { onOpenScript?() }
    @objc private func pasteScript() { onPasteScript?() }

    @objc private func togglePanel() {
        onTogglePanel?()
        refresh()
    }

    private func previewAction() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: Self-test

    func snapshotPNG() -> Data? {
        guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap.representation(using: .png, properties: [:])
    }
}
