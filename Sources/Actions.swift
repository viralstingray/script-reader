// Action cues: the model, the command parser, the firing rules and the pointer / browser geometry.
// Foundation only, so the unit tests build without AppKit. The declarations in this file are an
// interface the runner, the browser bridge and the panel compile against: keep the names, cases,
// parameter labels and return types exactly as they are.
import Foundation

// MARK: - Commands

/// What a pointer command aims at.
enum ActionTarget: Equatable {
    /// A visible element whose text, aria-label, title, placeholder or value matches. `nth` is 1-based (`#2`).
    case text(String, nth: Int)
    /// A CSS selector. `nth` is 1-based.
    case css(String, nth: Int)
    /// Points from the top-left corner of the display being recorded.
    case point(x: Double, y: Double)
}

struct KeyCombo: Equatable {
    var key: String             // canonical lower-case name: "right", "a", "f5", "space", "/"
    var keyCode: UInt16         // macOS virtual key code (kVK_*)
    var command = false
    var shift = false
    var option = false
    var control = false
}

enum ActionCommand: Equatable {
    case key(KeyCombo, times: Int)              // `next` / `prev` parse to key right / key left
    case type(String)
    case click(ActionTarget, count: Int)        // count 2 is a double-click
    case hover(ActionTarget)
    case scrollBy(Double)                       // points; positive scrolls down (shows what is below)
    case scrollTo(ActionTarget)                 // never .point
    case open(String)                           // http(s) URL, default browser
    case goto(String)                           // http(s) URL, front browser tab navigates
    case tab(String)
    case app(String)
    case wait(Double)                           // seconds
    case waitFor(String, timeout: Double)       // default timeout 20
}

extension ActionCommand {
    /// Canonical one-line text for logs, lint and events.json: `click "3 sources" #2`, `key cmd+shift+f x3`.
    /// It parses back to the same command.
    var summary: String {
        switch self {
        case .key(let combo, let times):
            return "key " + ActionText.combo(combo) + (times == 1 ? "" : " x\(times)")
        case .type(let text):
            return "type " + ActionText.quote(text)
        case .click(let target, let count):
            return (count >= 2 ? "double-click " : "click ") + ActionText.target(target)
        case .hover(let target):
            return "hover " + ActionText.target(target)
        case .scrollBy(let points):
            return "scroll " + (points < 0 ? "up " : "down ") + ActionText.number(abs(points))
        case .scrollTo(let target):
            return "scroll to " + ActionText.target(target)
        case .open(let url):
            return "open " + ActionText.url(url)
        case .goto(let url):
            return "goto " + ActionText.url(url)
        case .tab(let text):
            return "tab " + ActionText.quote(text)
        case .app(let name):
            return "app " + ActionText.quote(name)
        case .wait(let seconds):
            return "wait " + ActionText.number(seconds)
        case .waitFor(let text, let timeout):
            return "wait for " + ActionText.quote(text) + (timeout == ActionParser.defaultWaitTimeout ? "" : " " + ActionText.number(timeout))
        }
    }

    /// True when running it talks to the browser (text / css targets, goto, tab, wait for).
    var needsBrowser: Bool {
        switch self {
        case .click(let target, _), .hover(let target), .scrollTo(let target):
            if case .point = target { return false }
            return true
        case .goto, .tab, .waitFor:
            return true
        case .key, .type, .scrollBy, .open, .app, .wait:
            return false
        }
    }

    /// True when it moves the pointer or scrolls under it (click, double-click, hover, scroll).
    var usesPointer: Bool {
        switch self {
        case .click, .hover, .scrollBy, .scrollTo:
            return true
        case .key, .type, .open, .goto, .tab, .app, .wait, .waitFor:
            return false
        }
    }
}

/// How commands are written out again.
private enum ActionText {
    static func quote(_ text: String) -> String {
        var out = "\""
        for character in text {
            switch character {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\t": out += "\\t"
            case _ where character.isNewline: out += "\\n"
            default: out.append(character)
            }
        }
        return out + "\""
    }

