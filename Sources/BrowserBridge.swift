// Other files compile against Browser, Found, Failure, Automation, `supported` and every method under a
// "(contract)" mark below: keep their names, labels and types exactly as they are.
//
// What has been run, and what has not:
//   * The page script (the end of this file) and the Swift that encodes its calls and decodes its answers: in
//     headless Chromium against Tests/actions-page.html, in the page's own world and in an isolated world (which
//     is where Chrome runs AppleScript's JavaScript), at device scale 1 and 2.
//   * The AppleScript: compiled against Google Chrome's dictionary (Chrome 158). One real call has been made, to a
//     Chrome with "Allow JavaScript from Apple Events" switched off, and it came back as .javascriptDisabled.
//     NOT RUN through real Apple events: a call that brings a value back from the page, tab switching,
//     navigation, reading the title, activate.
//   * Microsoft Edge and Brave ship Chrome's dictionary unchanged, so they share its script. NEITHER HAS BEEN RUN.
//   * Arc has its own dictionary with no `active tab index`; its tab selection (`select`) is a best effort
//     written from memory of that dictionary. NEVER RUN, never even compiled against Arc.
import AppKit

/// Talks to a Chromium-family browser (Google Chrome, Edge, Brave, Arc) through its AppleScript dictionary:
/// runs JavaScript in the active tab of the front window, switches tabs, navigates.
///
/// Every instance method is MAIN-THREAD ONLY (NSAppleScript) and blocks for at most a few seconds.
/// (Called from another thread, a method hops to the main thread itself and waits, rather than crash.)
final class BrowserBridge {
    struct Browser: Equatable {
        let bundleID: String
        let name: String
    }

    /// An element located in the page.
    struct Found {
        var count: Int                  // how many elements matched, in the best match tier
        var box: CGRect                 // the chosen element, viewport CSS pixels
        var aim: CGPoint                // where a click should land, viewport CSS pixels
        var inViewport: Bool            // the aim point is inside the visible viewport
        var coveredBy: String?          // what is on top of the aim point when it is not the element itself
        var label: String               // short description for messages: <button> “3 sources”
        var page: BrowserGeometry.Page
    }

    enum Failure: Error {
        case noBrowser                      // none of the supported browsers is running
        case noWindow(String)               // the browser (name) has no window open
        case automationDenied(String)       // macOS refused Apple events to this browser (name)
        case javascriptDisabled(String)     // View › Developer › Allow JavaScript from Apple Events is off (name)
        case notFound(matches: Int)         // nothing matched (0), or fewer matches than the #N asked for
        case timedOut
        case other(String)

        /// One sentence fit for a toast, saying what the user should do where that is known.
        var message: String {
            switch self {
            case .noBrowser:
                return "Open Google Chrome (or Edge, Brave or Arc): no supported browser is running"
            case .noWindow(let name):
                return "Open a window in \(name): it has none to work in"
            case .automationDenied(let name):
                return "Allow Script Reader to control \(name) in System Settings › Privacy & Security › Automation"
            case .javascriptDisabled(let name):
                // Edge keeps its Developer menu under Tools (from memory: Edge is not installed here).
                let menu = name == "Microsoft Edge" ? "Tools" : "View"
                return "Turn on \(menu) › Developer › Allow JavaScript from Apple Events in \(name)"
            case .notFound(let matches):
                if matches == 0 { return "Nothing visible in the page matches: check the wording in the script against the page" }
                return "Only \(matches) visible \(matches == 1 ? "element matches" : "elements match"): use a lower #number in the script"
            case .timedOut:
                return "The browser did not answer in time: close any dialog it is showing, then try again"
            case .other(let text):
                return text
            }
        }
    }

    enum Automation {
        case granted, denied, notAsked, notRunning
    }

    static let supported: [Browser] = [
        Browser(bundleID: "com.google.Chrome", name: "Google Chrome"),
        Browser(bundleID: "com.microsoft.edgemac", name: "Microsoft Edge"),     // untested
        Browser(bundleID: "com.brave.Browser", name: "Brave Browser"),          // untested
        Browser(bundleID: arcBundleID, name: "Arc"),                            // untested, own dictionary
    ]

    init() {}

    // MARK: - Which browser (contract)

    /// The frontmost app if it is a supported browser; otherwise Google Chrome if it is running;
    /// otherwise the first supported browser that is running; otherwise nil.
    func browser() -> Browser? {
        onMain {
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            if let front, let match = Self.supported.first(where: { $0.bundleID == front }) { return match }
            // Google Chrome is first in `supported`, so this is "Chrome, else the first one running".
            return Self.supported.first(where: Self.isRunning)
        }
    }

    /// True when `browser()` is the frontmost application.
    var isFrontmost: Bool {
        onMain {
            guard let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
            return Self.supported.contains { $0.bundleID == front }
        }
    }

    /// macOS Automation consent for sending Apple events to a browser. Safe on any thread. With
    /// `ask` true the system may show its prompt and this blocks until it is answered: never call
    /// that on the main thread.
    static func automation(for browser: Browser, ask: Bool) -> Automation {
        guard isRunning(browser) else { return .notRunning }
        let target = NSAppleEventDescriptor(bundleIdentifier: browser.bundleID)
        guard let address = target.aeDesc else { return .notAsked }
        switch AEDeterminePermissionToAutomateTarget(address, typeWildCard, typeWildCard, ask) {
        case 0: return .granted
        case -1743: return .denied          // errAEEventNotPermitted
        case -1744: return .notAsked        // errAEEventWouldRequireUserConsent
        case -600: return .notRunning       // procNotFound
        default: return .notAsked           // unknown: the first real call will say
        }
    }

    // MARK: - The page (contract)

