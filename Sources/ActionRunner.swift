// A fixed interface shared by several workstreams: the names, labels and types declared by the contract
// (PointerStyle, Settings, Host, Outcome, settings, init, run, canPostEvents) must stay exactly as they are.
import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Carries out one command: key presses, typing, pointer travel and clicks, scrolling, and the
/// browser commands (through BrowserBridge). It knows nothing about scripts, cues or arming.
///
/// Everything that reaches outside the process goes through a replaceable property (`post`,
/// `pointerLocation`, `sleep`, `now`, `random`, `page`, `displays`, `openURL`, `locateApp`,
/// `bringForward`, `isFrontApp`), so a dry mode or a test can stand in for the real thing.
final class ActionRunner {
    enum PointerStyle: String {
        case glide          // the pointer travels like a hand on a mouse
        case instant        // warp and click, for takes recorded without the pointer
    }

    struct Settings {
        var pointerStyle: PointerStyle = .glide
        var pointerSpeed: Double = 1.0      // multiplies travel time (0.5 is twice as fast)
        var findTimeout: Double = 3.0       // how long click / hover / scroll to wait for their target to appear
        var verifyPointer = true            // ask the page where it saw the pointer before clicking
    }

    /// What the runner needs from the rest of the app. Every closure is called on the main thread.
    struct Host {
        /// true: the script panel lets the mouse through; false: back to the user's own click-through setting.
        var setPanelPassThrough: (Bool) -> Void
        /// This app's own visible windows that a click must not land on (camera bubble, Studio):
        /// a name for the message and a frame in global points, origin top-left of the primary display.
        var obstructions: () -> [(name: String, frame: CGRect)]
        /// Top-left corner of the display being recorded, in the same global points (for `at X,Y`).
        var displayOrigin: () -> CGPoint
        /// A remark worth showing that is not a failure (a docked DevTools panel, say).
        var warn: (String) -> Void
    }

    enum Outcome: Equatable {
        case done
        case failed(String)     // one sentence for a toast
        case cancelled
    }

    var settings = Settings()

    // MARK: - Seams

    /// The page operations the runner uses. BrowserBridge is the real one (the conformance is at the
    /// end of this file); a test puts a fake in `page`. Only ever called on the main thread.
    protocol WebPage: AnyObject {
        func browser() -> BrowserBridge.Browser?
        var isFrontmost: Bool { get }
        func find(text: String?, css: String?, nth: Int, fx: Double, fy: Double) -> Result<BrowserBridge.Found, BrowserBridge.Failure>
        func scrollFoundIntoView() -> Result<Void, BrowserBridge.Failure>
        func remeasure(fx: Double, fy: Double) -> Result<BrowserBridge.Found, BrowserBridge.Failure>
        func pointerSeen() -> Result<CGPoint?, BrowserBridge.Failure>
        func textVisible(_ text: String) -> Result<Bool, BrowserBridge.Failure>
        func selectTab(containing text: String) -> Result<String, BrowserBridge.Failure>
        func navigate(to url: String) -> Result<Void, BrowserBridge.Failure>
        func activate() -> Result<Void, BrowserBridge.Failure>
    }

    /// One display: its frame in global points (origin top-left of the primary display, y down: the
    /// space CGEvent uses) and its backing scale.
    struct Display: Equatable {
        var frame: CGRect
        var scale: Double
    }

