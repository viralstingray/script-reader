import AppKit

enum PrompterAction {
    case toggleListening
    case restart
    case moveSentence(Int)
    case jumpToWord(Int)
    case fontDelta(CGFloat)
    case cycleOpacity
    case toggleCues
    case toggleClickThrough
    case toggleCaptureHidden
    case toggleRecording
    case togglePause
    case toggleCameraFull
    case toggleCameraShown
    case toggleActions
    case openFile
    case pasteScript
    case toggleEditor
    case quit
    case dropFile(URL)
    case dropText(String)
}

// MARK: - Small controls

final class IconButton: NSButton {
    private var handler: (() -> Void)?
    static let normalTint = NSColor.white.withAlphaComponent(0.82)

    convenience init(symbol: String, help: String, handler: @escaping () -> Void) {
        self.init(frame: NSRect(x: 0, y: 0, width: 26, height: 24))
        self.handler = handler
        isBordered = false
        setButtonType(.momentaryChange)
        title = ""
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        toolTip = help
        target = self
        action = #selector(fire)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 26).isActive = true
        heightAnchor.constraint(equalToConstant: 24).isActive = true
        setSymbol(symbol)
    }

    func setSymbol(_ name: String, tint: NSColor = IconButton.normalTint) {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        image = NSImage(systemSymbolName: name, accessibilityDescription: toolTip)?.withSymbolConfiguration(config)
        contentTintColor = tint
    }

    @objc private func fire() { handler?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

/// The script itself. Draws a soft pill behind the current word; a click jumps to a word,
/// a drag moves the window.
final class ScriptTextView: NSTextView {
    var highlightRect: NSRect = .zero {
        didSet {
            guard highlightRect != oldValue else { return }
            setNeedsDisplay(oldValue.insetBy(dx: -14, dy: -8))
            setNeedsDisplay(highlightRect.insetBy(dx: -14, dy: -8))
        }
    }
    var highlightColor = NSColor.systemYellow
    var topPadding: CGFloat = 0
    var onClickCharacter: ((Int) -> Void)?

    override var textContainerOrigin: NSPoint {
        NSPoint(x: textContainerInset.width, y: topPadding)
    }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        if !highlightRect.isEmpty {
            highlightColor.withAlphaComponent(0.20).setFill()
            NSBezierPath(roundedRect: highlightRect.insetBy(dx: -6, dy: -2), xRadius: 8, yRadius: 8).fill()
        }
        super.draw(dirtyRect)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let start = event.locationInWindow
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged], until: .distantFuture,
                                          inMode: .eventTracking, dequeue: true) {
            if next.type == .leftMouseUp {
                click(at: start)
                return
            }
            let p = next.locationInWindow
            if hypot(p.x - start.x, p.y - start.y) > 3 {
                window.performDrag(with: event)
                return
            }
        }
    }

    private func click(at windowPoint: NSPoint) {
        guard let layoutManager, let textContainer else { return }
        var p = convert(windowPoint, from: nil)
        p.x -= textContainerOrigin.x
        p.y -= textContainerOrigin.y
        let glyph = layoutManager.glyphIndex(for: p, in: textContainer)
        let rect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
        guard rect.insetBy(dx: -8, dy: -4).contains(p) else { return }
        onClickCharacter?(layoutManager.characterIndexForGlyph(at: glyph))
    }
}

// MARK: - Prompter view

final class PrompterView: NSView {
    var onAction: ((PrompterAction) -> Void)?

    private(set) var script = Script()
    private var currentWord = 0
    private var fontSize: CGFloat
    private var backgroundOpacity: CGFloat
    private var anchorY: CGFloat = 60
    private var lastTextAreaSize = NSSize.zero
    private var hovering = false
    private var toolbarPinned = false
    private var shownCameraLayout: CameraLayout?

    private let accent = NSColor(srgbRed: 1.00, green: 0.80, blue: 0.16, alpha: 1)
    private let cueTint = NSColor(srgbRed: 0.42, green: 0.80, blue: 1.00, alpha: 1)
    // Action cues are violet so they never read as plain notes; what became of each one is a colour of its own.
    private let actionTint = NSColor(srgbRed: 0.78, green: 0.62, blue: 1.00, alpha: 1)
    private let actionRunningFill = NSColor(srgbRed: 0.50, green: 0.32, blue: 0.92, alpha: 1)
    private let actionDoneTint = NSColor(srgbRed: 0.40, green: 0.90, blue: 0.55, alpha: 1)
    private let actionFailedTint = NSColor(srgbRed: 1.00, green: 0.40, blue: 0.38, alpha: 1)
    private var cueStates: [CueVisual] = []         // one per script.cues element