    /// Runs a trivial script in the front tab. Success means Apple events and page JavaScript both work.
    func probe() -> Result<Void, Failure> {
        onMain {
            guard let browser = browser() else { return .failure(.noBrowser) }
            return send(Self.quickHandler, ["1+1"], to: browser, javascript: true).flatMap { answer in
                if answer.int32Value == 2 || answer.stringValue == "2" { return .success(()) }
                return .failure(Self.unscriptable(browser.name))
            }
        }
    }

    /// Finds an element by visible text or CSS selector (exactly one of `text` / `css` is non-nil).
    /// `nth` is 1-based. `fx` / `fy` in -0.15...0.15 shift the aim point off the centre by that
    /// fraction of the element's width / height. Does not scroll. Forgets where the pointer was last seen.
    func find(text: String?, css: String?, nth: Int, fx: Double, fy: Double) -> Result<Found, Failure> {
        onMain {
            guard (text == nil) != (css == nil) else {
                return .failure(.other("A target needs a text or a css selector, and only one of the two"))
            }
            let query = Query(text: text, css: css, nth: max(1, nth))
            lastQuery = query
            return find(query, fx: fx, fy: fy)
        }
    }

    /// Starts a smooth scroll that brings the element found last to the centre of the viewport. Returns at once.
    func scrollFoundIntoView() -> Result<Void, Failure> {
        onMain {
            switch page("scroll", install: false) {
            case .failure(let failure):
                return .failure(failure)
            case .success(let reply?):
                return Self.isOK(reply) ? .success(()) : .failure(Self.failure(from: reply))
            case .success(nil):
                // The tab has loaded another document since `find`: find it again there, then scroll.
                guard let query = lastQuery else { return .failure(Self.nothingFound) }
                return find(query, fx: 0, fy: 0).flatMap { _ in
                    page("scroll", install: false).flatMap { reply in
                        guard let reply, Self.isOK(reply) else { return .failure(Self.nothingFound) }
                        return .success(())
                    }
                }
            }
        }
    }

    /// Measures the element found last again (after a scroll, or to see whether it is still moving).
    func remeasure(fx: Double, fy: Double) -> Result<Found, Failure> {
        onMain {
            switch page("remeasure", ["fx": Self.fraction(fx), "fy": Self.fraction(fy)], install: false, quick: true) {
            case .failure(let failure):
                return .failure(failure)
            case .success(let reply?):
                return Self.found(from: reply)
            case .success(nil):
                // The tab has loaded another document since `find`: look for the same thing in the new one.
                guard let query = lastQuery else { return .failure(Self.nothingFound) }
                return find(query, fx: fx, fy: fy)
            }
        }
    }

    /// Where the page last saw the pointer since the last `find`, in viewport CSS pixels; nil when it
    /// has not seen it move at all.
    func pointerSeen() -> Result<CGPoint?, Failure> {
        onMain {
            page("pointer", install: false, quick: true).map { reply in
                // No helper in the page means a new document, which cannot have seen anything since `find`.
                guard let reply, let seen = reply["seen"] as? [String: Any],
                      let x = Self.number(seen["x"]), let y = Self.number(seen["y"]) else { return nil }
                return CGPoint(x: x, y: y)
            }
        }
    }

    /// Whether the text is visible somewhere in the front tab (case-insensitive, whitespace-normalised).
    func textVisible(_ text: String) -> Result<Bool, Failure> {
        onMain {
            page("textVisible", ["text": text], install: true, quick: true).flatMap { reply in
                guard let reply, Self.isOK(reply) else { return .failure(Self.failure(from: reply ?? [:])) }
                return .success((reply["visible"] as? Bool) ?? false)
            }
        }
    }

    // MARK: - Tabs and windows (contract)

    /// Switches to the first tab, in any window, whose title or URL contains the text; raises that
    /// window and brings the browser forward. Returns the tab's title.
    /// No such tab is `.notFound(matches: 0)`.
    func selectTab(containing text: String) -> Result<String, Failure> {
        onMain {
            guard let browser = browser() else { return .failure(.noBrowser) }
            guard !text.isEmpty else { return .failure(.notFound(matches: 0)) }
            return send("picktab", [text], to: browser).map { $0.stringValue ?? "" }
        }
    }

    /// The active tab of the front window loads the URL.
    func navigate(to url: String) -> Result<Void, Failure> {
        onMain {
            // The script parser already insists on http(s); this is the last door before the browser.
            let address = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard address.hasPrefix("http://") || address.hasPrefix("https://") else {
                return .failure(.other("Only http and https addresses can be opened: fix the address in the script"))
            }
            guard let browser = browser() else { return .failure(.noBrowser) }
            return send("seturl", [url], to: browser).map { _ in () }
        }
    }

    /// Title of the active tab of the front window.
    func frontTabTitle() -> Result<String, Failure> {
        onMain {
            guard let browser = browser() else { return .failure(.noBrowser) }
            return send("fronttitle", to: browser).map { $0.stringValue ?? "" }
        }
    }

    /// Brings the browser to the front.
    func activate() -> Result<Void, Failure> {
        onMain {
            guard let browser = browser() else { return .failure(.noBrowser) }
            return send("bringforward", to: browser).map { _ in () }
        }
    }

    // MARK: - Finding, behind the contract

    private struct Query {
        var text: String?
        var css: String?
        var nth: Int
    }

    /// What `find` was last asked for, so that `remeasure` and the scroll survive the tab loading a new document.
    private var lastQuery: Query?

    private func find(_ query: Query, fx: Double, fy: Double) -> Result<Found, Failure> {
        let arguments: [String: Any] = [
            "text": query.text ?? NSNull(), "css": query.css ?? NSNull(), "nth": query.nth,
            "fx": Self.fraction(fx), "fy": Self.fraction(fy),
        ]
        return page("find", arguments, install: true, quick: true).flatMap { reply in
            guard let reply else { return .failure(Self.nothingFound) }
            return Self.found(from: reply)
        }
    }