    /// The browser page. Main thread.
    var page: WebPage
    /// Sends one event to the system. Called on the runner's thread. Replace it and nothing real is posted.
    var post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
    /// Where the pointer is now, in global points. Runner's thread.
    var pointerLocation: () -> CGPoint = { CGEvent(source: nil)?.location ?? .zero }
    /// Blocks for a while (never longer than about 10 ms per call). A fake must advance `now` by the same amount.
    var sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    /// A monotonic clock, in seconds. All pacing and every timeout is measured on it.
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// A number in the range: every human-looking variation (gaps, bow, aim offset) comes from here.
    var random: (ClosedRange<Double>) -> Double = { Double.random(in: $0) }
    /// The displays. Main thread.
    var displays: () -> [Display] = ActionRunner.currentDisplays
    /// `open <url>`: true when the system accepted it. Main thread.
    var openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// `app "<name>"`: where the app is, by name or bundle id; nil when there is none. Main thread.
    var locateApp: (String) -> URL? = ActionRunner.locateApp
    /// `app "<name>"`: asks the system to bring the app forward; returns at once. Main thread.
    var bringForward: (URL) -> Void = ActionRunner.openApp
    /// `app "<name>"`: whether that app is the frontmost one now. Main thread.
    var isFrontApp: (URL) -> Bool = ActionRunner.isFront
    /// Whether this app has the keyboard: it is the active app, or one of its windows is key (the
    /// script panel can be key while another app is active). Main thread.
    var holdsKeyboard: () -> Bool = ActionRunner.appHoldsKeyboard
    /// Hands the keyboard back to the app being demoed; returns at once. Main thread. The app supplies it.
    var giveUpKeyboard: () -> Void = {}

    private let host: Host
    private let source = CGEventSource(stateID: .hidSystemState)
    private var warnedAboutFurniture = false

    init(bridge: BrowserBridge, host: Host) {
        self.page = bridge
        self.host = host
    }

    // MARK: - Running