    static func number(_ value: Double) -> String {
        let text = String(value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }

    static func target(_ target: ActionTarget) -> String {
        switch target {
        case .text(let text, let nth): return quote(text) + (nth > 1 ? " #\(nth)" : "")
        case .css(let selector, let nth): return "css " + quote(selector) + (nth > 1 ? " #\(nth)" : "")
        case .point(let x, let y): return "at " + number(x) + "," + number(y)
        }
    }

    static func url(_ url: String) -> String {
        url.contains { $0.isWhitespace || $0 == ";" || ActionLexer.isQuote($0) } ? quote(url) : url
    }

    static func combo(_ combo: KeyCombo) -> String {
        var parts: [String] = []
        if combo.command { parts.append("cmd") }
        if combo.control { parts.append("ctrl") }
        if combo.option { parts.append("opt") }
        if combo.shift, combo.key != "plus" { parts.append("shift") }      // `plus` already means shift + "="
        parts.append(combo.key)
        let text = parts.joined(separator: "+")
        return text.contains(";") ? quote(text) : text
    }
}

/// Splits a command list into commands, and each command into bare words and quoted strings.
private enum ActionLexer {
    enum Token {
        case word(String)
        case quoted(String)

        var text: String {
            switch self {
            case .word(let text), .quoted(let text): return text
            }
        }
        var word: String? {
            if case .word(let text) = self { return text }
            return nil
        }
        var quoted: String? {
            if case .quoted(let text) = self { return text }
            return nil
        }
    }

    private static let straight: Set<Character> = ["\""]
    private static let curly: Set<Character> = ["\u{201C}", "\u{201D}"]     // editors curl quotes without asking

    static func isQuote(_ character: Character) -> Bool {
        straight.contains(character) || curly.contains(character)
    }

    /// One token list per command. Empty commands (`a;; b`, a trailing `;`) are dropped.
    static func commands(_ source: String) throws -> [[Token]] {
        let characters = Array(source)
        var lists: [[Token]] = []
        var current: [Token] = []
        var word = ""
        var i = 0
        while i < characters.count {
            let character = characters[i]
            let quote = isQuote(character)
            if quote || character == ";" || character.isWhitespace {
                if !word.isEmpty {
                    current.append(.word(word))
                    word = ""
                }
            }
            if character == ";" {
                if !current.isEmpty { lists.append(current) }
                current = []
                i += 1
            } else if character.isWhitespace {
                i += 1
            } else if quote {
                // A straight opener closes on a straight quote and a curly one on a curly quote. When the
                // other half was typed in the other style, the first quote of that style closes it.
                let same = straight.contains(character) ? straight : curly
                let other = straight.contains(character) ? curly : straight
                guard let (text, end) = scan(characters, from: i + 1, closers: same)
                        ?? scan(characters, from: i + 1, closers: other) else {
                    throw ActionParser.Failure(message: "missing closing quote")
                }
                current.append(.quoted(text))
                i = end + 1
            } else {
                word.append(character)
                i += 1
            }
        }
        if !word.isEmpty { current.append(.word(word)) }
        if !current.isEmpty { lists.append(current) }
        return lists
    }