    /// Calls one function of the page helper and decodes its answer. The call always goes first as a short
    /// expression, which answers "not installed" when the document has no helper (a new document: the tab has
    /// navigated since). With `install` the helper's source is then sent along, once, and the call made again;
    /// without it the answer is nil. So the long script travels once per document, not once per poll.
    ///
    /// `quick` is for calls made over and over while a command waits (`find`, `textVisible`, `remeasure`,
    /// `pointer`): a browser that does not answer holds the main thread for 1.5 s then, not 5.
    private func page(_ function: String, _ arguments: [String: Any] = [:], install: Bool, quick: Bool = false) -> Result<[String: Any]?, Failure> {
        var name = "The browser"
        let evaluate: (String) -> Result<String?, Failure>
        if let test = evaluateForTesting {
            evaluate = test
        } else {
            guard let browser = browser() else { return .failure(.noBrowser) }
            name = browser.name
            let handler = quick ? Self.quickHandler : "runjs"
            evaluate = { [unowned self] expression in
                self.send(handler, [expression], to: browser, javascript: true).map { $0.stringValue }
            }
        }
        func call(installing: Bool) -> Result<[String: Any]?, Failure> {
            evaluate(Self.expression(function, arguments, install: installing)).flatMap { text in
                guard let text, let reply = Self.object(from: text) else {
                    // Chrome answers `missing value` where it will not run scripts: its own pages, the web store.
                    return .failure(Self.unscriptable(name))
                }
                if !Self.isOK(reply), reply["error"] as? String == "not installed" { return .success(nil) }
                return .success(reply)
            }
        }
        let first = call(installing: false)
        if install, case .success(nil) = first { return call(installing: true) }
        return first
    }

    /// Stands in for the browser in a test: it is handed the JavaScript of each page call and gives back what
    /// the page returned (nil for anything but text). nil in the app, where the JavaScript goes to the browser
    /// as an Apple event. The tab, window and probe calls do not go through it.
    var evaluateForTesting: ((String) -> Result<String?, Failure>)?