    /// Runs one command to completion. BLOCKING: call it off the main thread. `cancelled` is polled
    /// every few milliseconds (also while the pointer is moving) and must be safe to call from any thread.
    /// A mouse button that has gone down always comes back up, cancelled or not.
    func run(_ command: ActionCommand, cancelled: @escaping () -> Bool) -> Outcome {
        let context = Context(settings: settings, cancelled: cancelled)
        do {
            try context.check()
            try perform(command, context)
            return .done
        } catch Stop.cancelled {
            return .cancelled
        } catch Stop.failed(let message) {
            return .failed(message)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Whether this process may post keyboard and mouse events (Accessibility). With `prompt` true,
    /// macOS shows the dialog that leads to System Settings when it may not.
    static func canPostEvents(prompt: Bool) -> Bool {
        guard prompt else { return AXIsProcessTrusted() && CGPreflightPostEventAccess() }
        // The key is kAXTrustedCheckOptionPrompt, spelled out because the global is not concurrency-safe.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        let mayPost = CGRequestPostEventAccess()
        return trusted && mayPost
    }

    private enum Stop: Error {
        case cancelled
        case failed(String)
    }

    private struct Context {
        let settings: Settings
        let cancelled: () -> Bool

        func check() throws {
            if cancelled() { throw Stop.cancelled }
        }
    }

    private func perform(_ command: ActionCommand, _ context: Context) throws {
        switch command {
        case .key(let combo, let times):
            try pressKey(combo, times: times, context)
        case .type(let text):
            try typeText(text, context)
        case .click(let target, let count):
            try pointerCommand(target, clicks: count >= 2 ? 2 : 1, context)
        case .hover(let target):
            try pointerCommand(target, clicks: 0, context)
        case .scrollBy(let points):
            try scrollBy(points, context)
        case .scrollTo(let target):
            try scrollTo(target, context)
        case .open(let address):
            try open(address)
        case .goto(let address):
            guard ActionRunner.webURL(address) != nil else { throw Stop.failed("goto only takes http and https addresses") }
            try ask { $0.navigate(to: address) }
        case .tab(let text):
            try selectTab(text, context)
        case .app(let name):
            try activateApp(name, context)
        case .wait(let seconds):
            try pause(seconds, context)
        case .waitFor(let text, let timeout):
            try waitFor(text, timeout: timeout, context)
        }
    }

    // MARK: - Keys and typing

    /// The flags a real keyboard sends with this combination. They are always set outright, never
    /// inherited from the keyboard's current state: the user may be holding a modifier.
    static func flags(for combo: KeyCombo) -> CGEventFlags {
        var flags: CGEventFlags = []
        if combo.command { flags.insert(.maskCommand) }
        if combo.shift { flags.insert(.maskShift) }
        if combo.option { flags.insert(.maskAlternate) }
        if combo.control { flags.insert(.maskControl) }
        switch Int(combo.keyCode) {
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
            flags.insert([.maskSecondaryFn, .maskNumericPad])
        case kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
             kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
             kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_Help:
            flags.insert(.maskSecondaryFn)
        default:
            break
        }
        return flags
    }

    /// `key` and `type` go to whatever has the keyboard. While that is this app (the Studio is in
    /// front, or the script panel kept the keyboard after its editor closed) a scripted ⌘Q would quit
    /// Script Reader itself: hand the keyboard back, and refuse to press anything if that does not work.
    private func keepKeyboardElsewhere(_ context: Context) throws {
        guard onMain({ holdsKeyboard() }) else { return }
        onMain { giveUpKeyboard() }
        let giveUp = now() + 0.6
        while onMain({ holdsKeyboard() }) {
            if now() >= giveUp { throw Stop.failed("Script Reader has the keyboard: click the app you are demoing first") }
            try pause(0.05, context)
        }
        try pause(0.05, context)        // the other app's key window settles in
    }

    private func pressKey(_ combo: KeyCombo, times: Int, _ context: Context) throws {
        try keepKeyboardElsewhere(context)
        let flags = ActionRunner.flags(for: combo)
        for press in 0..<max(1, times) {
            if press > 0 { try pause(random(0.11...0.19), context) }
            try keyStroke(code: combo.keyCode, flags: flags, unicode: nil, hold: random(0.03...0.05), context)
        }
    }

    private func typeText(_ text: String, _ context: Context) throws {
        try keepKeyboardElsewhere(context)
        let characters = Array(text)
        for (index, character) in characters.enumerated() {
            let hold = random(0.012...0.028)
            switch character {
            case "\n", "\r", "\r\n":
                try keyStroke(code: CGKeyCode(kVK_Return), flags: [], unicode: nil, hold: hold, context)
            case "\t":
                try keyStroke(code: CGKeyCode(kVK_Tab), flags: [], unicode: nil, hold: hold, context)
            default:
                try keyStroke(code: 0, flags: [], unicode: Array(String(character).utf16), hold: hold, context)
            }
            guard index < characters.count - 1 else { break }
            // 35 to 90 ms from one key going down to the next, a little longer after a space or punctuation.
            var gap = random(0.035...0.09)
            if character.isWhitespace || character.isPunctuation { gap += random(0.04...0.11) }
            try pause(max(0.005, gap - hold), context)
        }
    }

    /// Key down, a short hold, key up. The key comes up even when the hold is cancelled.
    private func keyStroke(code: CGKeyCode, flags: CGEventFlags, unicode: [UniChar]?, hold: TimeInterval, _ context: Context) throws {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
            throw Stop.failed("couldn’t make a key event")
        }
        for event in [down, up] {
            event.flags = flags
            if let unicode { event.keyboardSetUnicodeString(stringLength: unicode.count, unicodeString: unicode) }
        }
        try context.check()
        post(down)
        let held = Result { try pause(hold, context) }
        post(up)
        try held.get()
    }

    // MARK: - Pointer

    private func pointerCommand(_ target: ActionTarget, clicks: Int, _ context: Context) throws {
        try withPanelPassThrough(context) {
            switch target {
            case .point(let x, let y):
                let origin = onMain { host.displayOrigin() }
                let aim = CGPoint(x: origin.x + x, y: origin.y + y)
                try checkClear(aim, what: "the point \(ActionRunner.plain(x)),\(ActionRunner.plain(y))")
                try travel(to: aim, context)
                try pause(random(0.09...0.16), context)
                try click(at: aim, count: clicks, context)
            case .text, .css:
                try webPointerCommand(target, clicks: clicks, context)
            }
        }
    }

    private func webPointerCommand(_ target: ActionTarget, clicks: Int, _ context: Context) throws {
        let name = ActionRunner.name(of: target)
        let fx = random(-0.15...0.15)
        let fy = random(-0.15...0.15)

        // 1. Find it, waiting a little for it to appear.
        var found = try find(target, fx: fx, fy: fy, context)

        // 2. Bring it into view and wait for the page to stop moving.
        if !found.inViewport || found.coveredBy != nil {
            try ask { $0.scrollFoundIntoView() }
            found = try waitUntilStill(found, fx: fx, fy: fy, context)
            if let cover = found.coveredBy { throw Stop.failed("\(name) is covered by \(cover)") }
            if !found.inViewport { throw Stop.failed("couldn’t scroll \(name) into view") }
        }

        // 3. The browser has to be in front, or the click only brings it forward.
        if !onMain({ page.isFrontmost }) {
            try ask { $0.activate() }
            let giveUp = now() + 3
            while now() < giveUp, !onMain({ page.isFrontmost }) { try pause(0.05, context) }
            if !onMain({ page.isFrontmost }) { throw Stop.failed("the browser didn’t come to the front") }
            try pause(0.15, context)
            found = try ask { $0.remeasure(fx: fx, fy: fy) }
            if let cover = found.coveredBy { throw Stop.failed("\(name) is covered by \(cover)") }
            if !found.inViewport { throw Stop.failed("couldn’t scroll \(name) into view") }
        }

        // 4. Page pixels to screen points.
        let scale = ActionRunner.backingScale(of: found.page, displays: onMain { displays() })
        warnAboutFurniture(found.page, scale: scale)
        let converted = BrowserGeometry.screenPoint(clientX: Double(found.aim.x), clientY: Double(found.aim.y),
                                                    page: found.page, backingScale: scale)
        var aim = CGPoint(x: converted.x, y: converted.y)
        try checkClear(aim, what: name)

        // 5. Travel, then ask the page where it saw the pointer, and correct once if it is off.
        try travel(to: aim, context)
        let settle = random(0.09...0.16)
        let firstLook = min(0.06, settle)
        try pause(firstLook, context)
        if context.settings.verifyPointer {
            let unseen = "the page didn’t see the pointer arrive: is the browser window covered or on another Space?"
            // A window that has only just come forward can miss the first moves: wiggle and look again.
            var look = try ask({ $0.pointerSeen() })
            var tries = 0
            while look == nil, tries < 5 {
                tries += 1
                let aside = CGPoint(x: aim.x + 1, y: aim.y)
                try shortMove(from: aim, to: aside, context)
                try shortMove(from: aside, to: aim, context)
                try pause(0.1, context)
                look = try ask({ $0.pointerSeen() })
            }
            guard let seen = look else { throw Stop.failed(unseen) }
            let dx = Double(found.aim.x - seen.x)
            let dy = Double(found.aim.y - seen.y)
            if (dx * dx + dy * dy).squareRoot() > 2 {
                let pointsPerPixel = BrowserGeometry.zoom(found.page, backingScale: scale) * found.page.visualScale
                let nudged = CGPoint(x: aim.x + dx * pointsPerPixel, y: aim.y + dy * pointsPerPixel)
                try checkClear(nudged, what: name)
                try shortMove(from: aim, to: nudged, context)
                aim = nudged
                try pause(0.04, context)
                guard let again = try ask({ $0.pointerSeen() }) else { throw Stop.failed(unseen) }
                if !found.box.insetBy(dx: -0.5, dy: -0.5).contains(again) {
                    throw Stop.failed("the pointer couldn’t be lined up with \(name): is a panel docked in the browser window?")
                }
            }
        }
        try pause(settle - firstLook, context)
        try click(at: aim, count: clicks, context)
    }

    /// The script panel floats above everything, so it lets the mouse through for the length of the command.
    /// (While actions are armed the app keeps it that way between commands too: `false` here only ends
    /// this command's own claim, see PrompterController.setActionPassThrough.)
    private func withPanelPassThrough(_ context: Context, _ body: () throws -> Void) throws {
        onMain { host.setPanelPassThrough(true) }
        defer { onMain { host.setPanelPassThrough(false) } }
        try pause(0.03, context)
        try body()
    }

    /// Fails when a click at the point would land on one of this app's own windows, or nowhere.
    private func checkClear(_ point: CGPoint, what: String) throws {
        let (blocks, screens) = onMain { (host.obstructions(), displays()) }
        if let block = blocks.first(where: { $0.frame.contains(point) }) {
            throw Stop.failed("\(what) is under \(ActionRunner.withArticle(block.name))")
        }
        if !screens.isEmpty, !screens.contains(where: { $0.frame.contains(point) }) {
            throw Stop.failed("\(what) is not on any display")
        }
    }

    /// Moves the pointer from where it is to the point: a bowed, eased glide, or one jump.
    private func travel(to target: CGPoint, _ context: Context) throws {
        try context.check()
        let start = pointerLocation()
        let distance = Double(hypot(target.x - start.x, target.y - start.y))
        if distance <= 2 {
            // Already there. Step off a couple of points and come back, so the page still sees a move.
            let side: CGFloat = random(0...1) < 0.5 ? -1 : 1
            let away = CGPoint(x: target.x + side * CGFloat(random(2...3)), y: target.y + CGFloat(random(1...2)))
            move(to: away)
            try pause(0.024, context)
            move(to: target)
            return
        }
        if context.settings.pointerStyle == .instant {
            move(to: target)
            return
        }
        let speed = context.settings.pointerSpeed.isFinite ? max(0.05, context.settings.pointerSpeed) : 1
        let duration = PointerPath.duration(distance: distance, speed: speed)
        let bow = random(0.05...0.12) * (random(0...1) < 0.5 ? -1 : 1)
        let path = PointerPath.points(from: PointerPath.Point(x: Double(start.x), y: Double(start.y)),
                                      to: PointerPath.Point(x: Double(target.x), y: Double(target.y)),
                                      duration: duration, rate: ActionRunner.pointerRate, bow: bow)
        let began = now()
        for (step, point) in path.enumerated() {
            try context.check()
            move(to: step == path.count - 1 ? target : CGPoint(x: point.x, y: point.y))
            sleepUntil(began + Double(step + 1) / ActionRunner.pointerRate)
        }
    }

    /// A small straight correction, eased, at the same event rate as a glide.
    private func shortMove(from start: CGPoint, to target: CGPoint, _ context: Context) throws {
        let distance = Double(hypot(target.x - start.x, target.y - start.y))
        let steps = min(max(Int((distance / 4).rounded()), 3), 24)
        let began = now()
        for step in 1...steps {
            try context.check()
            let t = CGFloat(PointerPath.ease(Double(step) / Double(steps)))
            move(to: step == steps ? target : CGPoint(x: start.x + (target.x - start.x) * t, y: start.y + (target.y - start.y) * t))
            sleepUntil(began + Double(step) / ActionRunner.pointerRate)
        }
    }

    /// Mouse down, a short hold, mouse up, `count` times. The button comes up even when the hold is cancelled.
    private func click(at point: CGPoint, count: Int, _ context: Context) throws {
        guard count > 0 else { return }
        for number in 1...count {
            if number > 1 { try pause(random(0.08...0.14), context) }
            guard let down = mouseEvent(.leftMouseDown, at: point, clickState: Int64(number)),
                  let up = mouseEvent(.leftMouseUp, at: point, clickState: Int64(number)) else {
                throw Stop.failed("couldn’t make a mouse event")
            }
            try context.check()
            post(down)
            let held = Result { try pause(random(0.055...0.095), context) }
            post(up)
            try held.get()
        }
    }

    private func move(to point: CGPoint) {
        if let event = mouseEvent(.mouseMoved, at: point, clickState: 0) { post(event) }
    }

    private func mouseEvent(_ type: CGEventType, at point: CGPoint, clickState: Int64) -> CGEvent? {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { return nil }
        event.flags = []        // a modifier the user happens to hold must not turn this into a ⌘-click
        if clickState > 0 { event.setIntegerValueField(.mouseEventClickState, value: clickState) }
        return event
    }

    private static let pointerRate: Double = 120

    // MARK: - Scrolling

    private func scrollBy(_ points: Double, _ context: Context) throws {
        try withPanelPassThrough(context) {
            // Wheel events go to whatever is under the pointer.
            let pointer = pointerLocation()
            if let block = onMain({ host.obstructions() }).first(where: { $0.frame.contains(pointer) }) {
                throw Stop.failed("the pointer is over \(ActionRunner.withArticle(block.name)), so the scroll can’t reach the page")
            }
            guard points.isFinite else { return }
            let total = Int(min(abs(points), 1_000_000).rounded())
            guard total > 0 else { return }
            let direction = points > 0 ? -1 : 1         // negative wheel values scroll down
            let duration = min(max(0.25 + Double(total) / 1500, 0.3), 1.2)
            let steps = max(1, Int((duration * ActionRunner.scrollRate).rounded()))
            let began = now()
            var sent = 0
            for step in 1...steps {
                try context.check()
                let goal = step == steps ? total : Int((Double(total) * PointerPath.ease(Double(step) / Double(steps))).rounded())
                if goal > sent, let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1,
                                                    wheel1: Int32(direction * (goal - sent)), wheel2: 0, wheel3: 0) {
                    event.flags = []    // ⇧ would turn it sideways, ⌃ would zoom the screen
                    post(event)
                    sent = goal
                }
                sleepUntil(began + Double(step) / ActionRunner.scrollRate)
            }
        }
    }