    /// The text up to the first unescaped closer, and where that closer is.
    private static func scan(_ characters: [Character], from start: Int, closers: Set<Character>) -> (String, Int)? {
        var text = ""
        var i = start
        while i < characters.count {
            let character = characters[i]
            if character == "\\", i + 1 < characters.count {
                let next = characters[i + 1]
                switch next {
                case "\\": text.append("\\")
                case "n": text.append("\n")
                case "t": text.append("\t")
                case _ where isQuote(next): text.append(next)
                default:                            // not an escape: CSS uses backslashes too
                    text.append(character)
                    text.append(next)
                }
                i += 2
            } else if closers.contains(character) {
                return (text, i)
            } else {
                text.append(character == "\r\n" || character == "\r" ? "\n" : character)       // one kind of line break
                i += 1
            }
        }
        return nil
    }
}

/// Key names and their macOS virtual key codes (kVK_* in HIToolbox/Events.h).
private enum KeyTable {
    /// Lower-case name or alias -> canonical name and key code.
    static let keys: [String: (name: String, code: UInt16)] = {
        var table: [String: (name: String, code: UInt16)] = [:]
        func add(_ code: UInt16, _ names: String...) {
            for name in names { table[name] = (names[0], code) }
        }
        let letters: [(String, UInt16)] = [
            ("a", 0), ("s", 1), ("d", 2), ("f", 3), ("h", 4), ("g", 5), ("z", 6), ("x", 7), ("c", 8), ("v", 9),
            ("b", 11), ("q", 12), ("w", 13), ("e", 14), ("r", 15), ("y", 16), ("t", 17), ("o", 31), ("u", 32),
            ("i", 34), ("p", 35), ("l", 37), ("j", 38), ("k", 40), ("n", 45), ("m", 46),
        ]
        let digits: [(String, UInt16)] = [
            ("1", 18), ("2", 19), ("3", 20), ("4", 21), ("5", 23), ("6", 22), ("7", 26), ("8", 28), ("9", 25), ("0", 29),
        ]
        let functionKeys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (name, code) in letters + digits { add(code, name) }
        for (index, code) in functionKeys.enumerated() { add(code, "f\(index + 1)") }
        add(123, "left")
        add(124, "right")
        add(125, "down")
        add(126, "up")
        add(49, "space")
        add(36, "return", "enter")
        add(48, "tab")
        add(53, "escape", "esc")
        add(51, "delete", "backspace")
        add(117, "forwarddelete")
        add(116, "pageup")
        add(121, "pagedown")
        add(115, "home")
        add(119, "end")
        add(27, "-", "minus")
        add(24, "=", "equal", "equals")
        add(33, "[", "leftbracket")
        add(30, "]", "rightbracket")
        add(42, "\\", "backslash")
        add(41, ";", "semicolon")
        add(39, "'", "quote")
        add(43, ",", "comma")
        add(47, ".", "period")
        add(44, "/", "slash")
        add(50, "`", "backtick", "grave")
        return table
    }()

    static let plus: (name: String, code: UInt16) = ("plus", 24)      // shift + "="
}

enum ActionParser {
    struct Failure: Error, Equatable {
        let message: String     // one short sentence, shown to the user: unknown command “clik”
    }

    fileprivate static let defaultWaitTimeout: Double = 20

    /// Parses a command list: one or more commands separated by `;` (a `;` inside quotes does not split).
    /// Throws on the first problem; an empty list is a problem too.
    static func parse(_ source: String) throws -> [ActionCommand] {
        let lists = try ActionLexer.commands(source)
        guard !lists.isEmpty else { throw Failure(message: "no commands") }
        return try lists.map(command)
    }