    private let textStorage: NSTextStorage
    private let layoutManager: NSLayoutManager
    private let textContainer: NSTextContainer
    private let textView: ScriptTextView
    private let scrollView = NSScrollView()
    private let fadeMask = CAGradientLayer()

    private let editorScroll = NSTextView.scrollableTextView()
    private var editorView: NSTextView { editorScroll.documentView as! NSTextView }

    private let toolbar = NSView()
    private let toolbarHeight: CGFloat = 34
    private let stateLabel = NSTextField(labelWithString: "")
    private let heardLabel = NSTextField(labelWithString: "")
    private let statusDot = NSView()
    private let recordingBadge = NSTextField(labelWithString: "")
    private let actionsBadge = NSTextField(labelWithString: "")
    private let progressFill = NSView()
    private let toast = NSView()
    private let toastLabel = NSTextField(labelWithString: "")

    private var micButton: IconButton!
    private var cuesButton: IconButton!
    private var actionsButton: IconButton!
    private var clickThroughButton: IconButton!
    private var captureButton: IconButton!
    private var recordButton: IconButton!
    private var pauseButton: IconButton!
    private var cameraFullButton: IconButton!
    private var cameraShownButton: IconButton!
    private var editButton: IconButton!

    private var bodyFont: NSFont { NSFont.systemFont(ofSize: fontSize, weight: .semibold) }

    // MARK: Setup

    init(frame: NSRect, fontSize: CGFloat, backgroundOpacity: CGFloat) {
        self.fontSize = fontSize
        self.backgroundOpacity = backgroundOpacity
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: frame.width, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        textStorage = storage
        layoutManager = manager
        textContainer = container
        textView = ScriptTextView(frame: NSRect(origin: .zero, size: frame.size), textContainer: container)
        super.init(frame: frame)
        setUp()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }

    private func setUp() {
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        applyBackground()

        textView.isEditable = false
        textView.isSelectable = false
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 28, height: 0)
        textView.highlightColor = accent
        textView.onClickCharacter = { [weak self] index in
            guard let self, let word = self.script.wordIndex(atCharacter: index) else { return }
            self.onAction?(.jumpToWord(word))
        }

        scrollView.documentView = textView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.wantsLayer = true
        fadeMask.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        fadeMask.locations = [0, 0.14, 0.86, 1]
        fadeMask.startPoint = CGPoint(x: 0.5, y: 0)
        fadeMask.endPoint = CGPoint(x: 0.5, y: 1)
        scrollView.layer?.mask = fadeMask
        addSubview(scrollView)