    private func scrollTo(_ target: ActionTarget, _ context: Context) throws {
        if case .point = target { throw Stop.failed("scroll to needs a text or css target, not a point") }
        try withPanelPassThrough(context) {
            let found = try find(target, fx: 0, fy: 0, context)
            try ask { $0.scrollFoundIntoView() }
            let settled = try waitUntilStill(found, fx: 0, fy: 0, context)
            if !settled.inViewport { throw Stop.failed("couldn’t scroll \(ActionRunner.name(of: target)) into view") }
        }
    }

    private static let scrollRate: Double = 60

    // MARK: - The page

    /// `find`, tried again every 200 ms until `findTimeout` while nothing matches.
    private func find(_ target: ActionTarget, fx: Double, fy: Double, _ context: Context) throws -> BrowserBridge.Found {
        let text: String?
        let css: String?
        let nth: Int
        switch target {
        case .text(let value, let number): (text, css, nth) = (value, nil, max(1, number))
        case .css(let value, let number): (text, css, nth) = (nil, value, max(1, number))
        case .point: throw Stop.failed("a point has nothing to find in the page")
        }
        let began = now()
        while true {
            try context.check()
            switch onMain({ page.find(text: text, css: css, nth: nth, fx: fx, fy: fy) }) {
            case .success(let found):
                return found
            case .failure(.notFound(let matches)):
                if now() - began >= context.settings.findTimeout {
                    let name = ActionRunner.name(of: target)
                    if matches > 0, matches < nth {
                        throw Stop.failed("only \(matches) \(matches == 1 ? "match" : "matches") for \(name) (asked for #\(nth))")
                    }
                    throw Stop.failed("couldn’t find \(name) in \(browserName())")
                }
                try pause(0.2, context)
            case .failure(let failure):
                throw Stop.failed(failure.message)
            }
        }
    }