    /// The JavaScript sent for one call. Internal, not private, so a test can run exactly what ships.
    static func expression(_ function: String, _ arguments: [String: Any], install: Bool) -> String {
        let data = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])
        let json = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        // JSON is valid JavaScript, so the arguments are data in the expression and never code.
        let call = "window.\(helperName)?window.\(helperName).run(\"\(function)\",\(json)):'{\"ok\":false,\"error\":\"not installed\"}'"
        return install ? "(function(){\n\(pageScript)\nreturn \(call);\n})()" : call
    }

    private static func object(from text: String) -> [String: Any]? {
        var value = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
        // Arc is reported to JSON-encode what a script returns once more (untested).
        if let inner = value as? String {
            value = try? JSONSerialization.jsonObject(with: Data(inner.utf8), options: [.fragmentsAllowed])
        }
        return value as? [String: Any]
    }

    private static func isOK(_ reply: [String: Any]) -> Bool {
        (reply["ok"] as? Bool) ?? false
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    /// An aim offset fit to send: finite, and never outside the element.
    private static func fraction(_ value: Double) -> Double {
        value.isFinite ? min(0.5, max(-0.5, value)) : 0
    }

    private static func found(from reply: [String: Any]) -> Result<Found, Failure> {
        guard isOK(reply) else { return .failure(failure(from: reply)) }
        guard let box = reply["box"] as? [String: Any], let aim = reply["aim"] as? [String: Any],
              let x = number(box["x"]), let y = number(box["y"]), let w = number(box["w"]), let h = number(box["h"]),
              let aimX = number(aim["x"]), let aimY = number(aim["y"]), let geometry = geometry(from: reply) else {
            return .failure(.other("The page gave an answer that could not be read: reload it and try again"))
        }
        return .success(Found(count: Int(number(reply["count"]) ?? 1),
                              box: CGRect(x: x, y: y, width: w, height: h),
                              aim: CGPoint(x: aimX, y: aimY),
                              inViewport: (reply["inViewport"] as? Bool) ?? false,
                              coveredBy: reply["coveredBy"] as? String,
                              label: (reply["label"] as? String) ?? "",
                              page: geometry))
    }

    private static func geometry(from reply: [String: Any]) -> BrowserGeometry.Page? {
        guard let page = reply["page"] as? [String: Any],
              let screenX = number(page["screenX"]), let screenY = number(page["screenY"]),
              let outerWidth = number(page["outerWidth"]), let outerHeight = number(page["outerHeight"]),
              let innerWidth = number(page["innerWidth"]), let innerHeight = number(page["innerHeight"]),
              let ratio = number(page["devicePixelRatio"]) else { return nil }
        return BrowserGeometry.Page(screenX: screenX, screenY: screenY, outerWidth: outerWidth, outerHeight: outerHeight,
                                    innerWidth: innerWidth, innerHeight: innerHeight, devicePixelRatio: ratio,
                                    visualScale: number(page["visualScale"]) ?? 1,
                                    visualLeft: number(page["visualLeft"]) ?? 0,
                                    visualTop: number(page["visualTop"]) ?? 0)
    }

    private static let nothingFound = Failure.other("Nothing has been found in this page yet: put a click or hover before this command")

    private static func unscriptable(_ name: String) -> Failure {
        .other("\(name) will not run scripts in its front tab: bring an ordinary web page to the front")
    }

    /// The page helper's own refusals (`ok` false).
    private static func failure(from reply: [String: Any]) -> Failure {
        let detail = (reply["detail"] as? String) ?? ""
        switch reply["error"] as? String {
        case "not found":
            return .notFound(matches: Int(number(reply["count"]) ?? 0))
        case "bad selector":
            return .other("The css target is not a valid selector: fix it in the script (\(detail))")
        case "nothing found", "not installed":
            return nothingFound
        default:
            return .other("The page could not be searched: reload it and try again (\(detail.isEmpty ? "no detail" : detail))")
        }
    }

    // MARK: - Apple events

    private static let arcBundleID = "company.thebrowser.Browser"
    private static let timeoutSeconds = 5
    /// For the calls that are repeated while a command waits: see `page(_:_:install:quick:)`.
    private static let quickTimeoutSeconds = 1.5
    private static let quickHandler = "runjsquick"
    private static let noWindowError = 28001
    private static let noTabError = 28002

    /// One compiled script per browser, by bundle id.
    private var scripts: [String: NSAppleScript] = [:]

    private static func isRunning(_ browser: Browser) -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleID).contains { !$0.isTerminated }
    }

    /// The handlers every call goes through. Text and JavaScript arrive as handler parameters and are never
    /// spliced into this source; the only thing templated in is the bundle id, which comes from `supported`.
    /// Internal, not private, so a test can compile it.
    static func scriptSource(for browser: Browser) -> String {
        let app = "application id \"\(browser.bundleID)\""
        // Chrome, Edge and Brave: a window's `active tab index`. Arc has no such property; its tabs take `select`.
        let showTab = browser.bundleID == arcBundleID
            ? "tell tab tabNumber of window windowNumber to select"
            : "set active tab index of window windowNumber to tabNumber"
        return """
        on runjs(theCode)
        	with timeout of \(timeoutSeconds) seconds
        		tell \(app) to execute (active tab of front window) javascript theCode
        	end timeout
        end runjs

        on runjsquick(theCode)
        	with timeout of \(quickTimeoutSeconds) seconds
        		tell \(app) to execute (active tab of front window) javascript theCode
        	end timeout
        end runjsquick

        on seturl(theAddress)
        	with timeout of \(timeoutSeconds) seconds
        		tell \(app) to set URL of (active tab of front window) to theAddress
        	end timeout
        end seturl

        on fronttitle()
        	with timeout of \(timeoutSeconds) seconds
        		tell \(app) to return title of (active tab of front window)
        	end timeout
        end fronttitle

        on bringforward()
        	with timeout of \(timeoutSeconds) seconds
        		tell \(app) to activate
        	end timeout
        end bringforward

        on countwindows()
        	with timeout of \(timeoutSeconds) seconds
        		tell \(app) to return (count of windows)
        	end timeout
        end countwindows

        on picktab(theNeedle)
        	with timeout of \(timeoutSeconds) seconds
        		tell \(app)
        			set windowTotal to count of windows
        			if windowTotal is 0 then error "no window" number \(noWindowError)
        			repeat with windowNumber from 1 to windowTotal
        				-- two events a window, not two a tab
        				try
        					set tabTitles to title of every tab of window windowNumber
        					set tabAddresses to URL of every tab of window windowNumber
        				on error errorText number errorNumber
        					-- a window with no tabs to list is skipped; a refusal or a timeout is not
        					if errorNumber is in {-1743, -1712, -600, -609} then error errorText number errorNumber
        					set tabTitles to {}
        					set tabAddresses to {}
        				end try
        				repeat with tabNumber from 1 to (count of tabTitles)
        					set isMatch to false
        					ignoring case
        						if (item tabNumber of tabTitles) contains theNeedle then set isMatch to true
        						if (not isMatch) and tabNumber <= (count of tabAddresses) then
        							if (item tabNumber of tabAddresses) contains theNeedle then set isMatch to true
        						end if
        					end ignoring
        					if isMatch then
        						set tabTitle to item tabNumber of tabTitles
        						\(showTab)
        						try
        							if minimized of window windowNumber then set minimized of window windowNumber to false
        						end try
        						try
        							set index of window windowNumber to 1
        						end try
        						activate
        						return tabTitle
        					end if
        				end repeat
        			end repeat
        		end tell
        	end timeout
        	error "no tab" number \(noTabError)
        end picktab
        """
    }

    private func script(for browser: Browser) -> Result<NSAppleScript, Failure> {
        if let ready = scripts[browser.bundleID] { return .success(ready) }
        var error: NSDictionary?
        guard let script = NSAppleScript(source: Self.scriptSource(for: browser)), script.compileAndReturnError(&error) else {
            let detail = (error?[NSAppleScript.errorMessage] as? String) ?? "no detail"
            return .failure(.other("Script Reader cannot talk to \(browser.name): its scripting dictionary was not understood (\(detail))"))
        }
        scripts[browser.bundleID] = script
        return .success(script)
    }

    /// Calls one handler of the browser's script with text parameters, as a subroutine Apple event.
    private func send(_ handler: String, _ parameters: [String] = [], to browser: Browser,
                      javascript: Bool = false) -> Result<NSAppleEventDescriptor, Failure> {
        // `tell application id` launches an application that is not running. Never do that.
        guard Self.isRunning(browser) else { return .failure(.noBrowser) }
        let script: NSAppleScript
        switch self.script(for: browser) {
        case .success(let ready): script = ready
        case .failure(let failure): return .failure(failure)
        }

        let (answer, error) = Self.call(handler, parameters, in: script)
        if let error { return .failure(failure(from: error, browser: browser, javascript: javascript)) }
        return .success(answer)
    }

    /// The subroutine Apple event itself: handler name and a list of parameters, sent to the compiled script.
    /// Internal, not private, so a test can send one to a script that talks to no application.
    static func call(_ handler: String, _ parameters: [String], in script: NSAppleScript) -> (NSAppleEventDescriptor, NSDictionary?) {
        let event = NSAppleEventDescriptor(eventClass: code("ascr"),            // kASAppleScriptSuite
                                           eventID: code("psbr"),               // kASSubroutineEvent
                                           targetDescriptor: nil,
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        // AppleScript stores handler names in lower case, and that is how they must be asked for.
        event.setDescriptor(NSAppleEventDescriptor(string: handler.lowercased()), forKeyword: code("snam"))    // keyASSubroutineName
        let list = NSAppleEventDescriptor.list()
        for (index, parameter) in parameters.enumerated() {
            list.insert(NSAppleEventDescriptor(string: parameter), at: index + 1)
        }
        event.setDescriptor(list, forKeyword: keyDirectObject)
        var error: NSDictionary?
        let answer = script.executeAppleEvent(event, error: &error)
        return (answer, error)
    }

    private func failure(from error: NSDictionary, browser: Browser, javascript: Bool) -> Failure {
        let number = (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
        let message = (error[NSAppleScript.errorMessage] as? String) ?? (error[NSAppleScript.errorBriefMessage] as? String) ?? ""

        if number == -1743 { return .automationDenied(browser.name) }           // errAEEventNotPermitted
        // Chrome's own error 12 is "JavaScript unsupported"; its wording follows Chrome's language, hence both tests.
        if message.range(of: "JavaScript through AppleScript", options: .caseInsensitive) != nil
            || message.range(of: "Allow JavaScript from Apple Events", options: .caseInsensitive) != nil
            || (javascript && number == 12) {
            return .javascriptDisabled(browser.name)
        }
        switch number {
        case -1712:                                                             // errAETimeout
            // The first event to a browser waits behind the system's consent prompt, and times out there.
            switch Self.automation(for: browser, ask: false) {
            case .denied, .notAsked: return .automationDenied(browser.name)
            case .notRunning: return .noBrowser
            case .granted: return .timedOut
            }
        case -600, -609, -10810:                                                // not running, connection lost, could not launch
            return .noBrowser
        case Self.noWindowError:
            return .noWindow(browser.name)
        case Self.noTabError:
            return .notFound(matches: 0)
        case -1728, -1719:                                                      // no such object, index out of range
            if windowCount(of: browser) == 0 { return .noWindow(browser.name) }
            return .other("\(browser.name) has no tab to work in: open the page in an ordinary window")
        default:
            let detail = message.isEmpty ? "error \(number)" : message
            return .other("\(browser.name) refused: \(detail)")
        }
    }

    private func windowCount(of browser: Browser) -> Int? {
        guard Self.isRunning(browser), case .success(let script) = script(for: browser) else { return nil }
        let (answer, error) = Self.call("countwindows", [], in: script)
        return error == nil ? Int(answer.int32Value) : nil
    }

    private static func code(_ text: String) -> FourCharCode {
        text.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) }
    }

    /// NSAppleScript belongs to the main thread.
    private func onMain<T>(_ body: () -> T) -> T {
        Thread.isMainThread ? body() : DispatchQueue.main.sync(execute: body)
    }

    // MARK: - The page script

    private static let helperName = "__scriptReader_v1"     // the same name as NAME in the script below

    /// Installs a helper object on `window`, once per document, and does nothing when it is already there.
    /// Everything between the JS-BEGIN and JS-END lines is the JavaScript, exactly as it is sent.
    ///
    /// Coordinates are CSS pixels in the top-level viewport throughout: an element inside a same-origin
    /// frame has the frame's offset (its box, border and padding) added. Frames that are scaled or rotated
    /// with CSS transforms are not allowed for, and cross-origin frames cannot be looked into at all.
    static let pageScript = #"""
    // JS-BEGIN
    (function () {
      'use strict';
      var NAME = '__scriptReader_v1';
      if (window[NAME]) { return; }

      // What a person clicks. It also decides when the thing on top of a target is only the target's own wrapper.
      var INTERACTIVE = 'a,button,input,textarea,select,summary,label,[role=button],[role=tab],[role=menuitem],' +
        '[role=link],[role=option],[onclick],[tabindex]';
      // What can match without any text of its own.
      var NAMED = 'input,textarea,select,[aria-label],[aria-labelledby],[title],[placeholder]';
      // localName, not tagName: lower case whatever the kind of document.
      var SKIP = { script: 1, style: 1, noscript: 1, template: 1, head: 1 };
      // Inputs whose value is not on show. A password's value is never read.
      var UNSEEN = { password: 1, hidden: 1, checkbox: 1, radio: 1, file: 1, color: 1, range: 1 };
      var HUGE = 20000;
      var state = { el: null, textOnly: false, count: 0, query: null, pointer: null };
      var heard = new WeakSet();

      // ---- text

      function fold(s) {
        return String(s == null ? '' : s)
          .replace(/[‘’‚′]/g, "'")
          .replace(/[“”„″]/g, '"')
          .replace(/[​-‍⁠﻿­]/g, '')
          .toLowerCase();
      }
      function norm(s) { return fold(s).replace(/\s+/g, ' ').trim(); }
      function squash(s) { return fold(s).replace(/\s+/g, ''); }
      function tidy(s) { return String(s == null ? '' : s).replace(/\s+/g, ' ').trim(); }

      // What a form control shows, or null when el is not one.
      function controlText(el) {
        var tag = el.localName;
        if (tag === 'textarea') { return el.value; }
        if (tag === 'select') {
          var chosen = el.selectedOptions && el.selectedOptions[0];
          return chosen ? chosen.text : '';
        }
        if (tag === 'input') {
          var type = String(el.getAttribute('type') || 'text').toLowerCase();
          return UNSEEN[type] ? '' : el.value;
        }
        return null;
      }

      function names(el, out) {
        var v = el.getAttribute('aria-label');
        if (v) { out.push(v); }
        v = el.getAttribute('aria-labelledby');
        if (v) {
          var root = el.getRootNode(), ids = v.split(/\s+/), parts = [];
          for (var i = 0; i < ids.length; i++) {
            var ref = ids[i] && root.getElementById ? root.getElementById(ids[i]) : null;
            if (ref) { parts.push(ref.textContent); }
          }
          if (parts.length) { out.push(parts.join(' ')); }
        }
        v = el.getAttribute('title');
        if (v) { out.push(v); }
        v = el.getAttribute('placeholder');
        if (v) { out.push(v); }
      }

      // 0 exact, 1 starts with, 2 contains, 3 no match. innerText is the costly part, so it is read only on request.
      function tierOf(el, needle, readText) {
        var list = [], shownValue = controlText(el);
        if (shownValue !== null) { list.push(shownValue); }
        else if (readText) { list.push(el.innerText != null ? el.innerText : el.textContent); }
        names(el, list);
        var best = 3;
        for (var i = 0; i < list.length && best > 0; i++) {
          var s = norm(list[i]);
          var at = s ? s.indexOf(needle) : -1;
          var tier = at < 0 ? 3 : s.length === needle.length ? 0 : at === 0 ? 1 : 2;
          if (tier < best) { best = tier; }
        }
        return best;
      }

      function hasOwnText(el) {
        for (var n = el.firstChild; n; n = n.nextSibling) {
          if (n.nodeType === 3 && /\S/.test(n.data)) { return true; }
        }
        return false;
      }

      function describe(el) {
        var out = '<' + String(el.localName || '?');
        var first = tidy(el.getAttribute('class')).split(' ')[0];
        if (el.id) { out += '#' + el.id; } else if (first) { out += '.' + first; }
        out += '>';
        var list = [], shownValue = controlText(el);
        list.push(shownValue !== null ? shownValue : String(el.textContent || '').slice(0, 400));
        names(el, list);
        for (var i = 0; i < list.length; i++) {
          var s = tidy(list[i]);
          if (s) { return out + ' “' + (s.length > 30 ? s.slice(0, 29) + '…' : s) + '”'; }
        }
        return out;
      }

      // ---- frames and the composed tree

      // A frame is { win, x, y, clip }: the window, where its viewport sits in the top-level viewport, and the
      // part of the top-level viewport that can show it.
      function topFrame() {
        var v = window.visualViewport;
        var clip = v ? { l: v.offsetLeft, t: v.offsetTop, r: v.offsetLeft + v.width, b: v.offsetTop + v.height }
                     : { l: 0, t: 0, r: window.innerWidth, b: window.innerHeight };
        return { win: window, x: 0, y: 0, clip: clip };
      }

      function listen(win) {
        try {
          var doc = win.document;
          if (heard.has(doc)) { return; }
          heard.add(doc);
          win.addEventListener('mousemove', function (e) {
            if (e.isTrusted) { state.pointer = { win: win, x: e.clientX, y: e.clientY }; }
          }, { capture: true, passive: true });
        } catch (e) { /* a frame we may not touch */ }
      }

      function childFrame(el, frame, mustShow) {
        var doc = null, win = null;
        try { doc = el.contentDocument; win = el.contentWindow; } catch (e) { /* cross-origin */ }
        if (!doc || !win) { return null; }
        var r = el.getBoundingClientRect();
        if (mustShow && !shown(el, r)) { return null; }
        var cs = frame.win.getComputedStyle(el);
        var pl = parseFloat(cs.paddingLeft) || 0, pt = parseFloat(cs.paddingTop) || 0;
        var pr = parseFloat(cs.paddingRight) || 0, pb = parseFloat(cs.paddingBottom) || 0;
        var x = frame.x + r.left + el.clientLeft + pl, y = frame.y + r.top + el.clientTop + pt;
        var c = frame.clip;
        listen(win);
        return { doc: doc, frame: { win: win, x: x, y: y, clip: {
          l: Math.max(c.l, x), t: Math.max(c.t, y),
          r: Math.min(c.r, x + el.clientWidth - pl - pr), b: Math.min(c.b, y + el.clientHeight - pt - pb) } } };
      }

      function frameFor(win) {
        if (win === window) { return topFrame(); }
        var host = null;
        try { host = win.frameElement; } catch (e) { /* gone, or not ours */ }
        if (!host || !host.isConnected) { return null; }
        var outer = frameFor(host.ownerDocument.defaultView);
        var child = outer ? childFrame(host, outer, false) : null;
        return child ? child.frame : null;
      }

      // One step up the composed tree: out of a shadow root to its host, out of a frame to the frame element.
      function parentOf(node) {
        var p = node.parentNode;
        if (!p) { return null; }
        if (p.nodeType === 11) { return p.host || null; }
        if (p.nodeType === 9) {
          try { return p.defaultView ? p.defaultView.frameElement : null; } catch (e) { return null; }
        }
        return p;
      }
      function within(inner, outer) {
        for (var n = inner; n; n = parentOf(n)) { if (n === outer) { return true; } }
        return false;
      }

      // Every element of the page in composed document order: a shadow tree right after its host, a same-origin
      // frame's document right after the frame element. enter(root, frame) returns the visitor for that root
      // (or null); a visitor that returns true stops the walk.
      function walk(enter) {
        var stop = false;
        (function inside(root, frame) {
          var visit = enter(root, frame);
          var all = root.querySelectorAll('*');
          for (var i = 0; i < all.length && !stop; i++) {
            var el = all[i];
            if (visit && visit(el, frame) === true) { stop = true; return; }
            if (el.shadowRoot) { inside(el.shadowRoot, frame); }
            else if (el.localName === 'iframe' || el.localName === 'frame') {
              var child = childFrame(el, frame, true);
              if (child) { inside(child.doc, child.frame); }
            }
          }
        })(document, topFrame());
      }

      // ---- visible, enabled

      function shown(el, r) {
        if (!(r.width > 0 && r.height > 0)) { return false; }
        if (el.checkVisibility) { return el.checkVisibility({ visibilityProperty: true, checkVisibilityCSS: true }); }
        var cs = el.ownerDocument.defaultView.getComputedStyle(el);
        return cs.display !== 'none' && cs.visibility === 'visible';
      }
      function enabled(el) {
        return !el.closest(':disabled,[aria-disabled="true"],[inert]');
      }

      // ---- candidates

      // The elements of one root whose textContent could hold the needle (holds() is asked about the text with
      // its whitespace taken out), each with the length of that text. textContent is cheap, and no element outside
      // this set can match by its text.
      function hotMap(root, holds) {
        var hot = new Map();
        (function down(node) {
          for (var k = node.firstElementChild; k; k = k.nextElementSibling) {
            if (SKIP[k.localName]) { continue; }
            var t = k.textContent || '';
            if (holds(squash(t))) { hot.set(k, t.length); down(k); }
          }
        })(root);
        return hot;
      }
      // No child holds the whole needle: the text is this element's own, or runs across its children.
      function isSmallest(el, hot) {
        for (var k = el.firstElementChild; k; k = k.nextElementSibling) { if (hot.has(k)) { return false; } }
        return true;
      }

      // Drop every candidate that has another candidate inside it.
      function deepest(list) {
        var outer = new Set();
        for (var i = 0; i < list.length; i++) {
          for (var p = parentOf(list[i].el); p && !outer.has(p); p = parentOf(p)) { outer.add(p); }
        }
        return list.filter(function (c) { return !outer.has(c.el); });
      }

      function usable(el, any) {
        return shown(el, el.getBoundingClientRect()) && (any || enabled(el));
      }

      // Matches for a text: best tier only, deepest only, in document order. Elements are read in full (innerText)
      // only where holds() says the needle could be; `byName` also lets elements match by aria-label, title,
      // placeholder or value. `any` stops at the first visible match of any tier, enabled or not.
      function search(needle, holds, byName, any) {
        var tiers = [[], [], []];
        walk(function (root) {
          var hot = hotMap(root, holds);
          var named = new Set(root.querySelectorAll(NAMED));
          if (!hot.size && !(byName && named.size)) { return null; }
          return function (el) {
            var tier, textOnly = false;
            if (hot.has(el)) {
              var smallest = isSmallest(el, hot);
              // A candidate is something a person clicks, something with a name, or the text itself: the element
              // whose own text it is, or the smallest one that holds all of it.
              if (!el.matches(INTERACTIVE) && !named.has(el)) {
                if (!smallest && !hasOwnText(el)) { return; }
                textOnly = true;
              }
              if (!usable(el, any)) { return; }
              // A page-sized wrapper that happens to be focusable is not a button with that text.
              tier = tierOf(el, needle, smallest || hot.get(el) <= HUGE);
            } else {
              if (!byName || !named.has(el)) { return; }
              tier = tierOf(el, needle, false);     // names and values are cheap to read, so before the layout questions
              if (tier > 2 || !usable(el, any)) { return; }
            }
            if (tier > 2) { return; }
            tiers[tier].push({ el: el, textOnly: textOnly });
            return any;
          };
        });
        if (any) { return tiers[0].concat(tiers[1], tiers[2]); }
        return deepest(tiers[0].length ? tiers[0] : tiers[1].length ? tiers[1] : tiers[2]);
      }

      function byText(text, any) {
        var needle = norm(text);
        if (!needle) { return []; }
        var pre = squash(needle);
        var list = search(needle, function (t) { return t.indexOf(pre) >= 0; }, true, any);
        var words = needle.split(' ');
        if (!list.length && words.length > 1) {
          // Nothing reads as the needle straight off. It still can where the page hides something between two
          // of its words: look again wherever the words come in order, close together.
          var loose = new RegExp(words.map(function (w) { return w.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'); }).join('[\\s\\S]{0,200}?'));
          list = search(needle, function (t) { return loose.test(t); }, false, any);
        }
        return list;
      }

      function byCSS(selector) {
        var list = [];
        walk(function (root) {
          var hits = new Set(root.querySelectorAll(selector));
          if (!hits.size) { return null; }
          return function (el) {
            if (hits.has(el) && shown(el, el.getBoundingClientRect()) && enabled(el)) { list.push({ el: el, textOnly: false }); }
          };
        });
        return list;
      }

      // ---- measuring

      // The box to aim at, in the element's own viewport.
      function rectOf(el, textOnly) {
        var own = el.getBoundingClientRect();
        var pieces = el.getClientRects();
        if (pieces.length > 1) {
          // An inline element wrapped over several lines: the middle of the whole can be empty. Take the biggest piece.
          var best = null;
          for (var i = 0; i < pieces.length; i++) {
            var p = pieces[i];
            if (p.width > 0 && p.height > 0 && (!best || p.width * p.height > best.width * best.height)) { best = p; }
          }
          return best || own;
        }
        if (textOnly) {
          // Chosen for its text alone: aim at the text, not at the middle of a block that may be mostly empty.
          var range = el.ownerDocument.createRange();
          range.selectNodeContents(el);
          var c = range.getBoundingClientRect();
          var l = Math.max(own.left, c.left), t = Math.max(own.top, c.top);
          var r = Math.min(own.right, c.right), b = Math.min(own.bottom, c.bottom);
          if (r - l >= 1 && b - t >= 1) { return { left: l, top: t, width: r - l, height: b - t }; }
        }
        return own;
      }

      // The innermost element at a point of the top-level viewport, through shadow roots and same-origin frames.
      function hitAt(x, y) {
        var doc = document, frame = topFrame(), found = null;
        for (var depth = 0; depth < 16; depth++) {
          var el = doc.elementFromPoint(x - frame.x, y - frame.y);
          if (!el) { break; }
          while (el.shadowRoot) {
            var inner = el.shadowRoot.elementFromPoint(x - frame.x, y - frame.y);
            if (!inner || inner === el || inner.getRootNode() !== el.shadowRoot) { break; }
            el = inner;
          }
          found = el;
          if (el.localName !== 'iframe' && el.localName !== 'frame') { break; }
          var child = childFrame(el, frame, false);
          if (!child) { break; }
          doc = child.doc;
          frame = child.frame;
        }
        return found;
      }

      // True when an ancestor that scrolls or clips hides the point (in el's own viewport): the element has to
      // be scrolled to, which is not the same as being covered.
      function clippedAt(el, x, y) {
        var doc = el.ownerDocument, win = doc.defaultView;
        var position = win.getComputedStyle(el).position;
        var p = el.assignedSlot || el.parentNode;
        while (p) {
          if (p.nodeType === 11) { p = p.host; continue; }
          if (p.nodeType !== 1 || p === doc.body || p === doc.documentElement || position === 'fixed') { break; }
          var cs = win.getComputedStyle(p);
          // An absolutely positioned box is not clipped by ancestors that are not its containing block.
          if (!(position === 'absolute' && cs.position === 'static')) {
            if (cs.display !== 'contents' && (cs.overflowX !== 'visible' || cs.overflowY !== 'visible')) {
              var r = p.getBoundingClientRect();
              if (x < r.left || x > r.right || y < r.top || y > r.bottom) { return true; }
            }
            position = cs.position;
          }
          p = p.assignedSlot || p.parentNode;
        }
        return false;
      }
      function scrolledOut(el, aim) {
        for (var n = el; n; ) {
          var win = n.ownerDocument.defaultView, frame = win ? frameFor(win) : null;
          if (!frame) { return false; }
          if (clippedAt(n, aim.x - frame.x, aim.y - frame.y)) { return true; }
          if (win === window) { return false; }
          n = win.frameElement;
        }
        return false;
      }

      function alive(el) {
        var win = el.isConnected ? el.ownerDocument.defaultView : null;
        return win ? frameFor(win) : null;
      }

      // Runs the remembered query. Returns a refusal, or null with state.el set.
      function locate() {
        var q = state.query;
        state.el = null;
        if (!q) { return { ok: false, error: 'nothing found' }; }
        var list;
        if (q.css != null) {
          try { list = byCSS(q.css); } catch (e) { return { ok: false, error: 'bad selector', detail: String((e && e.message) || e) }; }
        } else {
          list = byText(q.text, false);
        }
        state.count = list.length;
        if (list.length < q.nth) { return { ok: false, error: 'not found', count: list.length }; }
        state.el = list[q.nth - 1].el;
        state.textOnly = list[q.nth - 1].textOnly;
        return null;
      }

      function offset(v) {
        v = Number(v);
        return isFinite(v) ? Math.max(-0.5, Math.min(0.5, v)) : 0;
      }

      function measure(a, fresh) {
        var el = state.el;
        if (!el) { return { ok: false, error: 'nothing found' }; }
        var frame = alive(el);
        var r = frame ? rectOf(el, state.textOnly) : null;
        if (!r || !(r.width > 0 && r.height > 0)) {
          // The page has redrawn it or hidden it since it was found: look once more.
          if (fresh) { return { ok: false, error: 'not found', count: 0 }; }
          return locate() || measure(a, true);
        }
        var box = { x: r.left + frame.x, y: r.top + frame.y, w: r.width, h: r.height };
        var aim = { x: box.x + box.w / 2 + offset(a.fx) * box.w, y: box.y + box.h / 2 + offset(a.fy) * box.h };
        var c = frame.clip;
        var inViewport = aim.x >= c.l && aim.x < c.r && aim.y >= c.t && aim.y < c.b;
        var coveredBy = null;
        if (inViewport) {
          var top = hitAt(aim.x, aim.y);
          if (top && top !== el && !within(top, el)) {
            if (scrolledOut(el, aim)) { inViewport = false; }
            else if (!(within(el, top) && top.matches(INTERACTIVE))) { coveredBy = describe(top); }
          }
        }
        return { ok: true, count: state.count, box: box, aim: aim, inViewport: inViewport, coveredBy: coveredBy,
                 label: describe(el) };
      }

      // ---- what the app calls

      var api = {
        // { text | css, nth, fx, fy }
        find: function (a) {
          state.pointer = null;
          state.query = { text: a.text, css: a.css, nth: Math.max(1, a.nth | 0) };
          return locate() || measure(a, true);
        },
        // { fx, fy }
        remeasure: function (a) {
          return measure(a, false);
        },
        scroll: function () {
          if (state.el && !alive(state.el)) {
            var refusal = locate();
            if (refusal) { return refusal; }
          }
          if (!state.el) { return { ok: false, error: 'nothing found' }; }
          state.el.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'smooth' });
          return { ok: true };
        },
        pointer: function () {
          var p = state.pointer, frame = p ? frameFor(p.win) : null;
          return { ok: true, seen: frame ? { x: p.x + frame.x, y: p.y + frame.y } : null };
        },
        // { text }
        textVisible: function (a) {
          // The same search `find` makes, so that what can be waited for can then be clicked.
          return { ok: true, visible: byText(a.text, true).length > 0 };
        }
      };

      function page() {
        var v = window.visualViewport;
        return { screenX: window.screenX, screenY: window.screenY,
                 outerWidth: window.outerWidth, outerHeight: window.outerHeight,
                 innerWidth: window.innerWidth, innerHeight: window.innerHeight,
                 devicePixelRatio: window.devicePixelRatio,
                 visualScale: v ? v.scale : 1, visualLeft: v ? v.offsetLeft : 0, visualTop: v ? v.offsetTop : 0 };
      }

      Object.defineProperty(window, NAME, { configurable: true, value: {
        version: 1,
        // Always answers with JSON text: { ok: true, ... } or { ok: false, error, ... }, plus `page`.
        run: function (name, args) {
          var out;
          try { out = api[name](args || {}); }
          catch (e) { out = { ok: false, error: 'exception', detail: String((e && e.message) || e) }; }
          try { out.page = page(); } catch (e) { /* answer without it */ }
          return JSON.stringify(out);
        }
      } });
      listen(window);
    })();
    // JS-END
    """#
}