        let editor = editorView
        editor.isRichText = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.textColor = .white
        editor.insertionPointColor = .white
        editor.font = NSFont.systemFont(ofSize: 14)
        editor.textContainerInset = NSSize(width: 8, height: 8)
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editorScroll.drawsBackground = false
        editorScroll.borderType = .noBorder
        editorScroll.wantsLayer = true
        editorScroll.layer?.cornerRadius = 8
        editorScroll.layer?.borderWidth = 1
        editorScroll.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        editorScroll.isHidden = true
        addSubview(editorScroll)

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4
        statusDot.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.25).cgColor
        addSubview(statusDot)

        recordingBadge.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        recordingBadge.textColor = NSColor.systemRed
        recordingBadge.isHidden = true
        addSubview(recordingBadge)

        // Always on show while actions are armed, toolbar or no toolbar: the script can press keys.
        actionsBadge.font = NSFont.systemFont(ofSize: 10, weight: .bold)
        actionsBadge.textColor = actionTint
        actionsBadge.isHidden = true
        addSubview(actionsBadge)

        buildToolbar()
        addSubview(toolbar)

        progressFill.wantsLayer = true
        progressFill.layer?.backgroundColor = accent.withAlphaComponent(0.9).cgColor
        addSubview(progressFill)

        toast.wantsLayer = true
        toast.layer?.cornerRadius = 9
        toast.layer?.backgroundColor = NSColor(white: 0.12, alpha: 0.96).cgColor
        toast.layer?.borderWidth = 1
        toast.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        toast.alphaValue = 0
        toastLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        toastLabel.textColor = .white
        toastLabel.alignment = .center
        toastLabel.lineBreakMode = .byTruncatingTail
        toast.addSubview(toastLabel)
        addSubview(toast)

        registerForDraggedTypes([.fileURL, .string])
    }

    private func buildToolbar() {
        toolbar.wantsLayer = true
        toolbar.layer?.backgroundColor = NSColor(white: 0.05, alpha: 0.86).cgColor
        toolbar.alphaValue = 0

        stateLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        stateLabel.textColor = NSColor.white.withAlphaComponent(0.85)
        stateLabel.lineBreakMode = .byTruncatingTail
        stateLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        stateLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(260), for: .horizontal)
        heardLabel.font = NSFont.systemFont(ofSize: 11)
        heardLabel.textColor = NSColor.white.withAlphaComponent(0.45)
        heardLabel.lineBreakMode = .byTruncatingHead
        heardLabel.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        heardLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        func button(_ symbol: String, _ help: String, _ action: PrompterAction) -> IconButton {
            IconButton(symbol: symbol, help: help) { [weak self] in self?.onAction?(action) }
        }
        micButton = button("mic.slash", "Start / pause voice tracking  (\u{2303}\u{2325}\u{2318}L)", .toggleListening)
        let top = button("arrow.counterclockwise", "Back to the top  (\u{2303}\u{2325}\u{2318}R)", .restart)
        let previous = button("chevron.up", "Previous sentence  (\u{2303}\u{2325}\u{2318}\u{2191})", .moveSentence(-1))
        let next = button("chevron.down", "Next sentence  (\u{2303}\u{2325}\u{2318}\u{2193})", .moveSentence(1))
        let smaller = button("textformat.size.smaller", "Smaller text", .fontDelta(-2))
        let larger = button("textformat.size.larger", "Larger text", .fontDelta(2))
        let opacity = button("circle.lefthalf.filled", "Background opacity", .cycleOpacity)
        cuesButton = button("text.bubble", "Show / hide cues", .toggleCues)
        actionsButton = button("bolt.slash", "Arm action cues  (\u{2303}\u{2325}\u{2318}A)", .toggleActions)
        clickThroughButton = button("cursorarrow.rays", "Click-through: let clicks pass to the app underneath  (\u{2303}\u{2325}\u{2318}T)", .toggleClickThrough)
        captureButton = button("eye.slash", "Hidden from screen recordings", .toggleCaptureHidden)
        // These three are only there when they can do something: the camera pair in Screen + Camera
        // recordings, pause while a take is running.
        cameraShownButton = button("video", "Take the camera out of the picture  (\u{2303}\u{2325}\u{2318}C)", .toggleCameraShown)
        cameraFullButton = button("arrow.up.left.and.arrow.down.right", "Camera fills the screen  (\u{2303}\u{2325}\u{2318}F)", .toggleCameraFull)
        pauseButton = button("pause.circle", "Pause the recording  (\u{2303}\u{2325}\u{2318}P)", .togglePause)
        [cameraShownButton, cameraFullButton, pauseButton].forEach { $0?.isHidden = true }
        recordButton = button("record.circle", "Record the screen without this window  (\u{2303}\u{2325}\u{2318}S)", .toggleRecording)
        let open = button("folder", "Open a script\u{2026}", .openFile)
        let paste = button("doc.on.clipboard", "Use the clipboard as the script", .pasteScript)
        editButton = button("pencil", "Edit the script", .toggleEditor)
        let quit = button("xmark", "Quit Script Reader", .quit)

        let stack = NSStackView(views: [stateLabel, heardLabel, micButton, top, previous, next, smaller, larger, opacity,
                                        cuesButton, actionsButton, clickThroughButton, captureButton,
                                        cameraShownButton, cameraFullButton, pauseButton, recordButton,
                                        open, paste, editButton, quit])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 1
        stack.setCustomSpacing(8, after: stateLabel)
        stack.setCustomSpacing(8, after: heardLabel)
        stack.setCustomSpacing(10, after: next)
        stack.setCustomSpacing(10, after: actionsButton)
        stack.setCustomSpacing(10, after: recordButton)
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 2, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            stack.topAnchor.constraint(equalTo: toolbar.topAnchor),
            stack.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor),
        ])
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let b = bounds
        scrollView.frame = b
        editorScroll.frame = NSRect(x: 12, y: 12, width: max(0, b.width - 24), height: max(0, b.height - toolbarHeight - 18))
        toolbar.frame = NSRect(x: 0, y: b.height - toolbarHeight, width: b.width, height: toolbarHeight)
        statusDot.frame = NSRect(x: 12, y: 11, width: 8, height: 8)
        recordingBadge.sizeToFit()
        recordingBadge.setFrameOrigin(NSPoint(x: 26, y: 8))
        actionsBadge.sizeToFit()
        actionsBadge.setFrameOrigin(NSPoint(x: recordingBadge.isHidden ? 26 : recordingBadge.frame.maxX + 8, y: 8))
        layoutProgress()
        layoutToast()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMask.frame = scrollView.bounds
        CATransaction.commit()

        if scrollView.contentSize != lastTextAreaSize {
            lastTextAreaSize = scrollView.contentSize
            textView.setFrameOrigin(.zero)
            textView.setFrameSize(NSSize(width: scrollView.contentSize.width, height: textView.frame.height))
            updatePadding()
            refreshGeometry(animated: false)
        }
    }

    private func layoutProgress() {
        let total = max(1, script.words.count)
        let fraction = CGFloat(min(currentWord, total)) / CGFloat(total)
        progressFill.frame = NSRect(x: 0, y: bounds.height - 2, width: bounds.width * fraction, height: 2)
    }

    private func layoutToast() {
        let size = toastLabel.sizeThatFits(NSSize(width: 2000, height: 40))
        let width = min(bounds.width - 40, size.width + 24)
        toast.frame = NSRect(x: (bounds.width - width) / 2, y: 10, width: width, height: 26)
        toastLabel.frame = NSRect(x: 12, y: (26 - size.height) / 2 - 1, width: width - 24, height: size.height)
    }

    /// Keeps the current line a fixed distance from the top, with room for one faded line above it,
    /// and pads the document so the first and last lines can both reach that position.
    private func updatePadding() {
        let height = scrollView.contentSize.height
        let lineHeight = layoutManager.defaultLineHeight(for: bodyFont) + fontSize * 0.22
        anchorY = min(max(lineHeight * 1.25, height * 0.24), max(12, height - lineHeight * 1.6))
        let top = anchorY
        let bottom = max(24, height - anchorY - lineHeight)
        textView.topPadding = top
        textView.textContainerInset = NSSize(width: 28, height: (top + bottom) / 2)
        layoutManager.ensureLayout(for: textContainer)
        textView.sizeToFit()
    }

    // MARK: Content

    func setScript(_ newScript: Script, word: Int, cueStates states: [CueVisual] = []) {
        script = newScript
        cueStates = states
        currentWord = max(0, min(word, newScript.words.count))
        rebuildText()
        updatePadding()
        recolor()
        refreshGeometry(animated: false)
        layoutProgress()
    }

    /// What has become of each cue (same order as `script.cues`); only the colours change.
    func setCueStates(_ states: [CueVisual]) {
        guard states != cueStates else { return }
        cueStates = states
        recolor()
    }

    func setProgress(word: Int, animated: Bool) {
        currentWord = max(0, min(word, script.words.count))
        recolor()
        refreshGeometry(animated: animated)
        layoutProgress()
    }

    func setFontSize(_ size: CGFloat) {
        fontSize = size
        rebuildText()
        updatePadding()
        recolor()
        refreshGeometry(animated: false)
    }

    func setBackgroundOpacity(_ opacity: CGFloat) {
        backgroundOpacity = opacity
        applyBackground()
    }

    private func applyBackground() {
        layer?.backgroundColor = NSColor(white: 0.04, alpha: backgroundOpacity).cgColor
    }

    private func rebuildText() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = fontSize * 0.22
        paragraph.paragraphSpacing = fontSize * 0.42
        paragraph.lineBreakMode = .byWordWrapping
        let text = NSMutableAttributedString(string: script.display, attributes: [
            .font: bodyFont, .foregroundColor: NSColor.white, .paragraphStyle: paragraph,
        ])

        let compact = NSMutableParagraphStyle()
        compact.lineSpacing = fontSize * 0.10
        compact.paragraphSpacing = fontSize * 0.22
        compact.lineBreakMode = .byWordWrapping
        let headingFont = NSFont.systemFont(ofSize: max(11, fontSize * 0.46), weight: .heavy)
        for range in script.headingRanges {
            text.addAttributes([.font: headingFont, .kern: 1.4, .paragraphStyle: compact], range: range)
        }
        let cueFont = NSFontManager.shared.convert(NSFont.systemFont(ofSize: max(12, fontSize * 0.60), weight: .medium),
                                                   toHaveTrait: .italicFontMask)
        let full = script.display as NSString
        for range in script.cueRanges {
            text.addAttribute(.font, value: cueFont, range: range)
            // a cue on its own line gets tighter spacing; an inline cue keeps the sentence's
            if full.paragraphRange(for: range).length <= range.length + 1 {
                text.addAttribute(.paragraphStyle, value: compact, range: range)
            }
        }
        textStorage.setAttributedString(text)
    }

    /// Spoken text fades, the sentence being read is full white, the next word is highlighted.
    private func recolor() {
        let length = textStorage.length
        guard length > 0 else { return }
        let spoken = NSColor.white.withAlphaComponent(0.30)
        let upcoming = NSColor.white.withAlphaComponent(0.62)
        func paint(_ color: NSColor, _ from: Int, _ to: Int) {
            guard to > from else { return }
            layoutManager.setTemporaryAttributes([.foregroundColor: color], forCharacterRange: NSRange(location: from, length: to - from))
        }

        var boundary = length
        if currentWord < script.words.count {
            let word = script.words[currentWord]
            let sentence = script.sentences[word.sentence]
            let sentenceEnd = NSMaxRange(script.words[sentence.upperBound - 1].range)
            boundary = word.range.location
            paint(spoken, 0, boundary)
            paint(.white, boundary, sentenceEnd)
            paint(upcoming, sentenceEnd, length)
            layoutManager.addTemporaryAttribute(.foregroundColor, value: accent, forCharacterRange: word.range)
        } else {
            paint(spoken, 0, length)
        }
        for range in script.cueRanges {
            let color = cueTint.withAlphaComponent(NSMaxRange(range) <= boundary ? 0.30 : 0.95)
            layoutManager.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: range)
        }
        // Action cues, over the note colour. A cue behind the reader dims like everything else there,
        // except one that is running, failed or broken: those are the ones worth a look back.
        for (index, cue) in script.cues.enumerated() where cue.isAction && cue.range.length > 0 && NSMaxRange(cue.range) <= length {
            let state = index < cueStates.count ? cueStates[index] : (cue.isRunnable ? CueVisual.idle : .broken)
            let behind = NSMaxRange(cue.range) <= boundary
            var attributes: [NSAttributedString.Key: Any] = [:]
            switch state {
            case .note:
                continue
            case .idle:
                attributes[.foregroundColor] = actionTint.withAlphaComponent(behind ? 0.30 : 0.55)
            case .pending:
                attributes[.foregroundColor] = actionTint.withAlphaComponent(behind ? 0.30 : 1)
            case .skipped:
                attributes[.foregroundColor] = actionTint.withAlphaComponent(0.30)
            case .running:
                attributes[.foregroundColor] = NSColor.white
                attributes[.backgroundColor] = actionRunningFill
            case .done:
                attributes[.foregroundColor] = actionDoneTint.withAlphaComponent(behind ? 0.45 : 0.95)
            case .failed:
                attributes[.foregroundColor] = actionFailedTint
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                attributes[.underlineColor] = actionFailedTint
            case .broken:
                attributes[.foregroundColor] = actionFailedTint
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                attributes[.strikethroughColor] = actionFailedTint
            }
            layoutManager.addTemporaryAttributes(attributes, forCharacterRange: cue.range)
        }
        for range in script.headingRanges {
            let color = accent.withAlphaComponent(NSMaxRange(range) <= boundary ? 0.30 : 0.75)
            layoutManager.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: range)
        }
    }

    /// Moves the highlight pill and scrolls the current line to the reading position.
    private func refreshGeometry(animated: Bool) {
        guard !script.words.isEmpty, textStorage.length > 0 else {
            textView.highlightRect = .zero
            return
        }
        layoutManager.ensureLayout(for: textContainer)
        let finished = currentWord >= script.words.count
        let word = script.words[min(currentWord, script.words.count - 1)]
        let glyphs = layoutManager.glyphRange(forCharacterRange: word.range, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return }
        let origin = textView.textContainerOrigin
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
        let box = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        let baseline = line.minY + layoutManager.location(forGlyphAt: glyphs.location).y
        let font = bodyFont
        textView.highlightRect = finished ? .zero : NSRect(
            x: box.minX + origin.x, y: baseline - font.ascender + origin.y,
            width: box.width, height: font.ascender - font.descender)

        scroll(to: line.minY + origin.y - anchorY, animated: animated)
    }

    /// `y` is in the text view's own coordinates; the clip view's bounds are in its coordinates,
    /// which are offset by wherever AppKit has placed the document view.
    private func scroll(to y: CGFloat, animated: Bool) {
        let clip = scrollView.contentView
        let document = textView.frame
        let lowest = max(document.minY, document.maxY - clip.bounds.height)
        let target = NSPoint(x: clip.bounds.origin.x, y: min(max(document.minY, document.minY + y), lowest))
        guard abs(clip.bounds.origin.y - target.y) > 0.5 else { return }
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.30
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                clip.animator().setBoundsOrigin(target)
            }
        } else {
            clip.setBoundsOrigin(target)
        }
        scrollView.reflectScrolledClipView(clip)
    }

    // MARK: Status

    func setStatus(_ text: String, warning: Bool) {
        stateLabel.stringValue = text
        stateLabel.textColor = warning ? NSColor.systemOrange : NSColor.white.withAlphaComponent(0.85)
        stateLabel.toolTip = warning ? text : nil
    }

    func setHeard(_ text: String) {
        heardLabel.stringValue = text.isEmpty ? "" : "\u{201C}\(text)\u{201D}"
    }

    func setListening(_ listening: Bool, failed: Bool) {
        micButton.setSymbol(listening ? "mic.fill" : "mic.slash", tint: listening ? .systemRed : IconButton.normalTint)
        let color = failed ? NSColor.systemOrange : listening ? NSColor.systemRed : NSColor.white.withAlphaComponent(0.25)
        statusDot.layer?.backgroundColor = color.cgColor
        statusDot.alphaValue = 1
    }

    func setMicLevel(_ level: Float) {
        statusDot.alphaValue = 0.45 + 0.55 * CGFloat(level)
    }

    func setCuesShown(_ shown: Bool) {
        cuesButton.setSymbol(shown ? "text.bubble.fill" : "text.bubble")
    }

    func setClickThrough(_ on: Bool) {
        clickThroughButton.setSymbol("cursorarrow.rays", tint: on ? accent : IconButton.normalTint)
    }

    func setCaptureHidden(_ hidden: Bool) {
        captureButton.setSymbol(hidden ? "eye.slash" : "eye", tint: hidden ? IconButton.normalTint : .systemOrange)
        captureButton.toolTip = hidden ? "Hidden from screen recordings (click to make visible)"
                                       : "VISIBLE in screen recordings (click to hide)"
    }

    func setRecording(_ recording: Bool, paused: Bool = false, elapsed: String = "") {
        let live: NSColor = paused ? .systemOrange : .systemRed
        recordButton.setSymbol(recording ? "stop.circle.fill" : "record.circle", tint: recording ? live : IconButton.normalTint)
        recordButton.toolTip = recording ? "Stop and save the recording  (\u{2303}\u{2325}\u{2318}S)"
                                         : "Record the screen without this window  (\u{2303}\u{2325}\u{2318}S)"
        pauseButton.isHidden = !recording
        pauseButton.toolTip = paused ? "Carry on recording  (\u{2303}\u{2325}\u{2318}P)" : "Pause the recording  (\u{2303}\u{2325}\u{2318}P)"
        pauseButton.setSymbol(paused ? "play.circle.fill" : "pause.circle", tint: paused ? .systemOrange : IconButton.normalTint)
        recordingBadge.isHidden = !recording
        recordingBadge.textColor = live
        recordingBadge.stringValue = recording ? "\(paused ? "PAUSED" : "REC") \(elapsed)" : ""
        needsLayout = true
    }

    /// The two camera buttons. `layout` is nil outside Screen + Camera recordings, where they have nothing to do.
    func setCameraLayout(_ layout: CameraLayout?) {
        guard layout != shownCameraLayout || cameraFullButton.isHidden != (layout == nil) else { return }
        shownCameraLayout = layout
        cameraFullButton.isHidden = layout == nil
        cameraShownButton.isHidden = layout == nil
        guard let layout else { return }
        let full = layout == .full
        cameraFullButton.toolTip = full ? "Camera back to the bubble, showing the screen  (\u{2303}\u{2325}\u{2318}F)"
                                        : "Camera fills the screen: the screen itself is not shown  (\u{2303}\u{2325}\u{2318}F)"
        cameraFullButton.setSymbol(full ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                   tint: full ? accent : IconButton.normalTint)
        let hidden = layout == .hidden
        cameraShownButton.toolTip = hidden ? "Bring the camera back into the picture  (\u{2303}\u{2325}\u{2318}C)"
                                           : "Take the camera out of the picture  (\u{2303}\u{2325}\u{2318}C)"
        cameraShownButton.setSymbol(hidden ? "video.slash" : "video", tint: hidden ? .systemOrange : IconButton.normalTint)
    }

    /// The bolt in the toolbar, and a badge beside the REC badge that stays up for as long as actions are armed.
    func setActions(armed: Bool, dry: Bool) {
        actionsButton.toolTip = armed ? "Action cues are armed\(dry ? " (dry run: logged only)" : ""): click to turn them off  (\u{2303}\u{2325}\u{2318}A)"
                                      : "Arm action cues: cues written [note -> command] run as you read  (\u{2303}\u{2325}\u{2318}A)"
        actionsButton.setSymbol(armed ? "bolt.fill" : "bolt.slash", tint: armed ? actionTint : IconButton.normalTint)
        actionsBadge.isHidden = !armed
        actionsBadge.stringValue = armed ? (dry ? "\u{26A1}\u{FE0E} DRY" : "\u{26A1}\u{FE0E} ARMED") : ""
        needsLayout = true
    }

    func showToast(_ text: String, seconds: TimeInterval = 2.4) {
        toastLabel.stringValue = text
        layoutToast()
        toast.alphaValue = 1
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(fadeToast), object: nil)
        perform(#selector(fadeToast), with: nil, afterDelay: seconds)
    }

    @objc private func fadeToast() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.35
            toast.animator().alphaValue = 0
        }
    }

    // MARK: Editor

    var isEditing: Bool { !editorScroll.isHidden }

    func beginEditing(_ text: String) {
        editorView.string = text
        editorScroll.isHidden = false
        scrollView.isHidden = true
        progressFill.isHidden = true
        editButton.setSymbol("checkmark", tint: accent)
        editButton.toolTip = "Done editing"
        updateToolbarVisibility()
        window?.makeKey()
        window?.makeFirstResponder(editorView)
    }

    func endEditing() -> String {
        let text = editorView.string
        editorScroll.isHidden = true
        scrollView.isHidden = false
        progressFill.isHidden = false
        editButton.setSymbol("pencil")
        editButton.toolTip = "Edit the script"
        window?.makeFirstResponder(nil)
        updateToolbarVisibility()
        return text
    }

    // MARK: Hover toolbar

    func pinToolbar(_ pinned: Bool) {
        toolbarPinned = pinned
        updateToolbarVisibility(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        updateToolbarVisibility()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateToolbarVisibility()
    }

    private func updateToolbarVisibility(animated: Bool = true) {
        let visible: CGFloat = hovering || isEditing || toolbarPinned ? 1 : 0
        guard toolbar.alphaValue != visible else { return }
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                toolbar.animator().alphaValue = visible
            }
        } else {
            toolbar.alphaValue = visible
        }
    }

    // MARK: Drag and drop

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let url = urls.first {
            onAction?(.dropFile(url))
            return true
        }
        if let text = pasteboard.string(forType: .string) {
            onAction?(.dropText(text))
            return true
        }
        return false
    }

    // MARK: Debug

    /// Renders the view to PNG in-process (works even though the window is excluded from capture).
    func snapshotPNG() -> Data? {
        layoutSubtreeIfNeeded()
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }
}