    /// Measures every 50 ms until the box is unchanged twice in a row, for at most 1.5 s.
    private func waitUntilStill(_ first: BrowserBridge.Found, fx: Double, fy: Double, _ context: Context) throws -> BrowserBridge.Found {
        var current = first
        var unchanged = 0
        let giveUp = now() + 1.5
        while unchanged < 2, now() < giveUp {
            try pause(0.05, context)
            let next = try ask { $0.remeasure(fx: fx, fy: fy) }
            unchanged = ActionRunner.sameBox(next.box, current.box) ? unchanged + 1 : 0
            current = next
        }
        return current
    }

    private func waitFor(_ text: String, timeout: Double, _ context: Context) throws {
        let began = now()
        var timedOutLast = false
        while true {
            try context.check()
            var trouble: String?
            let answer = onMain({ page.textVisible(text) })
            var timedOut = false
            if case .failure(.timedOut) = answer { timedOut = true }
            // Each unanswered call holds the main thread for its whole timeout: two in a row is a browser
            // that is not going to answer (a dialog is up), and asking on would freeze the app in bursts.
            if timedOut, timedOutLast { throw Stop.failed(BrowserBridge.Failure.timedOut.message) }
            timedOutLast = timedOut
            switch answer {
            case .success(true):
                return
            case .success(false):
                break
            case .failure(let failure):
                switch failure {
                case .noBrowser, .automationDenied, .javascriptDisabled:
                    throw Stop.failed(failure.message)      // waiting will not mend these
                default:
                    trouble = failure.message               // a page that is still loading may refuse for a moment
                }
            }
            if now() - began >= timeout {
                throw Stop.failed(trouble ?? "“\(text)” didn’t appear within \(ActionRunner.plain(timeout)) s")
            }
            try pause(0.25, context)
        }
    }