    /// Splits `note -> commands` at the first arrow (`->`, `-->`, `=>`, `→`, `⇒`). nil when there is no arrow.
    /// Both halves are trimmed; the note may be empty.
    static func splitArrow(_ text: String) -> (note: String, commands: String)? {
        guard let arrow = text.range(of: arrowPattern, options: .regularExpression) else { return nil }
        return (String(text[..<arrow.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines),
                String(text[arrow.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// `->`, `-->` (also with the en or em dash an editor makes of two hyphens), `=>`, `→`, `⇒`.
    /// A two-way arrow (`<->`, `<=>`) is not one.
    private static let arrowPattern = #"(?<![<\-\x{2013}\x{2014}])[-\x{2013}\x{2014}]+>|(?<![<=])=+>|\x{2192}|\x{21D2}"#

    // MARK: One command

    private typealias Token = ActionLexer.Token

    private static func command(_ tokens: [Token]) throws -> ActionCommand {
        guard let written = tokens[0].word else {
            throw Failure(message: "missing command before \(shown(tokens[0].text))")
        }
        let arguments = Array(tokens.dropFirst())
        switch written.lowercased() {
        case "key":
            return try key(arguments)
        case "next", "prev":
            let name = written.lowercased() == "next" ? "right" : "left"
            guard let key = KeyTable.keys[name] else { throw Failure(message: "unknown key \(shown(name))") }
            let times = try repeatCount(arguments.first) ?? 1
            guard arguments.count == (arguments.first.flatMap(repeatText) == nil ? 0 : 1) else {
                throw Failure(message: "\(written.lowercased()) takes nothing but a repeat such as x3")
            }
            return .key(KeyCombo(key: key.name, keyCode: key.code), times: times)
        case "type":
            guard arguments.count == 1, let text = arguments[0].quoted else {
                throw Failure(message: "put the text to type in quotes: type \"hello\"")
            }
            guard !text.isEmpty else { throw Failure(message: "type needs some text") }
            return .type(text)
        case "click":
            return .click(try target(arguments, verb: "click", allowPoint: true), count: 1)
        case "double-click", "doubleclick":
            return .click(try target(arguments, verb: "double-click", allowPoint: true), count: 2)
        case "double" where arguments.first?.word?.lowercased() == "click":
            return .click(try target(Array(arguments.dropFirst()), verb: "double-click", allowPoint: true), count: 2)
        case "hover":
            return .hover(try target(arguments, verb: "hover", allowPoint: true))
        case "scroll":
            return try scroll(arguments)
        case "open":
            return .open(try url(arguments, verb: "open"))
        case "goto":
            return .goto(try url(arguments, verb: "goto"))
        case "tab":
            return .tab(try name(arguments, example: "tab \"Databricks\"", what: "tab title"))
        case "app":
            return .app(try name(arguments, example: "app \"Google Chrome\"", what: "app name"))
        case "wait":
            return try wait(arguments)
        default:
            // Deliberately no command that runs shell code or AppleScript: a script file is a macro
            // that anyone could hand the user.
            throw Failure(message: "unknown command \(shown(written))")
        }
    }

    private static func key(_ arguments: [Token]) throws -> ActionCommand {
        var arguments = arguments
        var times = 1
        if arguments.count > 1, let count = try repeatCount(arguments.last) {
            times = count
            arguments.removeLast()
        }
        guard !arguments.isEmpty else { throw Failure(message: "key needs a key name, such as key right") }
        let written: String
        if arguments.count == 1 {
            written = arguments[0].text
        } else if arguments.allSatisfy({ $0.word != nil }) {
            written = arguments.map { $0.text }.joined()          // key cmd + shift + f
        } else {
            throw Failure(message: "key takes one combo, such as key cmd+shift+f")
        }
        return .key(try combo(written), times: times)
    }

    private static func combo(_ written: String) throws -> KeyCombo {
        let text = written.trimmingCharacters(in: .whitespaces).lowercased()
        var parts: [String]
        if text == "+" {
            parts = ["plus"]
        } else if text.hasSuffix("++") {
            parts = text.dropLast(2).components(separatedBy: "+") + ["plus"]       // cmd++
        } else {
            parts = text.components(separatedBy: "+")
        }
        parts = parts.map { $0.trimmingCharacters(in: .whitespaces) }           // "cmd + f" in quotes
        guard !text.isEmpty, parts.allSatisfy({ !$0.isEmpty }) else {
            throw Failure(message: "key needs a combo such as cmd+shift+f, not \(shown(written))")
        }
        let name = parts.removeLast()
        var result: KeyCombo
        if name == KeyTable.plus.name {
            result = KeyCombo(key: KeyTable.plus.name, keyCode: KeyTable.plus.code, shift: true)
        } else if let key = KeyTable.keys[name] {
            result = KeyCombo(key: key.name, keyCode: key.code)
        } else {
            throw Failure(message: "unknown key \(shown(name))")
        }
        for modifier in parts {
            switch modifier {
            case "cmd", "command", "\u{2318}": result.command = true
            case "shift", "\u{21E7}": result.shift = true
            case "opt", "option", "alt", "\u{2325}": result.option = true
            case "ctrl", "control", "\u{2303}": result.control = true
            default: throw Failure(message: "unknown modifier \(shown(modifier))")
            }
        }
        return result
    }

    /// The digits of `x3` / `×3`, or nil when the token is something else.
    private static func repeatText(_ token: Token) -> String? {
        guard let word = token.word?.lowercased(), let first = word.first, first == "x" || first == "\u{00D7}" else { return nil }
        let digits = word.dropFirst()
        return !digits.isEmpty && digits.allSatisfy({ $0.isASCII && $0.isNumber }) ? String(digits) : nil
    }

    private static func repeatCount(_ token: Token?) throws -> Int? {
        guard let token, let digits = repeatText(token) else { return nil }
        guard let count = Int(digits), (1...999).contains(count) else {
            throw Failure(message: "a repeat must be between x1 and x999")
        }
        return count
    }

    private static func target(_ arguments: [Token], verb: String, allowPoint: Bool) throws -> ActionTarget {
        guard let first = arguments.first else {
            throw Failure(message: "\(verb) needs a target, such as \(verb) \"Save\"")
        }
        if let text = first.quoted {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure(message: "\(verb) needs some text between the quotes")
            }
            return .text(text, nth: try matchNumber(arguments.dropFirst(), verb: verb))
        }
        switch first.text.lowercased() {
        case "css":
            guard arguments.count >= 2, let selector = arguments[1].quoted else {
                throw Failure(message: "put the selector in quotes: \(verb) css \"button.primary\"")
            }
            guard !selector.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure(message: "\(verb) css needs a selector between the quotes")
            }
            return .css(selector, nth: try matchNumber(arguments.dropFirst(2), verb: verb))
        case "at":
            guard allowPoint else {
                throw Failure(message: "\(verb) needs text or a css selector, not a point")
            }
            let rest = arguments.dropFirst()
            let written = rest.map { $0.text }.joined(separator: " ")
            let parts = written.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard !rest.isEmpty, rest.allSatisfy({ $0.word != nil }), parts.count == 2,
                  let x = number(parts[0]), let y = number(parts[1]) else {
                throw Failure(message: "at needs two numbers, such as \(verb) at 640,360")
            }
            return .point(x: x, y: y)
        default:
            let written = arguments.map { $0.text }.joined(separator: " ")
            throw Failure(message: "put the text in quotes: \(verb) \"\(written)\"")
        }
    }

    /// The optional `#N` after a text or css target.
    private static func matchNumber(_ rest: ArraySlice<Token>, verb: String) throws -> Int {
        guard let token = rest.first else { return 1 }
        guard rest.count == 1, let word = token.word, word.hasPrefix("#"),
              word.dropFirst().allSatisfy({ $0.isASCII && $0.isNumber }), let nth = Int(word.dropFirst()) else {
            throw Failure(message: "unexpected \(shown(token.text)) after the \(verb) target")
        }
        guard (1...999).contains(nth) else { throw Failure(message: "a match number starts at #1") }
        return nth
    }

    private static func scroll(_ arguments: [Token]) throws -> ActionCommand {
        switch arguments.first?.word?.lowercased() {
        case "down", "up":
            guard arguments.count == 2, let written = arguments[1].word,
                  let points = number(written, unit: "px"), points > 0 else {
                throw Failure(message: "scroll needs a distance in points, such as scroll down 400")
            }
            return .scrollBy(arguments[0].text.lowercased() == "up" ? -points : points)
        case "to":
            return .scrollTo(try target(Array(arguments.dropFirst()), verb: "scroll to", allowPoint: false))
        default:
            throw Failure(message: "scroll needs down, up or to, such as scroll down 400")
        }
    }

    private static func wait(_ arguments: [Token]) throws -> ActionCommand {
        if arguments.first?.word?.lowercased() == "for" {
            guard arguments.count >= 2, let text = arguments[1].quoted else {
                throw Failure(message: "put the text to wait for in quotes: wait for \"Done\"")
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure(message: "wait for needs some text between the quotes")
            }
            if arguments.count == 2 { return .waitFor(text, timeout: defaultWaitTimeout) }
            guard arguments.count == 3, let written = arguments[2].word,
                  let timeout = number(written, unit: "s"), timeout > 0 else {
                throw Failure(message: "wait for takes the text, then a number of seconds")
            }
            return .waitFor(text, timeout: timeout)
        }
        guard arguments.count == 1, let written = arguments[0].word, let seconds = number(written, unit: "s") else {
            throw Failure(message: "wait needs a number of seconds, such as wait 0.8")
        }
        return .wait(seconds)
    }

    private static func name(_ arguments: [Token], example: String, what: String) throws -> String {
        guard arguments.count == 1, let text = arguments[0].quoted else {
            throw Failure(message: "put the \(what) in quotes: \(example)")
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure(message: "the \(what) is empty")
        }
        return text
    }

    /// An http or https URL with a host, kept exactly as written.
    private static func url(_ arguments: [Token], verb: String) throws -> String {
        guard let first = arguments.first else {
            throw Failure(message: "\(verb) needs a URL, such as \(verb) https://example.com")
        }
        guard arguments.count == 1 else {
            throw Failure(message: "put a URL that has a space or a semicolon in quotes")
        }
        var text = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("<"), text.hasSuffix(">") { text = String(text.dropFirst().dropLast()) }      // <https://…>
        guard let scheme = text.range(of: #"^https?://"#, options: [.regularExpression, .caseInsensitive]) else {
            throw Failure(message: "\(verb) takes only http and https URLs")
        }
        var host = text[scheme.upperBound...].prefix { !"/?#".contains($0) }
        if let at = host.lastIndex(of: "@") { host = host[host.index(after: at)...] }                 // user:password@
        if let colon = host.lastIndex(of: ":"), !host.hasSuffix("]") { host = host[..<colon] }         // :port
        guard !host.isEmpty, !host.contains(where: { $0.isWhitespace }),
              !text.contains(where: { $0.isNewline }) else {
            throw Failure(message: "\(verb) needs a full URL with a host, such as \(verb) https://example.com")
        }
        return text
    }

    /// A plain non-negative decimal number, optionally followed by a unit.
    private static func number(_ text: String, unit: String? = nil) -> Double? {
        var digits = text.lowercased()
        if let unit, digits.hasSuffix(unit) { digits = String(digits.dropLast(unit.count)) }
        guard digits.range(of: #"^(\d+(\.\d+)?|\.\d+)$"#, options: .regularExpression) != nil else { return nil }
        return Double(digits)
    }

    private static func shown(_ text: String) -> String { "\u{201C}\(text)\u{201D}" }
}

// MARK: - Cues

/// One stage direction in a script: a plain note, or a note that carries commands.
struct ScriptCue {
    var range: NSRange          // in Script.display, marker and brackets included; length 0 when cues are hidden
    var note: String            // what the reader sees; may be empty for an action cue
    var source: String          // the command text as written; "" for a plain note
    var commands: [ActionCommand]
    var error: String?          // why the commands did not parse: the cue is disabled and shown as broken
    var anchor: Int             // token index of the first spoken word after the cue; tokens.count if none follows

    /// It was written with commands (whether or not they parsed).
    var isAction: Bool { !source.isEmpty || error != nil }
    /// It has commands that can run.
    var isRunnable: Bool { error == nil && !commands.isEmpty }
}

/// Decides which cues run as the cursor moves. A pure value type: no clocks, no side effects.
struct CueFiring {
    enum State: Equatable {
        case inert      // a plain note or a broken cue: never fires
        case armed      // waiting for the reader to reach it
        case held       // crossed by a suspiciously long jump: waiting to be confirmed
        case fired      // handed to the runner; fires once
        case passed     // behind the cursor after a manual move: will not fire
    }

    static let jumpGuard = 12               // a voice move of more tokens than this puts the crossed cues on hold
    static let holdSeconds: Double = 0.7

    /// One entry per cue, same indices as Script.cues.
    private(set) var states: [State] = []
    /// The cursor position at which each cue fires: max(0, anchor - lead), never lower than the cue before it.
    private(set) var thresholds: [Int] = []

    private var anchors: [Int] = []
    private var runnable: [Bool] = []

    /// `lead` is clamped to 0...5.
    init(cues: [ScriptCue], lead: Int) {
        anchors = cues.map { $0.anchor }
        runnable = cues.map { $0.isRunnable }
        states = Array(repeating: .inert, count: cues.count)
        setLead(lead)
        resync(cursor: 0)
    }

    /// Works the thresholds out again for another lead (clamped to 0...5). States are left alone.
    mutating func setLead(_ lead: Int) {
        let lead = min(5, max(0, lead))
        var floor = 0
        thresholds = anchors.map { anchor in
            floor = max(floor, anchor - lead)
            return floor
        }
    }

    /// A real manual move (click on a word, previous / next sentence, restart) or a new script:
    /// runnable cues with anchor < cursor become `passed`, the other runnable cues `armed`, whatever
    /// they were before (a cue that has fired can fire again). Drops any hold.
    mutating func resync(cursor: Int) {
        for index in states.indices {
            states[index] = !runnable[index] ? .inert : (anchors[index] < cursor ? .passed : .armed)
        }
    }

    /// Anything that is not a manual move (arming again after a disarm, the cursor moving while nothing
    /// may fire): the same as `resync`, except that a cue that has fired stays fired. Drops any hold.
    mutating func resyncKeepingFired(cursor: Int) {
        for index in states.indices where states[index] != .fired {
            states[index] = !runnable[index] ? .inert : (anchors[index] < cursor ? .passed : .armed)
        }
    }

    /// Gives up a pending hold without firing: held cues are armed again (not passed), so they still
    /// fire when the reader moves on. Everything else is left as it is.
    mutating func dropHolds() {
        for index in states.indices where states[index] == .held { states[index] = .armed }
    }

    /// Voice tracking has just started. With the cursor at 0, armed cues whose anchor is 0 fire.
    mutating func trackingStarted(cursor: Int) -> [Int] {
        guard cursor == 0 else { return [] }
        let leading = states.indices.filter { states[$0] == .armed && anchors[$0] == 0 }
        for index in leading { states[index] = .fired }
        return leading
    }

    /// The tracker moved the cursor by voice. `fire` lists the cues to run now, in script order.
    /// `startedHold` is true when this move was longer than `jumpGuard` and put cues on hold: call
    /// `releaseHeld` `holdSeconds` later. While a hold is pending, further cues that become due are held
    /// behind it (so order is kept) without `startedHold` being set again. A backward move fires nothing
    /// and re-arms nothing.
    mutating func voiceMoved(from old: Int, to new: Int) -> (fire: [Int], startedHold: Bool) {
        guard new > old else { return ([], false) }
        let due = states.indices.filter { states[$0] == .armed && thresholds[$0] <= new }
        guard !due.isEmpty else { return ([], false) }
        let longJump = new - old > CueFiring.jumpGuard
        if longJump || isHolding {
            for index in due { states[index] = .held }
            return ([], longJump)
        }
        for index in due { states[index] = .fired }
        return (due, false)
    }

    /// After the hold: held cues the cursor is still past fire, in order; the others are armed again.
    mutating func releaseHeld(cursor: Int) -> [Int] {
        var fire: [Int] = []
        for index in states.indices where states[index] == .held {
            if thresholds[index] <= cursor {
                states[index] = .fired
                fire.append(index)
            } else {
                states[index] = .armed
            }
        }
        return fire
    }

    /// The next cue that has not fired (armed or held), in script order; marks it fired. nil when none is left.
    mutating func takeNext() -> Int? {
        guard let index = states.firstIndex(where: { $0 == .armed || $0 == .held }) else { return nil }
        states[index] = .fired
        return index
    }

    var isHolding: Bool { states.contains(.held) }
}

/// Text about a script's cues, for toasts and `--lint`. Cue numbers are 1-based indices into Script.cues,
/// and the same numbers are used in logs (`FIRE cue 7: …`) and in events.json.
enum CueReport {
    /// "39 cues, 31 with actions", plus ", 2 broken" when any are; "" when the script has no cues.
    /// "with actions" counts every cue written with commands, the broken ones included.
    static func summary(_ cues: [ScriptCue]) -> String {
        guard !cues.isEmpty else { return "" }
        let actions = cues.filter { $0.isAction }.count
        let broken = cues.filter { $0.error != nil }.count
        var text = "\(cues.count) \(cues.count == 1 ? "cue" : "cues"), \(actions) with actions"
        if broken > 0 { text += ", \(broken) broken" }
        return text
    }

    /// One block per cue: number, the word it fires before (or "end of script"), note, each parsed
    /// command on its own line, or the error. Ends with the summary line.
    static func lint(_ script: Script) -> (text: String, broken: Int) {
        let display = script.display as NSString
        var lines: [String] = []
        var broken = 0
        for (index, cue) in script.cues.enumerated() {
            var head = "cue \(index + 1)  "
            if cue.anchor >= 0, cue.anchor < script.tokens.count {
                let word = script.words[script.tokens[cue.anchor].word]
                head += "before \u{201C}\(display.substring(with: word.range))\u{201D}"
            } else {
                head += "end of script"
            }
            if !cue.note.isEmpty { head += "  note: \(cue.note)" }
            lines.append(head)
            if let error = cue.error {
                broken += 1
                lines.append("    BROKEN: \(error)")
            } else {
                for command in cue.commands { lines.append("    " + command.summary) }
            }
        }
        lines.append(script.cues.isEmpty ? "no cues" : summary(script.cues))
        return (lines.joined(separator: "\n"), broken)
    }
}

// MARK: - Geometry (pure maths, unit-tested)

enum PointerPath {
    struct Point: Equatable {
        var x: Double
        var y: Double
    }

    /// Seconds for a move of `distance` points: clamp(0.25 + distance / 2500, 0.30, 0.90) × speed.
    static func duration(distance: Double, speed: Double) -> Double {
        min(0.90, max(0.30, 0.25 + distance / 2500)) * speed
    }

    /// Minimum-jerk easing: 10t³ − 15t⁴ + 6t⁵, t clamped to 0...1.
    static func ease(_ t: Double) -> Double {
        let t = min(1, max(0, t))
        return t * t * t * (10 + t * (6 * t - 15))
    }

    /// One point per step at `rate` steps per second along a quadratic curve whose midpoint sits
    /// `bow` × distance to the side of the straight line (the sign picks the side), eased with `ease`.
    /// Never empty; the last point is exactly `to`.
    static func points(from: Point, to: Point, duration: Double, rate: Double, bow: Double) -> [Point] {
        let wanted = (duration * rate).rounded()
        let steps = wanted.isFinite ? Int(min(100_000, max(1, wanted))) : 1
        let dx = to.x - from.x, dy = to.y - from.y
        if dx == 0, dy == 0 { return Array(repeating: to, count: steps) }
        // The curve's own midpoint is halfway between the straight midpoint and the control point, so
        // the control point sits twice as far out. (-dy, dx) is the unit perpendicular × distance.
        let control = Point(x: (from.x + to.x) / 2 - 2 * bow * dy, y: (from.y + to.y) / 2 + 2 * bow * dx)
        var points: [Point] = []
        points.reserveCapacity(steps)
        for step in 1..<max(1, steps) {
            let t = ease(Double(step) / Double(steps))
            let a = (1 - t) * (1 - t), b = 2 * (1 - t) * t, c = t * t
            points.append(Point(x: a * from.x + b * control.x + c * to.x, y: a * from.y + b * control.y + c * to.y))
        }
        points.append(to)
        return points
    }
}

enum BrowserGeometry {
    /// What a page reports about its window. Chrome gives screenX / screenY / outerWidth / outerHeight in
    /// screen points and everything else in CSS pixels.
    struct Page: Equatable {
        var screenX: Double
        var screenY: Double
        var outerWidth: Double
        var outerHeight: Double
        var innerWidth: Double
        var innerHeight: Double
        var devicePixelRatio: Double
        var visualScale: Double = 1         // visualViewport.scale (pinch zoom)
        var visualLeft: Double = 0          // visualViewport.offsetLeft
        var visualTop: Double = 0           // visualViewport.offsetTop
    }

    /// Page zoom: devicePixelRatio / backingScale.
    static func zoom(_ page: Page, backingScale: Double) -> Double {
        backingScale > 0 ? page.devicePixelRatio / backingScale : page.devicePixelRatio
    }

    /// Viewport CSS pixels -> global screen points (origin at the top-left of the primary display, y down:
    /// the space CGEvent uses). Assumes browser furniture sits above the page only.
    static func screenPoint(clientX: Double, clientY: Double, page: Page, backingScale: Double) -> PointerPath.Point {
        let scale = page.visualScale * zoom(page, backingScale: backingScale)
        return PointerPath.Point(x: page.screenX + (clientX - page.visualLeft) * scale,
                                 y: page.screenY + topChrome(page, backingScale: backingScale) + (clientY - page.visualTop) * scale)
    }

    /// Height of the browser's own furniture above the page, in points.
    static func topChrome(_ page: Page, backingScale: Double) -> Double {
        page.outerHeight - page.innerHeight * zoom(page, backingScale: backingScale)
    }

    /// Width of furniture beside the page (docked DevTools, a side panel), in points; about 0 normally.
    static func sideGap(_ page: Page, backingScale: Double) -> Double {
        page.outerWidth - page.innerWidth * zoom(page, backingScale: backingScale)
    }
}