    private func selectTab(_ text: String, _ context: Context) throws {
        switch onMain({ page.selectTab(containing: text) }) {
        case .success:
            // The next command may be a key press: give the browser a moment to be the frontmost app.
            let giveUp = now() + 3
            while now() < giveUp, !onMain({ page.isFrontmost }) { try pause(0.05, context) }
            if !onMain({ page.isFrontmost }) { throw Stop.failed("the browser didn’t come to the front") }
            try pause(0.15, context)
        case .failure(.notFound):
            throw Stop.failed("no tab matching “\(text)” in \(browserName())")
        case .failure(let failure):
            throw Stop.failed(failure.message)
        }
    }

    /// Calls the page on the main thread; a failure becomes the command's failure, in the bridge's words.
    @discardableResult
    private func ask<T>(_ call: (WebPage) -> Result<T, BrowserBridge.Failure>) throws -> T {
        switch onMain({ call(page) }) {
        case .success(let value): return value
        case .failure(let failure): throw Stop.failed(failure.message)
        }
    }

    private func browserName() -> String {
        onMain { page.browser()?.name } ?? "the browser"
    }

    /// Says so, once, when the window has furniture the conversion does not know about.
    private func warnAboutFurniture(_ page: BrowserGeometry.Page, scale: Double) {
        guard !warnedAboutFurniture else { return }
        guard BrowserGeometry.sideGap(page, backingScale: scale) > 8 || BrowserGeometry.topChrome(page, backingScale: scale) > 220 else { return }
        warnedAboutFurniture = true
        onMain { host.warn("DevTools or a side panel looks docked in the browser window, which can make clicks land off target: close or undock it") }
    }

    // MARK: - Other commands

    private func open(_ address: String) throws {
        guard let url = ActionRunner.webURL(address) else { throw Stop.failed("open only takes http and https addresses") }
        if !onMain({ openURL(url) }) { throw Stop.failed("couldn’t open “\(address)”") }
    }

    private func activateApp(_ name: String, _ context: Context) throws {
        guard let url = onMain({ locateApp(name) }) else { throw Stop.failed("no app called “\(name)”") }
        onMain { bringForward(url) }
        let giveUp = now() + 5
        while !onMain({ isFrontApp(url) }) {
            if now() >= giveUp { throw Stop.failed("“\(name)” didn’t come to the front") }
            try pause(0.05, context)
        }
    }

    // MARK: - Time and threads

    /// A cancellable sleep, in slices of about 10 ms.
    private func pause(_ seconds: TimeInterval, _ context: Context) throws {
        let end = now() + (seconds.isFinite ? max(0, seconds) : 0)
        while true {
            try context.check()
            let left = end - now()
            if left <= 0 { return }
            sleep(min(left, 0.01))
        }
    }

    /// Sleeps to a point on the clock, so a run of steps keeps its rate whatever each step cost.
    private func sleepUntil(_ due: TimeInterval) {
        let left = due - now()
        if left > 0 { sleep(min(left, 0.05)) }
    }

    private func onMain<T>(_ work: () -> T) -> T {
        Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
    }

    // MARK: - Helpers

    /// The target as it appears in messages: “3 sources”.
    private static func name(of target: ActionTarget) -> String {
        switch target {
        case .text(let value, _), .css(let value, _): return "“\(value)”"
        case .point(let x, let y): return "the point \(plain(x)),\(plain(y))"
        }
    }

    /// 20 for 20.0, 2.5 for 2.5.
    private static func plain(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e9 ? String(Int(value)) : String(format: "%g", value)
    }

    private static func withArticle(_ name: String) -> String {
        name.lowercased().hasPrefix("the ") ? name : "the \(name)"
    }

    private static func sameBox(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.5 && abs(a.minY - b.minY) < 0.5 && abs(a.width - b.width) < 0.5 && abs(a.height - b.height) < 0.5
    }

    private static func webURL(_ address: String) -> URL? {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host != nil else { return nil }
        return url
    }

    /// A Cocoa screen frame (origin bottom-left of the primary display, y up) in global points
    /// (origin top-left of the primary display, y down).
    static func globalFrame(cocoaFrame frame: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }

    /// The displays as NSScreen has them. Main thread.
    static func currentDisplays() -> [Display] {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return [] }       // the first screen is the one with the origin
        return screens.map {
            Display(frame: globalFrame(cocoaFrame: $0.frame, primaryHeight: primary.frame.height), scale: Double($0.backingScaleFactor))
        }
    }

    /// The backing scale of the display the browser window is on: the one that holds its top-left
    /// corner, else its centre, else most of it, else the primary display.
    static func backingScale(of page: BrowserGeometry.Page, displays: [Display]) -> Double {
        let window = CGRect(x: page.screenX, y: page.screenY, width: max(1, page.outerWidth), height: max(1, page.outerHeight))
        if let display = displays.first(where: { $0.frame.contains(window.origin) }) { return display.scale }
        if let display = displays.first(where: { $0.frame.contains(CGPoint(x: window.midX, y: window.midY)) }) { return display.scale }
        func overlap(_ display: Display) -> CGFloat {
            let shared = display.frame.intersection(window)
            return shared.isNull ? 0 : shared.width * shared.height
        }
        if let display = displays.max(by: { overlap($0) < overlap($1) }), overlap(display) > 0 { return display.scale }
        return displays.first?.scale ?? 2
    }

    /// Finds an app by name or bundle id: running apps first, then the usual folders, then LaunchServices.
    static func locateApp(_ name: String) -> URL? {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return nil }
        let bare = wanted.lowercased().hasSuffix(".app") ? String(wanted.dropLast(4)) : wanted
        func same(_ a: String?, _ b: String) -> Bool { a?.caseInsensitiveCompare(b) == .orderedSame }

        func matches(_ app: NSRunningApplication) -> Bool {
            same(app.localizedName, bare) || same(app.bundleIdentifier, wanted)
                || same(app.bundleURL?.deletingPathExtension().lastPathComponent, bare)
        }
        let running = NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.pathExtension == "app" }
        if let app = running.first(where: { $0.activationPolicy == .regular && matches($0) }) ?? running.first(where: matches) {
            return app.bundleURL
        }

        let files = FileManager.default
        let folders = ["/Applications", "/System/Applications", "/Applications/Utilities", "/System/Applications/Utilities",
                       NSHomeDirectory() + "/Applications"]
        for folder in folders {
            let path = "\(folder)/\(bare).app"
            if files.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        }
        // One folder down (a vendor's folder inside Applications).
        for folder in folders {
            for entry in (try? files.contentsOfDirectory(atPath: folder)) ?? [] where !entry.hasSuffix(".app") && !entry.hasPrefix(".") {
                let path = "\(folder)/\(entry)/\(bare).app"
                if files.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
            }
        }

        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: wanted) { return url }
        // LaunchServices by name. The modern API only looks up bundle ids; the old call still answers.
        let byName = NSSelectorFromString("fullPathForApplication:")
        if NSWorkspace.shared.responds(to: byName),
           let path = NSWorkspace.shared.perform(byName, with: bare)?.takeUnretainedValue() as? String, !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    /// Brings an app forward (launching it if need be). More dependable than
    /// NSRunningApplication.activate when this app is not the frontmost one.
    static func openApp(_ url: URL) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: nil)
    }

    /// The default for `holdsKeyboard`. Main thread.
    static func appHoldsKeyboard() -> Bool {
        if NSApp.isActive || NSApp.keyWindow != nil || NSApp.windows.contains(where: { $0.isKeyWindow }) { return true }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
    }

    static func isFront(_ url: URL) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        if let frontURL = front.bundleURL, frontURL.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path { return true }
        if let id = front.bundleIdentifier, let wanted = Bundle(url: url)?.bundleIdentifier { return id == wanted }
        return false
    }
}

extension BrowserBridge: ActionRunner.WebPage {}
