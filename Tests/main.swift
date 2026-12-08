import Foundation

// Simulation tests for the parser, normaliser and voice tracker.
// Build + run:  ./build.sh test

var failures = 0
func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if condition() {
        print("  ok    \(message)")
    } else {
        failures += 1
        print("  FAIL  \(message)")
    }
}

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

let sample = """
# Lakehouse Certify

Sixteen stored procedures. One Oracle, one SQL Server. The ones nobody wants to touch.

[Overview: hold on the KPI row]

This is what moving them to Databricks looks like when you have to prove every single one worked. Not hope. Prove.

Databricks gives you Lakebridge for free, and it converts a lot of code. But conversion was never the expensive half. Validation is. Databricks' own team puts it at fifty to sixty percent of a migration. That's the half nobody automates. So that's the half we built. This is Lakehouse Certify.

Step one is the scan. Point it at the estate. It reads every procedure, ranks it by complexity, and predicts which ones the converter will handle on its own and which ones will need a person. Before anyone converts a line.

So the plan is built from facts. [click Fleet Scan] Every procedure gets a score, an owner, and a route. The easy ones go straight through. The hard ones get a named engineer and a budget of $65K, which is 3.5% of what the old programme cost.

Then we prove it. Same inputs, both engines, row for row. When the numbers match, the procedure is certified. When they don't, you see exactly which column drifted and why.

That's the difference between a migration you hope worked and one you can sign. Let's talk.
"""

let fillerWords = ["um", "basically", "actually", "right", "okay", "like", "well", "honestly", "look", "anyway"]
let wrongWords = ["purple", "station", "window", "garden", "seven", "bottle", "quickly", "river", "market", "yellow"]

/// Feeds a stream of heard tokens to the tracker one word at a time, the way partial
/// results arrive, and returns the cursor after each word.
func run(_ tracker: Tracker, heard: [String], resetAt: Set<Int> = [], unstable: Bool = false,
         rng: inout SplitMix64) -> [Int] {
    var trace: [Int] = []
    var hypothesis: [String] = []
    for (k, word) in heard.enumerated() {
        if resetAt.contains(k) { hypothesis.removeAll() }       // recogniser task restarted
        if unstable, Int.random(in: 0..<4, using: &rng) == 0 {
            // partial result first guesses the newest word wrong, then corrects it
            tracker.update(hypothesisTail: hypothesis + [wrongWords.randomElement(using: &rng)!])
        }
        hypothesis.append(word)
        tracker.update(hypothesisTail: hypothesis)
        trace.append(tracker.cursor)
    }
    return trace
}

func maxBackstep(_ trace: [Int]) -> Int {
    var worst = 0
    for i in 1..<max(1, trace.count) { worst = max(worst, trace[i - 1] - trace[i]) }
    return worst
}

// MARK: Normaliser

print("normaliser")
check(TextNormalizer.tokens("$65K") == ["sixty", "five", "k"], "$65K -> sixty five k")
check(TextNormalizer.tokens("on-device") == ["on", "device"], "hyphens split")
check(TextNormalizer.tokens("It\u{2019}s Databricks' own.") == ["its", "databricks", "own"], "apostrophes vanish")
check(TextNormalizer.tokens("3.5%") == ["three", "point", "five", "percent"], "3.5% spelled out")
check(TextNormalizer.tokens("1,000 rows") == ["one", "thousand", "rows"], "thousands separator")
check(TextNormalizer.tokens("R&D — fast") == ["r", "and", "d", "fast"], "ampersand and dashes")
check(TextNormalizer.tokens("café") == ["cafe"], "diacritics folded")

print("word matching")
check(WordMatch.compare("tables", "table") == .fuzzy, "plural is fuzzy")
check(WordMatch.compare("migration", "migrate") == .fuzzy, "shared stem is fuzzy")
check(WordMatch.compare("brown", "crown") == .fuzzy, "one letter off is fuzzy")
check(WordMatch.compare("the", "then") == .none, "short words must match exactly")
check(WordMatch.compare("oracle", "server") == .none, "different words do not match")

// MARK: Parser

print("parser")
let script = ScriptParser.parse(sample)
let tokens = script.tokenStrings
check(script.headingRanges.count == 1, "one heading")
check(script.cueRanges.count == 2, "two cues (one line, one inline)")
check(!tokens.contains("overview") && !tokens.contains("fleet"), "cue words are not tracked")
check(!tokens.contains("certify") || tokens.filter { $0 == "certify" }.count == 1, "heading words are not tracked")
check(tokens.first == "sixteen" && tokens.last == "talk", "first and last spoken tokens")
check(script.sentences.count >= 25, "sentences found (\(script.sentences.count))")
check(script.words.allSatisfy { $0.sentence < script.sentences.count }, "every word belongs to a sentence")
check(script.sentences.first.map { $0.count } == 3, "first sentence is 'Sixteen stored procedures.'")
check(ScriptParser.parse(sample, showCues: false).cueRanges.isEmpty, "cues can be hidden")
print("        \(script.words.count) words, \(tokens.count) tokens, \(script.sentences.count) sentences")

let json = """
{"app":"x","voice":"y","segments":[
 {"id":"n01","text":"Sixteen stored procedures. One Oracle, one SQL Server.","action":"Overview: KPI row"},
 {"id":"n02","text":"Not hope. Prove.","action":"glide over the donut"}]}
"""
let fromJSON = ScriptParser.parse(json)
check(fromJSON.tokenStrings == ["sixteen", "stored", "procedures", "one", "oracle", "one", "sql", "server", "not", "hope", "prove"],
      "script.json narration is extracted")
check(fromJSON.cueRanges.count == 2, "script.json actions become cues")

let table = """
# Demo v2 (~1:35)

Approved 2026-08-27. Voice: demo voice.

| Beat | Narration | On screen |
|---|---|---|
| hook | Twenty-two questions run a CFO's quarter. Capital. Reserves. | CFO workspace |
| close | The answers are waiting. **Let's talk.** | Badge 2 |
"""
let fromTable = ScriptParser.parse(table)
check(fromTable.tokenStrings.first == "twenty" && fromTable.tokenStrings.last == "talk", "narration table is extracted")
check(!fromTable.tokenStrings.contains("approved"), "text outside the narration column is ignored")
check(fromTable.headingRanges.count == 2 && fromTable.cueRanges.count == 2, "beats become headings, on-screen becomes cues")
check(!fromTable.display.contains("*"), "markdown emphasis is stripped")

// MARK: Action commands

func commands(_ source: String) -> [ActionCommand]? { try? ActionParser.parse(source) }

/// The message a command list is refused with, or nil when it parses.
func refusal(_ source: String) -> String? {
    do {
        _ = try ActionParser.parse(source)
        return nil
    } catch let failure as ActionParser.Failure {
        return failure.message
    } catch {
        return "\(error)"
    }
}

func combo(_ key: String, _ code: UInt16, command: Bool = false, shift: Bool = false, option: Bool = false,
           control: Bool = false) -> KeyCombo {
    KeyCombo(key: key, keyCode: code, command: command, shift: shift, option: option, control: control)
}

print("actions: every command parses")
do {
    let cases: [(String, [ActionCommand])] = [
        ("key right", [.key(combo("right", 124), times: 1)]),
        ("key cmd+shift+f", [.key(combo("f", 3, command: true, shift: true), times: 1)]),
        ("key right x3", [.key(combo("right", 124), times: 3)]),
        ("key right \u{00D7}3", [.key(combo("right", 124), times: 3)]),
        ("KEY Cmd+Shift+F", [.key(combo("f", 3, command: true, shift: true), times: 1)]),
        ("key command+option+control+up", [.key(combo("up", 126, command: true, option: true, control: true), times: 1)]),
        ("key alt+ctrl+pagedown", [.key(combo("pagedown", 121, option: true, control: true), times: 1)]),
        ("key opt + tab", [.key(combo("tab", 48, option: true), times: 1)]),
        (#"key "cmd+;""#, [.key(combo(";", 41, command: true), times: 1)]),
        (#"key "escape" x2"#, [.key(combo("escape", 53), times: 2)]),
        (#"key "Cmd + Shift + F""#, [.key(combo("f", 3, command: true, shift: true), times: 1)]),
        ("key esc", [.key(combo("escape", 53), times: 1)]),
        ("key enter", [.key(combo("return", 36), times: 1)]),
        ("key backspace", [.key(combo("delete", 51), times: 1)]),
        ("key cmd+leftbracket", [.key(combo("[", 33, command: true), times: 1)]),
        ("key plus", [.key(combo("plus", 24, shift: true), times: 1)]),
        ("key cmd++", [.key(combo("plus", 24, command: true, shift: true), times: 1)]),
        ("key cmd+=", [.key(combo("=", 24, command: true), times: 1)]),
        ("next", [.key(combo("right", 124), times: 1)]),
        ("prev", [.key(combo("left", 123), times: 1)]),
        ("next x2", [.key(combo("right", 124), times: 2)]),
        (#"type "Why did Q3 revenue drop?""#, [.type("Why did Q3 revenue drop?")]),
        (#"click "3 sources""#, [.click(.text("3 sources", nth: 1), count: 1)]),
        (#"click "Open" #2"#, [.click(.text("Open", nth: 2), count: 1)]),
        (#"click css "button.primary > span""#, [.click(.css("button.primary > span", nth: 1), count: 1)]),
        (#"click css ".row" #3"#, [.click(.css(".row", nth: 3), count: 1)]),
        ("click at 640,360", [.click(.point(x: 640, y: 360), count: 1)]),
        ("click at 640, 360.5", [.click(.point(x: 640, y: 360.5), count: 1)]),
        (#"double-click "Row 4""#, [.click(.text("Row 4", nth: 1), count: 2)]),
        ("double-click at 10,20", [.click(.point(x: 10, y: 20), count: 2)]),
        (#"hover "Show generated code""#, [.hover(.text("Show generated code", nth: 1))]),
        ("hover at 5,6", [.hover(.point(x: 5, y: 6))]),
        ("scroll down 400", [.scrollBy(400)]),
        ("scroll up 120.5", [.scrollBy(-120.5)]),
        (#"scroll to "Permissions""#, [.scrollTo(.text("Permissions", nth: 1))]),
        (##"scroll to css "#perms" #2"##, [.scrollTo(.css("#perms", nth: 2))]),
        ("open https://example.com", [.open("https://example.com")]),
        ("goto https://example.com/x", [.goto("https://example.com/x")]),
        ("goto HTTP://localhost:8080/a", [.goto("HTTP://localhost:8080/a")]),
        (#"tab "Genie explainer""#, [.tab("Genie explainer")]),
        (#"app "Google Chrome""#, [.app("Google Chrome")]),
        ("wait 0.8", [.wait(0.8)]),
        ("wait 2", [.wait(2)]),
        (#"wait for "3 sources" 30"#, [.waitFor("3 sources", timeout: 30)]),
        (#"wait for "3 sources""#, [.waitFor("3 sources", timeout: 20)]),
        (#"tab "Databricks"; click "Finance""#, [.tab("Databricks"), .click(.text("Finance", nth: 1), count: 1)]),
        (#" key right ;; wait 1 ; "#, [.key(combo("right", 124), times: 1), .wait(1)]),
    ]
    var wrong: [String] = []
    for (source, expected) in cases where commands(source) != expected { wrong.append(source) }
    check(wrong.isEmpty, "\(cases.count) command lists parse to the expected commands \(wrong)")

    // The canonical text of a command parses back to the same command.
    var unstable: [String] = []
    for (source, expected) in cases {
        let text = expected.map { $0.summary }.joined(separator: "; ")
        if commands(text) != expected { unstable.append("\(source) => \(text)") }
    }
    check(unstable.isEmpty, "every summary parses back to its command \(unstable)")
    check(commands(#"click "3 sources" #2"#)?.first?.summary == #"click "3 sources" #2"#, "summary: click \"3 sources\" #2")
    check(commands("key shift+cmd+f \u{00D7}3")?.first?.summary == "key cmd+shift+f x3", "summary: key cmd+shift+f x3")
    check(commands(#"wait for "Done""#)?.first?.summary == #"wait for "Done""# &&
          commands(#"wait for "Done" 5"#)?.first?.summary == #"wait for "Done" 5"#, "summary: wait for, with and without a timeout")
    check(commands("scroll up 250")?.first?.summary == "scroll up 250" &&
          commands(#"double-click css ".a""#)?.first?.summary == #"double-click css ".a""#, "summary: scroll and double-click")
}

print("actions: key codes")
do {
    // Events.h (HIToolbox): kVK_ANSI_* and the function / navigation keys.
    let codes: [(String, UInt16)] = [
        ("a", 0), ("s", 1), ("d", 2), ("f", 3), ("h", 4), ("g", 5), ("z", 6), ("x", 7), ("c", 8), ("v", 9), ("b", 11),
        ("q", 12), ("w", 13), ("e", 14), ("r", 15), ("y", 16), ("t", 17), ("o", 31), ("u", 32), ("i", 34), ("p", 35),
        ("l", 37), ("j", 38), ("k", 40), ("n", 45), ("m", 46),
        ("1", 18), ("2", 19), ("3", 20), ("4", 21), ("5", 23), ("6", 22), ("7", 26), ("8", 28), ("9", 25), ("0", 29),
        ("left", 123), ("right", 124), ("down", 125), ("up", 126), ("space", 49), ("return", 36), ("enter", 36),
        ("tab", 48), ("escape", 53), ("esc", 53), ("delete", 51), ("backspace", 51), ("forwarddelete", 117),
        ("pageup", 116), ("pagedown", 121), ("home", 115), ("end", 119),
        ("f1", 122), ("f2", 120), ("f3", 99), ("f4", 118), ("f5", 96), ("f6", 97), ("f7", 98), ("f8", 100),
        ("f9", 101), ("f10", 109), ("f11", 103), ("f12", 111),
        ("-", 27), ("minus", 27), ("=", 24), ("equal", 24), ("equals", 24), ("[", 33), ("leftbracket", 33),
        ("]", 30), ("rightbracket", 30), ("\\", 42), ("backslash", 42), (";", 41), ("semicolon", 41),
        ("'", 39), ("quote", 39), (",", 43), ("comma", 43), (".", 47), ("period", 47), ("/", 44), ("slash", 44),
        ("`", 50), ("backtick", 50), ("grave", 50), ("plus", 24),
    ]
    var wrong: [String] = []
    for (name, code) in codes {
        let source = name == ";" ? "key \"\(name)\"" : "key \(name)"
        guard let parsed = commands(source), parsed.count == 1, case .key(let combo, 1) = parsed[0], combo.keyCode == code else {
            wrong.append(name)
            continue
        }
    }
    check(wrong.isEmpty, "\(codes.count) key names map to their virtual key codes \(wrong)")
    if case .key(let plus, _)? = commands("key plus")?.first {
        check(plus.shift && plus.keyCode == 24 && !plus.command, "plus is shift with the = key")
    } else {
        check(false, "plus is shift with the = key")
    }
    check(commands("key A")?.first == commands("key a")?.first, "key names ignore case")
}

print("actions: quotes, separators and URLs")
do {
    check(commands("click \u{201C}3 sources\u{201D}") == [.click(.text("3 sources", nth: 1), count: 1)], "curly quotes")
    check(commands("type \u{201C}Don\u{2019}t stop\u{201D}; tab \u{201C}Genie\u{201D}") == [.type("Don\u{2019}t stop"), .tab("Genie")],
          "curly quotes around two commands, apostrophe inside")
    check(commands("click \u{201C}Open\"") == [.click(.text("Open", nth: 1), count: 1)] &&
          commands("click \"Open\u{201D}") == [.click(.text("Open", nth: 1), count: 1)], "a quote curled at one end only")
    check(commands("type \"He said \u{201C}hi\u{201D}\"") == [.type("He said \u{201C}hi\u{201D}")], "curly quotes inside straight quotes are text")
    check(commands(#"type "a; b"; key return"#) == [.type("a; b"), .key(combo("return", 36), times: 1)], "a ; inside quotes does not split")
    check(commands(#"type "say \"hi\"\tnow\n" ; wait 1"#) == [.type("say \"hi\"\tnow\n"), .wait(1)], "escapes inside quotes")
    check(commands(#"click css "div.sm\:flex""#) == [.click(.css(#"div.sm\:flex"#, nth: 1), count: 1)], "other backslashes are kept for CSS")
    let url = "https://example.com/a_b/*c*/~d/__x__?q=1&r=%20`y`#frag_1"
    check(commands("open \(url)") == [.open(url)], "a URL with _ * ~ survives intact")
    check(commands("goto \"\(url)\"") == [.goto(url)], "the same URL in quotes")
    check(commands(#"goto "https://example.com/a b;c""#) == [.goto("https://example.com/a b;c")], "a quoted URL may hold a space and a ;")
    check(commands(#"goto "https://example.com/a b;c""#)?.first?.summary == #"goto "https://example.com/a b;c""#, "and its summary keeps the quotes")
    check(commands("open <https://example.com/x>") == [.open("https://example.com/x")], "an autolink loses its angle brackets")
}

print("actions: what is refused")
do {
    check(refusal(#"clik "x""#) == "unknown command \u{201C}clik\u{201D}", "unknown command “clik”")
    let refused = [
        "", "   ", ";", #"shell "rm -rf /""#, #"run "ls""#, #"sh "ls""#, #"exec "ls""#, #"applescript "beep""#,
        #"osascript "beep""#, #"do shell script "ls""#, #"javascript "alert(1)""#,
        "open file:///etc/passwd", "open javascript:alert(1)", "goto ftp://example.com/x", "open example.com",
        "open https://", "open https:///nohost", "open", "goto https://example.com/a b",
        "key", "key cmd+shift", "key hyper+a", "key nosuchkey", "key right x0", "key right x1000", "key cmd+",
        "type hello", "type", #"type """#, "click Fleet Scan", "click", #"click """#, #"click "Open" #0"#,
        #"click "Open" twice"#, "click css .button", "click at 640", "click at a,b", "hover",
        "scroll", "scroll sideways 3", "scroll down", "scroll down far", #"scroll "Permissions""#, "scroll to at 10,20",
        "wait", "wait soon", "wait -1", "wait for Done", #"wait for "Done" soon"#, #"wait for "Done" 0"#,
        "tab Databricks", #"tab "A" "B""#, "app Chrome", #"click "unterminated"#, #""Finance""#, "next slide",
        #"key right; clik "x""#,
    ]
    let accepted = refused.filter { refusal($0) == nil }
    check(accepted.isEmpty, "\(refused.count) bad command lists are refused \(accepted)")
    let messages = refused.compactMap(refusal)
    let badStyle = messages.filter { message in
        guard let first = message.first else { return true }
        return !first.isLowercase || message.hasSuffix(".") || message.contains("\n") || message.count > 90
    }
    check(badStyle.isEmpty, "messages are one short sentence: lower-case start, no full stop \(badStyle)")
    check(refusal("click Fleet Scan")?.contains("in quotes") == true && refusal("click css .button")?.contains("in quotes") == true,
          "bare text and bare selectors are told to use quotes")
    check(refusal("scroll to at 10,20")?.contains("not a point") == true, "scroll to refuses a point")
    check(refusal("open file:///etc/passwd")?.contains("http") == true, "open says http and https only")
}

print("actions: arrows")
do {
    func split(_ text: String) -> String? { ActionParser.splitArrow(text).map { "\($0.note)|\($0.commands)" } }
    check(split("Click 1: who uses it -> key right") == "Click 1: who uses it|key right", "->")
    check(split("Open --> next") == "Open|next" && split("Open => next") == "Open|next", "--> and =>")
    check(split("Open \u{2192} next") == "Open|next" && split("Open \u{21D2} next") == "Open|next", "→ and ⇒")
    check(split("-> key right") == "|key right", "the note may be empty")
    check(split("note ->") == "note|", "nothing after the arrow")
    check(split(#"a -> type "b -> c""#) == #"a|type "b -> c""#, "split at the first arrow only")
    check(split("click Fleet Scan") == nil && split("A <-> B") == nil && split("x >= 5 and y <= 3") == nil && split("a <=> b") == nil,
          "no arrow, a two-way arrow and comparisons are not arrows")
    check(commands("click at 1,2")?.first?.usesPointer == true && commands("click at 1,2")?.first?.needsBrowser == false,
          "click at a point uses the pointer, not the browser")
    check(commands(#"click "Save""#)?.first?.needsBrowser == true && commands(#"hover css ".x""#)?.first?.needsBrowser == true &&
          commands(#"scroll to "Save""#)?.first?.needsBrowser == true, "text and css targets need the browser")
    check(commands(#"goto https://example.com"#)?.first?.needsBrowser == true && commands(#"tab "x""#)?.first?.needsBrowser == true &&
          commands(#"wait for "x""#)?.first?.needsBrowser == true, "goto, tab and wait for need the browser")
    check(["key right", #"type "x""#, "open https://example.com", #"app "Finder""#, "wait 1", "scroll down 5"]
            .allSatisfy { commands($0)?.first?.needsBrowser == false }, "keys, typing, open, app, wait and scroll by do not")
    check(["scroll down 5", #"scroll to "x""#, #"hover "x""#, #"double-click "x""#].allSatisfy { commands($0)?.first?.usesPointer == true } &&
          ["key right", #"type "x""#, "wait 1", #"tab "x""#, "goto https://example.com", #"wait for "x""#]
            .allSatisfy { commands($0)?.first?.usesPointer == false }, "only click, hover and scroll use the pointer")
}

// MARK: Cues in scripts

func shownText(_ script: Script, _ cue: ScriptCue) -> String { (script.display as NSString).substring(with: cue.range) }

print("cues: notes stay notes")
do {
    check(script.cues.count == 2 && script.cues.map { $0.range } == script.cueRanges, "the sample has two cues, the ranges that are drawn")
    check(script.cues.allSatisfy { !$0.isAction && !$0.isRunnable && $0.commands.isEmpty && $0.source.isEmpty && $0.error == nil },
          "a cue with no arrow has no commands")
    check(script.cues[1].note == "click Fleet Scan" && shownText(script, script.cues[1]) == "[click Fleet Scan]",
          "[click Fleet Scan] stays a note")
    check(script.cues[0].note == "Overview: hold on the KPI row" && shownText(script, script.cues[0]) == "\u{25B8} Overview: hold on the KPI row",
          "a note on its own line is drawn as before")
    check(tokens[script.cues[0].anchor] == "this" && tokens[script.cues[1].anchor] == "every", "each note is anchored to the word after it")
    check(CueFiring(cues: script.cues, lead: 1).states == [.inert, .inert], "notes never fire")
    let hidden = ScriptParser.parse(sample, showCues: false)
    check(hidden.cues.count == 2 && hidden.cues.allSatisfy { $0.range.length == 0 }, "hidden cues are still listed, with empty ranges")
    check(hidden.tokenStrings == tokens && hidden.cues.map { $0.anchor } == script.cues.map { $0.anchor }, "and keep their anchors")
    check(CueReport.summary(script.cues) == "2 cues, 0 with actions" && CueReport.summary([]) == "", "summary of a script with notes only")
}

print("cues: hidden display is what it always was")
do {
    let source = "# Title\n\n[Overview: hold]\n\nSo the plan is built from facts. [click Fleet Scan] Every procedure gets a score.\n\n[closing shot]\n\nLet's talk."
    let shown = ScriptParser.parse(source)
    let hidden = ScriptParser.parse(source, showCues: false)
    check(shown.display == "Title\n\n\u{25B8} Overview: hold\n\nSo the plan is built from facts. [click Fleet Scan] Every procedure gets a score.\n\n\u{25B8} closing shot\n\nLet's talk.",
          "display with cues")
    check(hidden.display == "Title\n\nSo the plan is built from facts. Every procedure gets a score.\n\nLet's talk.", "display with cues hidden")
    check(hidden.cueRanges.isEmpty && hidden.headingRanges == [NSRange(location: 0, length: 5)], "no cue ranges, heading in place")
    check(hidden.cues.map { $0.range } == [NSRange(location: 5, length: 0), NSRange(location: 39, length: 0), NSRange(location: 69, length: 0)],
          "hidden cues sit where they would have been")
    check(hidden.cues.map { $0.anchor } == [0, 7, 12] && shown.cues.map { $0.anchor } == [0, 7, 12], "anchors agree, hidden or shown")
    check(hidden.cues.map { $0.note } == ["Overview: hold", "click Fleet Scan", "closing shot"], "notes are kept")

    // The same script with commands on every cue hides to exactly the same text.
    let wired = "# Title\n\n[Overview: hold -> key right]\n\nSo the plan is built from facts. [click Fleet Scan -> click \"Fleet Scan\"] Every procedure gets a score.\n\n[closing shot -> key cmd+w]\n\nLet's talk."
    let wiredHidden = ScriptParser.parse(wired, showCues: false)
    check(wiredHidden.display == hidden.display && wiredHidden.tokenStrings == hidden.tokenStrings, "action cues hide to the same text")
    check(wiredHidden.cues.map { $0.range } == hidden.cues.map { $0.range } && wiredHidden.cues.map { $0.anchor } == [0, 7, 12],
          "with the same places and anchors")
    check(wiredHidden.cues.allSatisfy { $0.isRunnable }, "and still carry their commands")
    check(ScriptParser.parse("[a -> next] [b]", showCues: false).display.isEmpty &&
          ScriptParser.parse("[a -> next] [b]", showCues: false).cues.count == 2, "a line of nothing but cues hides completely")
}

let actionSource = """
[Title slide -> key right]

First line here. [Open the agent -> tab "Databricks"; click "Finance"] Second sentence follows.

[plain note]

[-> key right]

Last line of the script.

[Wrap -> clik "x"]
"""

print("cues: action cues in a plain script")
do {
    let shown = ScriptParser.parse(actionSource)
    let cues = shown.cues
    check(shown.tokenStrings == ["first", "line", "here", "second", "sentence", "follows", "last", "line", "of", "the", "script"],
          "commands and notes are never tracked")
    check(shown.display == "\u{26A1}\u{FE0E} Title slide\n\nFirst line here. [\u{26A1}\u{FE0E} Open the agent] Second sentence follows.\n\n\u{25B8} plain note\n\n\u{26A1}\u{FE0E} key right\n\nLast line of the script.\n\n\u{26A0}\u{FE0E} Wrap \u{2014} unknown command \u{201C}clik\u{201D}",
          "display: action, inline action, note, action without a note, broken")
    check(cues.count == 5 && cues.map { $0.range } == shown.cueRanges, "five cues, all drawn")
    check(cues.map { shownText(shown, $0) } == ["\u{26A1}\u{FE0E} Title slide", "[\u{26A1}\u{FE0E} Open the agent]", "\u{25B8} plain note",
                                                "\u{26A1}\u{FE0E} key right", "\u{26A0}\u{FE0E} Wrap \u{2014} unknown command \u{201C}clik\u{201D}"],
          "each range covers the whole cue, marker and brackets included")
    check(cues.map { $0.note } == ["Title slide", "Open the agent", "plain note", "", "Wrap"], "notes")
    check(cues.map { $0.source } == ["key right", #"tab "Databricks"; click "Finance""#, "", "key right", #"clik "x""#], "sources as written")
    check(cues[0].commands == [.key(combo("right", 124), times: 1)] &&
          cues[1].commands == [.tab("Databricks"), .click(.text("Finance", nth: 1), count: 1)] &&
          cues[3].commands == [.key(combo("right", 124), times: 1)], "commands")
    check(cues.map { $0.isAction } == [true, true, false, true, true] && cues.map { $0.isRunnable } == [true, true, false, true, false],
          "which are actions, which can run")
    check(cues[4].error == "unknown command \u{201C}clik\u{201D}" && cues[4].commands.isEmpty, "a broken cue has an error and no commands")
    check(cues[0].anchor == 0, "anchor: a cue before the first word is 0")
    check(cues[1].anchor == 3, "anchor: an inline cue points at the next word")
    check(cues[2].anchor == 6 && cues[3].anchor == 6, "anchor: cues between lines point at the next line")
    check(cues[4].anchor == shown.tokens.count && shown.tokens.count == 11, "anchor: a cue after the last word is tokens.count")

    let hidden = ScriptParser.parse(actionSource, showCues: false)
    check(hidden.display == "First line here. Second sentence follows.\n\nLast line of the script.", "hidden: only the spoken text is left")
    check(hidden.tokenStrings == shown.tokenStrings && hidden.cueRanges.isEmpty, "hidden: same tokens, nothing drawn")
    check(hidden.cues.map { $0.anchor } == [0, 3, 6, 6, 11], "hidden: the same anchors")
    check(hidden.cues.map { $0.range } == [0, 16, 41, 41, 67].map { NSRange(location: $0, length: 0) }, "hidden: empty ranges in place")
    check(hidden.cues.map { $0.commands } == cues.map { $0.commands } && hidden.cues.map { $0.error } == cues.map { $0.error },
          "hidden: the same commands and errors")

    check(CueReport.summary(cues) == "5 cues, 4 with actions, 1 broken", "summary counts actions and broken cues")
    let lint = CueReport.lint(shown)
    let expected = """
    cue 1  before \u{201C}First\u{201D}  note: Title slide
        key right
    cue 2  before \u{201C}Second\u{201D}  note: Open the agent
        tab "Databricks"
        click "Finance"
    cue 3  before \u{201C}Last\u{201D}  note: plain note
    cue 4  before \u{201C}Last\u{201D}
        key right
    cue 5  end of script  note: Wrap
        BROKEN: unknown command \u{201C}clik\u{201D}
    5 cues, 4 with actions, 1 broken
    """
    check(lint.text == expected && lint.broken == 1, "lint lists every cue, its anchor word, its commands or its error")
    check(CueReport.lint(hidden).text == expected, "lint reads the same with cues hidden")
    check(CueReport.summary(ScriptParser.parse("[-> next]\nGo.").cues) == "1 cue, 1 with actions", "summary of a single cue")
    check(CueReport.lint(ScriptParser.parse("Just words.")).text == "no cues" && CueReport.lint(ScriptParser.parse("Just words.")).broken == 0,
          "lint of a script with no cues")
}

print("cues: raw text, markdown and broken cues")
do {
    let url = "https://example.com/a_b/*c*/~d?q=__x__&y=`1`#top"
    let docs = ScriptParser.parse("Read on. [**Docs** -> open \(url)] Then stop.")
    check(docs.cues.count == 1 && docs.cues[0].commands == [.open(url)] && docs.cues[0].note == "Docs",
          "a URL inside a cue is read before markdown clean-up")
    check(docs.display == "Read on. [\u{26A1}\u{FE0E} Docs] Then stop.", "and the note is cleaned for display")
    let selector = ScriptParser.parse(#"[_Open_ the agent -> click css "div.my_class > a:nth-child(2)"; type "__init__ *args*"]"# + "\nGo.")
    check(selector.cues.first?.commands == [.click(.css("div.my_class > a:nth-child(2)", nth: 1), count: 1), .type("__init__ *args*")] &&
          selector.cues.first?.note == "Open the agent", "selectors and typed text keep _ and *")
    let link = ScriptParser.parse("See [the docs -> here](https://example.com/x) and ![shot -> a](a.png) now.")
    check(link.cues.isEmpty && link.display == "See the docs -> here and now.", "a markdown link or image is not a cue")
    let heading = ScriptParser.parse("# Intro [-> next]\n\nHello there.")
    check(heading.cues.isEmpty && heading.display == "Intro [-> next]\n\nHello there.", "brackets in a heading are not cues")
    for arrow in ["->", "-->", "=>", "\u{2192}", "\u{21D2}"] {
        let parsed = ScriptParser.parse("[Next \(arrow) next]\nGo on.")
        check(parsed.cues.first?.commands == [.key(combo("right", 124), times: 1)] && parsed.cues.first?.note == "Next", "arrow \(arrow)")
    }
    let twoWay = ScriptParser.parse("[sync A <-> B]\nGo on.")
    check(twoWay.cues.count == 1 && !twoWay.cues[0].isAction && twoWay.display == "\u{25B8} sync A <-> B\nGo on.", "a two-way arrow leaves a note alone")

    let empty = ScriptParser.parse("[Next slide ->]\nGo on.")
    check(empty.cues.count == 1 && empty.cues[0].isAction && !empty.cues[0].isRunnable && empty.cues[0].commands.isEmpty &&
          empty.cues[0].error == "nothing after the arrow", "nothing after the arrow is a broken cue")
    check(empty.display == "\u{26A0}\u{FE0E} Next slide \u{2014} nothing after the arrow\nGo on.", "and is shown as broken")
    let partial = ScriptParser.parse(#"Go [x -> key right; clik; click "Save"] on."#)
    check(partial.cues[0].commands.isEmpty && partial.cues[0].error == "unknown command \u{201C}clik\u{201D}" &&
          partial.cues[0].source == #"key right; clik; click "Save""#, "one bad command disables the whole cue, source kept")
    check(partial.display == "Go [\u{26A0}\u{FE0E} x \u{2014} unknown command \u{201C}clik\u{201D}] on." && partial.tokenStrings == ["go", "on"],
          "an inline broken cue is shown in brackets and not tracked")
    check(CueFiring(cues: partial.cues, lead: 1).states == [.inert], "a broken cue never fires")
    let noNote = ScriptParser.parse("Go [-> key right x2] on.")
    check(noNote.display == "Go [\u{26A1}\u{FE0E} key right x2] on." && noNote.cues[0].note.isEmpty, "with no note the commands are shown")
    let crlf = ScriptParser.parse("[One -> next]\r\nFirst.\r\n\r\n[Two -> prev]\r\nSecond.")
    check(crlf.cues.map { $0.anchor } == [0, 1] && crlf.cues.allSatisfy { $0.isRunnable }, "Windows line endings")
    let quoted = ScriptParser.parse("> - [Quoted -> key space]\n\n1. [Listed -> key tab]\n\nWords.")
    check(quoted.cues.map { $0.note } == ["Quoted", "Listed"] && quoted.cues.allSatisfy { $0.isRunnable }, "cues in a block quote and a list")
}

print("cues: script.json")
do {
    let source = #"""
    {"segments":[
     {"id":"n01","text":"Sixteen stored procedures.","action":"Overview: KPI row","do":"key right"},
     {"id":"n02","text":"Not hope. Prove.","do":["tab \"Databricks\"","click \"Finance\" #2; wait 0.5"]},
     {"id":"n03","text":"Then we sign.","action":"Home -> Fleet Scan"},
     {"id":"n04","text":"Done [Close -> key escape] now.","do":"clik"},
     {"id":"n05","text":"Last.","do":7},
     {"id":"n06","text":"Really last.","action":"Fade","do":""},
     {"id":"n07","text":"Over.","do":"goto https://example.com/a_b/*c*/~d?x=__y__"}]}
    """#
    let parsed = ScriptParser.parse(source)
    let cues = parsed.cues
    check(parsed.tokenStrings == ["sixteen", "stored", "procedures", "not", "hope", "prove", "then", "we", "sign", "done", "now", "last",
                                  "really", "last", "over"], "narration is extracted as before")
    check(cues.count == 8, "eight cues (\(cues.count))")
    guard cues.count == 8 else { exit(1) }
    check(cues[0].note == "Overview: KPI row" && cues[0].source == "key right" && cues[0].commands == [.key(combo("right", 124), times: 1)],
          "do as a string, with the action as its note")
    check(cues[1].note.isEmpty && cues[1].source == #"tab "Databricks"; click "Finance" #2; wait 0.5"# &&
          cues[1].commands == [.tab("Databricks"), .click(.text("Finance", nth: 2), count: 1), .wait(0.5)], "do as an array, without an action")
    check(!cues[2].isAction && cues[2].note == "Home -> Fleet Scan", "an arrow in an action stays a note")
    check(cues[3].error == "unknown command \u{201C}clik\u{201D}" && cues[3].commands.isEmpty && cues[3].source == "clik", "a bad do is a broken cue")
    check(cues[4].note == "Close" && cues[4].commands == [.key(combo("escape", 53), times: 1)], "a bracket cue inside the text")
    check(cues[5].isAction && !cues[5].isRunnable && cues[5].error?.contains("string") == true, "a do of the wrong type is a broken cue")
    check(!cues[6].isAction && cues[6].note == "Fade", "an empty do is no do")
    check(cues[7].commands == [.goto("https://example.com/a_b/*c*/~d?x=__y__")], "a URL in do survives intact")
    check(cues.map { $0.anchor } == [0, 3, 6, 9, 10, 11, 12, 14], "anchors")
    check(parsed.display.hasPrefix("\u{26A1}\u{FE0E} Overview: KPI row\nSixteen stored procedures.\n\n\u{26A1}\u{FE0E} tab \"Databricks\"; click \"Finance\" #2; wait 0.5\nNot hope. Prove.\n\n\u{25B8} Home -> Fleet Scan\nThen we sign.\n\n\u{26A0}\u{FE0E} clik \u{2014} unknown command \u{201C}clik\u{201D}\nDone [\u{26A1}\u{FE0E} Close] now."),
          "display: note or commands after the marker")
    let hidden = ScriptParser.parse(source, showCues: false)
    check(hidden.cues.map { $0.anchor } == cues.map { $0.anchor } && hidden.cues.allSatisfy { $0.range.length == 0 } &&
          hidden.display.hasPrefix("Sixteen stored procedures.\n\nNot hope. Prove.\n\nThen we sign.\n\nDone now."), "the same with cues hidden")
    check(fromJSON.cues.count == 2 && fromJSON.cues.allSatisfy { !$0.isAction }, "the old script.json sample has two plain notes")
}

print("cues: narration table")
do {
    let source = """
    | Beat | Narration | On screen | Do |
    |---|---|---|---|
    | hook | Twenty-two questions. [Zoom -> key cmd+plus] Capital. | Home → Fleet Scan | `key right` |
    | mid | Reserves next. | | click "Open" #2<br>wait 0.5 |
    | end | **Let's talk.** | Badge 2 | — |
    | last | Goodbye. | Wave | open https://example.com/a_b/*c*/~d |
    """
    let parsed = ScriptParser.parse(source)
    let cues = parsed.cues
    check(parsed.tokenStrings == ["twenty", "two", "questions", "capital", "reserves", "next", "lets", "talk", "goodbye"], "narration is extracted")
    check(cues.count == 5 && parsed.headingRanges.count == 4, "five cues, four beats (\(cues.count))")
    guard cues.count == 5 else { exit(1) }
    check(cues[0].note == "Home \u{2192} Fleet Scan" && cues[0].commands == [.key(combo("right", 124), times: 1)],
          "a do cell in backticks; the on-screen arrow stays in the note")
    check(cues[1].note == "Zoom" && cues[1].commands == [.key(combo("plus", 24, command: true, shift: true), times: 1)],
          "a bracket cue inside the narration cell")
    check(cues[2].note.isEmpty && cues[2].source == #"click "Open" #2; wait 0.5"# &&
          cues[2].commands == [.click(.text("Open", nth: 2), count: 1), .wait(0.5)], "<br> separates commands; no note needed")
    check(!cues[3].isAction && cues[3].note == "Badge 2", "a dash in the do cell means no commands")
    check(cues[4].commands == [.open("https://example.com/a_b/*c*/~d")] && cues[4].note == "Wave", "a URL in a do cell survives intact")
    check(cues.map { $0.anchor } == [0, 3, 4, 6, 8], "anchors")
    check(!parsed.display.contains("*") && !parsed.display.contains("`"), "markdown is stripped from what is shown")
    let hidden = ScriptParser.parse(source, showCues: false)
    check(hidden.cues.map { $0.anchor } == [0, 3, 4, 6, 8] && hidden.tokenStrings == parsed.tokenStrings && hidden.cueRanges.isEmpty,
          "the same with cues hidden")

    let breadcrumbs = ScriptParser.parse("| Narration | On screen |\n|---|---|\n| One line. | Home -> Fleet Scan |\n")
    check(breadcrumbs.cues.count == 1 && !breadcrumbs.cues[0].isAction && breadcrumbs.display == "\u{25B8} Home -> Fleet Scan\nOne line.",
          "without a do column an on-screen arrow is only a note")
    let automation = ScriptParser.parse("| Automation steps | Voiceover | Visual |\n|---|---|---|\n| next | One line. | Slide 2 |\n| clik | Two. | Slide 3 |\n")
    check(automation.cues.count == 2 && automation.cues[0].commands == [.key(combo("right", 124), times: 1)] &&
          automation.cues[0].note == "Slide 2" && automation.cues[1].error != nil && automation.tokenStrings == ["one", "line", "two"],
          "a column headed automation is the do column")
    check(fromTable.cues.count == 2 && fromTable.cues.allSatisfy { !$0.isAction }, "the old table sample has two plain notes")

    // An older script: "Do" holds directions for a person. It was never shown and still is not.
    let directions = ScriptParser.parse("| Time | Do | Say |\n|---|---|---|\n| 0:00 | Show the catalog. Click `revenue`. | One governed definition. |\n| 0:45 | Ask: **What was revenue?** → $610M | Same question, two answers. |\n")
    check(directions.cues.isEmpty && directions.display == "One governed definition.\n\nSame question, two answers.",
          "a Do column of plain directions is left alone, as before")
    let mixed = ScriptParser.parse("| Say | Do |\n|---|---|\n| One. | Click the button |\n| Two. | next |\n")
    check(mixed.cues.count == 2 && mixed.cues[0].error != nil && mixed.cues[0].commands.isEmpty && mixed.cues[1].isRunnable,
          "once one cell is a command list, a cell that is not is a broken cue")
}

// MARK: Firing

/// A runnable cue anchored at a token, or a plain note.
func cue(at anchor: Int, runnable: Bool = true) -> ScriptCue {
    ScriptCue(range: NSRange(location: 0, length: 0), note: "", source: runnable ? "key right" : "",
              commands: runnable ? [.key(combo("right", 124), times: 1)] : [], error: nil, anchor: anchor)
}

print("firing: voice moves")
do {
    var firing = CueFiring(cues: [cue(at: 3), cue(at: 5), cue(at: 9)], lead: 0)
    check(firing.states == [.armed, .armed, .armed] && firing.thresholds == [3, 5, 9], "a new one is armed from the top")
    check(firing.voiceMoved(from: 0, to: 2).fire.isEmpty, "nothing fires before the first cue")
    let both = firing.voiceMoved(from: 2, to: 6)
    check(both.fire == [0, 1] && !both.startedHold, "a forward move across two cues returns both, in order")
    check(firing.states == [.fired, .fired, .armed], "they are marked fired")
    check(firing.voiceMoved(from: 6, to: 6).fire.isEmpty, "no move, no fire")
    let back = firing.voiceMoved(from: 6, to: 1)
    check(back.fire.isEmpty && !back.startedHold && firing.states == [.fired, .fired, .armed], "a backward move fires nothing and re-arms nothing")
    check(firing.voiceMoved(from: 1, to: 7).fire.isEmpty, "reading the line again does not fire its cues twice")
    check(firing.voiceMoved(from: 7, to: 9).fire == [2] && firing.voiceMoved(from: 9, to: 12).fire.isEmpty, "the last cue fires once")
    check(!firing.isHolding && firing.takeNext() == nil, "nothing is left")
}

print("firing: manual moves")
do {
    var firing = CueFiring(cues: [cue(at: 3), cue(at: 5), cue(at: 9)], lead: 0)
    firing.resync(cursor: 4)
    check(firing.states == [.passed, .armed, .armed], "a manual jump marks the cues behind it as passed")
    check(firing.voiceMoved(from: 4, to: 6).fire == [1], "reading on from there fires only what lies ahead")
    firing.resync(cursor: 5)
    check(firing.states == [.passed, .armed, .armed], "a cue just before the cursor's word is armed again by a manual move")
    firing.resync(cursor: 0)
    check(firing.states == [.armed, .armed, .armed], "restart re-arms everything")
    firing.resync(cursor: 10)
    check(firing.states == [.passed, .passed, .passed] && firing.voiceMoved(from: 10, to: 11).fire.isEmpty, "a jump past the end passes everything")
    var mixed = CueFiring(cues: [cue(at: 2, runnable: false), cue(at: 4)], lead: 0)
    mixed.resync(cursor: 9)
    check(mixed.states == [.inert, .passed], "notes stay inert through a resync")
    mixed.resync(cursor: 0)
    check(mixed.voiceMoved(from: 0, to: 5).fire == [1], "and are never returned")
}

print("firing: lead")
do {
    var firing = CueFiring(cues: [cue(at: 3), cue(at: 5), cue(at: 9)], lead: 1)
    check(firing.thresholds == [2, 4, 8], "lead 1 fires one word early")
    check(firing.voiceMoved(from: 0, to: 1).fire.isEmpty && firing.voiceMoved(from: 1, to: 2).fire == [0], "at the word before the cue")
    check(CueFiring(cues: [cue(at: 3), cue(at: 5), cue(at: 9)], lead: 99).thresholds == [0, 0, 4], "lead is clamped to 5")
    check(CueFiring(cues: [cue(at: 3), cue(at: 5), cue(at: 9)], lead: -3).thresholds == [3, 5, 9], "and to 0")
    check(CueFiring(cues: [cue(at: 10), cue(at: 4), cue(at: 12)], lead: 2).thresholds == [8, 8, 10], "a cue never fires ahead of the cue before it")
    var early = CueFiring(cues: [cue(at: 1)], lead: 1)
    check(early.trackingStarted(cursor: 0).isEmpty && early.voiceMoved(from: 0, to: 1).fire == [0], "lead does not make a cue a leading cue")
}

print("firing: leading cues and firing by hand")
do {
    var firing = CueFiring(cues: [cue(at: 0), cue(at: 0, runnable: false), cue(at: 0), cue(at: 3)], lead: 1)
    check(firing.trackingStarted(cursor: 0) == [0, 2], "cues before the first word fire when tracking starts at the top")
    check(firing.trackingStarted(cursor: 0).isEmpty, "once")
    check(firing.states == [.fired, .inert, .fired, .armed], "the rest wait")
    var later = CueFiring(cues: [cue(at: 0), cue(at: 3)], lead: 1)
    check(later.trackingStarted(cursor: 2).isEmpty && later.states == [.armed, .armed], "tracking that starts further down fires nothing")
    var byHand = CueFiring(cues: [cue(at: 2), cue(at: 4, runnable: false), cue(at: 6), cue(at: 8)], lead: 0)
    byHand.resync(cursor: 3)
    check(byHand.takeNext() == 2 && byHand.states == [.passed, .inert, .fired, .armed], "takeNext fires the next armed cue, skipping notes and passed cues")
    check(byHand.voiceMoved(from: 3, to: 7).fire.isEmpty, "a cue fired by hand does not fire again by voice")
    check(byHand.takeNext() == 3 && byHand.takeNext() == nil, "then the one after, then nothing")
}

print("firing: jump guard")
do {
    let cues = [cue(at: 20), cue(at: 22), cue(at: 30)]
    var firing = CueFiring(cues: cues, lead: 0)
    let jump = firing.voiceMoved(from: 0, to: 25)
    check(jump.fire.isEmpty && jump.startedHold, "a jump of more than 12 tokens fires nothing yet")
    check(firing.states == [.held, .held, .armed] && firing.isHolding, "the crossed cues are held")
    let behind = firing.voiceMoved(from: 25, to: 31)
    check(behind.fire.isEmpty && !behind.startedHold && firing.states == [.held, .held, .held],
          "a cue that comes due during the hold waits behind it, without a second hold")
    check(firing.releaseHeld(cursor: 31) == [0, 1, 2] && !firing.isHolding, "released in script order once the jump is confirmed")
    check(firing.releaseHeld(cursor: 31).isEmpty && firing.states == [.fired, .fired, .fired], "and only once")

    var twice = CueFiring(cues: [cue(at: 20), cue(at: 44), cue(at: 60)], lead: 0)
    _ = twice.voiceMoved(from: 0, to: 25)
    let second = twice.voiceMoved(from: 25, to: 45)
    check(second.fire.isEmpty && second.startedHold && twice.states == [.held, .held, .armed], "a second long jump during a hold holds its cues too")
    check(twice.releaseHeld(cursor: 45) == [0, 1] && twice.voiceMoved(from: 45, to: 46).fire.isEmpty, "one release fires them all, in order")

    var wrong = CueFiring(cues: cues, lead: 0)
    _ = wrong.voiceMoved(from: 0, to: 25)
    _ = wrong.voiceMoved(from: 25, to: 21)                  // the tracker thinks again
    check(wrong.releaseHeld(cursor: 21) == [0] && wrong.states == [.fired, .armed, .armed] && !wrong.isHolding,
          "after a wrong jump only the cues still behind the cursor fire; the rest are armed again")
    check(wrong.voiceMoved(from: 21, to: 23).fire == [1], "and fire normally when reached")

    var undone = CueFiring(cues: cues, lead: 0)
    _ = undone.voiceMoved(from: 0, to: 30)
    check(undone.releaseHeld(cursor: 2).isEmpty && undone.states == [.armed, .armed, .armed], "a jump that is taken back fires nothing")

    var manual = CueFiring(cues: cues, lead: 0)
    _ = manual.voiceMoved(from: 0, to: 30)
    manual.resync(cursor: 21)
    check(!manual.isHolding && manual.states == [.passed, .armed, .armed] && manual.releaseHeld(cursor: 30).isEmpty, "a manual move drops the hold")

    var byHand = CueFiring(cues: cues, lead: 0)
    _ = byHand.voiceMoved(from: 0, to: 25)
    check(byHand.takeNext() == 0 && byHand.releaseHeld(cursor: 25) == [1], "a held cue can be fired by hand; the hold releases the rest")

    var edge = CueFiring(cues: [cue(at: 10)], lead: 0)
    check(CueFiring.jumpGuard == 12 && edge.voiceMoved(from: 0, to: 12).fire == [0], "a move of exactly 12 tokens fires at once")
    var over = CueFiring(cues: [cue(at: 10)], lead: 0)
    check(over.voiceMoved(from: 0, to: 13).startedHold, "13 tokens is held")
    var empty = CueFiring(cues: [cue(at: 50)], lead: 0)
    let nothing = empty.voiceMoved(from: 0, to: 30)
    check(nothing.fire.isEmpty && !nothing.startedHold && !empty.isHolding, "a long jump that crosses no cue starts no hold")
}

print("firing: fired cues stay fired")
do {
    // Lead 1: the cue before token 3 fires at cursor 2, when its anchor is still ahead of the cursor.
    var firing = CueFiring(cues: [cue(at: 3), cue(at: 5), cue(at: 9)], lead: 1)
    check(firing.voiceMoved(from: 0, to: 2).fire == [0], "the cue fires one word early")
    firing.resyncKeepingFired(cursor: 2)                    // disarm, then arm again
    check(firing.states == [.fired, .armed, .armed], "arming again leaves a fired cue fired")
    check(firing.voiceMoved(from: 2, to: 3).fire.isEmpty, "the next voice move fires nothing")
    check(firing.voiceMoved(from: 3, to: 4).fire == [1], "the cue after it still fires once")
    firing.resyncKeepingFired(cursor: 7)
    check(firing.states == [.fired, .fired, .armed], "a non-manual resync never re-arms")
    firing.resyncKeepingFired(cursor: 10)
    check(firing.states == [.fired, .fired, .passed], "and passes over what is behind the cursor")
    firing.resync(cursor: 0)
    check(firing.states == [.armed, .armed, .armed], "only a manual move re-arms what has fired")

    var leading = CueFiring(cues: [cue(at: 0), cue(at: 4)], lead: 1)
    check(leading.trackingStarted(cursor: 0) == [0], "a leading cue fires when tracking starts at the top")
    leading.resyncKeepingFired(cursor: 0)
    check(leading.trackingStarted(cursor: 0).isEmpty, "and not again after a disarm and re-arm at the top")
    leading.resync(cursor: 0)                               // restart by hand
    check(leading.trackingStarted(cursor: 0) == [0] && leading.trackingStarted(cursor: 0).isEmpty, "after a restart by hand it fires once more, once")

    var byHand = CueFiring(cues: [cue(at: 3), cue(at: 5)], lead: 0)
    check(byHand.takeNext() == 0, "a cue fired by hand")
    byHand.resyncKeepingFired(cursor: 0)
    check(byHand.states == [.fired, .armed] && byHand.voiceMoved(from: 0, to: 4).fire.isEmpty, "stays fired through a re-arm too")

    var relead = CueFiring(cues: [cue(at: 3), cue(at: 9)], lead: 0)
    _ = relead.voiceMoved(from: 0, to: 3)
    relead.setLead(2)
    check(relead.thresholds == [1, 7] && relead.states == [.fired, .armed], "a new lead moves the thresholds and keeps the states")
}

print("firing: dropped holds")
do {
    let cues = [cue(at: 20), cue(at: 22), cue(at: 30)]
    var firing = CueFiring(cues: cues, lead: 0)
    _ = firing.voiceMoved(from: 0, to: 25)
    check(firing.states == [.held, .held, .armed], "two cues are on hold")
    firing.dropHolds()
    check(!firing.isHolding && firing.states == [.armed, .armed, .armed], "dropped holds are armed again, not passed")
    check(firing.releaseHeld(cursor: 25).isEmpty, "the hold that was dropped releases nothing")
    check(firing.voiceMoved(from: 25, to: 26).fire == [0, 1], "and they fire when the reader moves on")

    var mixed = CueFiring(cues: cues, lead: 0)
    _ = mixed.voiceMoved(from: 0, to: 12)
    _ = mixed.voiceMoved(from: 12, to: 20)                  // cue 1 fires
    _ = mixed.voiceMoved(from: 20, to: 40)                  // cues 2 and 3 held
    mixed.dropHolds()
    check(mixed.states == [.fired, .armed, .armed], "dropping holds leaves fired cues fired")

    var blocked = CueFiring(cues: cues, lead: 0)
    _ = blocked.voiceMoved(from: 0, to: 25)
    blocked.resyncKeepingFired(cursor: 25)
    check(!blocked.isHolding && blocked.states == [.passed, .passed, .armed], "a non-manual resync drops the hold as well")
}

print("firing: random moves")
do {
    var local = SplitMix64(state: 7)
    var problems = 0
    var firedTotal = 0
    for _ in 0..<400 {
        var anchor = 0
        let cues: [ScriptCue] = (0..<Int.random(in: 1...12, using: &local)).map { _ in
            anchor += Int.random(in: 0...9, using: &local)
            return cue(at: anchor, runnable: Int.random(in: 0..<5, using: &local) > 0)
        }
        var firing = CueFiring(cues: cues, lead: Int.random(in: 0...5, using: &local))
        var cursor = 0
        var last = -1
        func took(_ fired: [Int]) {
            for index in fired {
                if index <= last || !cues[index].isRunnable { problems += 1 }       // twice, out of order, or a note
                last = index
            }
            firedTotal += fired.count
        }
        took(firing.trackingStarted(cursor: 0))
        for _ in 0..<40 {
            switch Int.random(in: 0..<10, using: &local) {
            case 0:
                took(firing.releaseHeld(cursor: cursor))
                if firing.isHolding { problems += 1 }
            case 1:
                if let next = firing.takeNext() { took([next]) }
            default:
                let new = max(0, cursor + Int.random(in: -6...16, using: &local))
                let wasHolding = firing.isHolding
                let result = firing.voiceMoved(from: cursor, to: new)
                if new <= cursor, !result.fire.isEmpty || result.startedHold { problems += 1 }
                if !result.fire.isEmpty, wasHolding || new - cursor > CueFiring.jumpGuard { problems += 1 }
                if result.startedHold, !firing.isHolding || new - cursor <= CueFiring.jumpGuard { problems += 1 }
                took(result.fire)
                cursor = new
            }
        }
        if zip(firing.thresholds, firing.thresholds.dropFirst()).contains(where: { $0 > $1 }) { problems += 1 }
    }
    check(problems == 0 && firedTotal > 500, "400 random sessions: no cue fires twice, out of order, on a backward move or past the jump guard (\(firedTotal) fired)")
}

print("firing: a read-through with the tracker")
do {
    let parsed = ScriptParser.parse(actionSource, showCues: false)
    let words = parsed.tokenStrings
    let tracker = Tracker(tokens: words)
    var firing = CueFiring(cues: parsed.cues, lead: 1)
    check(firing.states == [.armed, .armed, .inert, .armed, .inert] && firing.thresholds == [0, 2, 5, 5, 10], "armed from a parsed script")
    var fired: [(cue: Int, cursor: Int)] = firing.trackingStarted(cursor: 0).map { ($0, 0) }
    var hypothesis: [String] = []
    var holds = 0
    for word in words {
        let old = tracker.cursor
        hypothesis.append(word)
        if tracker.update(hypothesisTail: hypothesis) {
            let result = firing.voiceMoved(from: old, to: tracker.cursor)
            if result.startedHold { holds += 1 }
            fired += result.fire.map { ($0, tracker.cursor) }
        }
    }
    check(fired.map { $0.cue } == [0, 1, 3] && holds == 0, "each runnable cue fires once, in order, with no hold (\(fired.map { $0.cue }))")
    check(fired.map { $0.cursor } == [0, 2, 5], "one word before its anchor (\(fired.map { $0.cursor }))")
}

// MARK: Geometry

func near(_ a: Double, _ b: Double, _ tolerance: Double = 1e-9) -> Bool { abs(a - b) <= tolerance }

print("pointer path")
do {
    check(near(PointerPath.duration(distance: 0, speed: 1), 0.30) && near(PointerPath.duration(distance: 1000, speed: 1), 0.65) &&
          near(PointerPath.duration(distance: 5000, speed: 1), 0.90), "duration is clamped to 0.30...0.90 s")
    check(near(PointerPath.duration(distance: 1000, speed: 2), 1.30) && near(PointerPath.duration(distance: 1000, speed: 0.5), 0.325),
          "and multiplied by the speed setting")
    check(PointerPath.ease(0) == 0 && PointerPath.ease(1) == 1 && near(PointerPath.ease(0.5), 0.5), "ease runs from 0 to 1 through the middle")
    check(PointerPath.ease(-1) == 0 && PointerPath.ease(2) == 1, "ease clamps its input")
    check(near(PointerPath.ease(0.25), 10 * pow(0.25, 3) - 15 * pow(0.25, 4) + 6 * pow(0.25, 5)), "ease is 10t³ − 15t⁴ + 6t⁵")
    let samples = (0...100).map { PointerPath.ease(Double($0) / 100) }
    check(zip(samples, samples.dropFirst()).allSatisfy { $0 <= $1 }, "ease never goes backwards")
    check(samples[1] < 0.001 && 1 - samples[99] < 0.001, "it starts and stops gently")

    let from = PointerPath.Point(x: 100, y: 200), to = PointerPath.Point(x: 500, y: 500)       // 500 points apart
    let straight = PointerPath.points(from: from, to: to, duration: 0.5, rate: 120, bow: 0)
    check(straight.count == 60 && straight.last == to, "one point per step, ending exactly on the target")
    check(straight.allSatisfy { near(($0.x - from.x) * 300 - ($0.y - from.y) * 400, 0, 1e-6) }, "bow 0 is a straight line")
    func along(_ p: PointerPath.Point) -> Double { ((p.x - from.x) * 400 + (p.y - from.y) * 300) / 500 }
    func aside(_ p: PointerPath.Point) -> Double { (-(p.x - from.x) * 300 + (p.y - from.y) * 400) / 500 }
    check(zip(straight, straight.dropFirst()).allSatisfy { along($0) <= along($1) } && along(straight[0]) > 0, "it only moves forward")
    let bowed = PointerPath.points(from: from, to: to, duration: 0.5, rate: 120, bow: 0.1)
    check(bowed.count == 60 && bowed.last == to, "a bowed path has the same steps and the same end")
    check(near(aside(bowed[29]), 50, 1e-6) && near(along(bowed[29]), 250, 1e-6), "its midpoint sits bow × distance to the side")
    check(near(bowed.map(aside).max() ?? 0, 50, 1e-6) && bowed.allSatisfy { aside($0) >= -1e-9 }, "and nowhere further out")
    let other = PointerPath.points(from: from, to: to, duration: 0.5, rate: 120, bow: -0.1)
    check(near(aside(other[29]), -50, 1e-6), "the sign of bow picks the side")
    check(PointerPath.points(from: from, to: to, duration: 0, rate: 120, bow: 0.1) == [to], "no time at all is one point: the target")
    check(PointerPath.points(from: from, to: to, duration: 0.004, rate: 120, bow: 0.1) == [to], "less than one step is one point")
    check(PointerPath.points(from: to, to: to, duration: 0.3, rate: 120, bow: 0.1).allSatisfy { $0 == to }, "a move of no distance stays put")
    check(PointerPath.points(from: from, to: to, duration: 0.9, rate: 120, bow: 0.08).count == 108, "0.9 s at 120 per second is 108 points")
}

print("browser geometry")
do {
    let page = BrowserGeometry.Page(screenX: 100, screenY: 50, outerWidth: 1200, outerHeight: 900, innerWidth: 1200, innerHeight: 813,
                                    devicePixelRatio: 2)
    check(near(BrowserGeometry.zoom(page, backingScale: 2), 1) && near(BrowserGeometry.topChrome(page, backingScale: 2), 87) &&
          near(BrowserGeometry.sideGap(page, backingScale: 2), 0), "100% zoom on a Retina display: 87 points of browser furniture")
    check(BrowserGeometry.screenPoint(clientX: 10, clientY: 20, page: page, backingScale: 2) == PointerPath.Point(x: 110, y: 157),
          "viewport pixels become screen points below the furniture")

    // The same window at 125% page zoom: CSS pixels are bigger, so there are fewer of them.
    var zoomed = page
    zoomed.devicePixelRatio = 2.5
    zoomed.innerWidth = 960
    zoomed.innerHeight = 650.4
    check(near(BrowserGeometry.zoom(zoomed, backingScale: 2), 1.25) && near(BrowserGeometry.topChrome(zoomed, backingScale: 2), 87, 1e-9) &&
          near(BrowserGeometry.sideGap(zoomed, backingScale: 2), 0), "125% page zoom: the furniture is the same height")
    let point = BrowserGeometry.screenPoint(clientX: 100, clientY: 100, page: zoomed, backingScale: 2)
    check(near(point.x, 225) && near(point.y, 262), "and page pixels are scaled by the zoom")

    let plain = BrowserGeometry.Page(screenX: 0, screenY: 25, outerWidth: 1440, outerHeight: 875, innerWidth: 1440, innerHeight: 788,
                                     devicePixelRatio: 1)
    check(BrowserGeometry.screenPoint(clientX: 720, clientY: 394, page: plain, backingScale: 1) == PointerPath.Point(x: 720, y: 506),
          "a non-Retina display")
    var pinched = plain
    pinched.visualScale = 2
    pinched.visualLeft = 100
    pinched.visualTop = 50
    check(BrowserGeometry.screenPoint(clientX: 150, clientY: 80, page: pinched, backingScale: 1) == PointerPath.Point(x: 100, y: 25 + 87 + 60),
          "pinch zoom scales from the visual viewport's corner")
    var docked = plain
    docked.innerWidth = 1040
    check(near(BrowserGeometry.sideGap(docked, backingScale: 1), 400), "docked DevTools show up as a side gap")
    let secondDisplay = BrowserGeometry.Page(screenX: -1920, screenY: -200, outerWidth: 1920, outerHeight: 1080, innerWidth: 1920, innerHeight: 1080,
                                             devicePixelRatio: 1)
    check(BrowserGeometry.screenPoint(clientX: 10, clientY: 10, page: secondDisplay, backingScale: 1) == PointerPath.Point(x: -1910, y: -190) &&
          near(BrowserGeometry.topChrome(secondDisplay, backingScale: 1), 0), "full screen on a display to the left: no furniture, negative coordinates")
}

// MARK: Tracker

var rng = SplitMix64(state: 42)
let n = tokens.count

print("tracker: clean read")
do {
    let tracker = Tracker(tokens: tokens)
    let trace = run(tracker, heard: tokens, rng: &rng)
    let lag = zip(trace, 1...n).map { $1 - $0 }.max() ?? 0
    check(tracker.cursor == n, "reaches the end (\(tracker.cursor)/\(n))")
    check(lag <= 1, "never more than one word behind (max lag \(lag))")
    check(maxBackstep(trace) == 0, "never moves backwards")
}

print("tracker: clean read with unstable partial results and task restarts")
do {
    let tracker = Tracker(tokens: tokens)
    let trace = run(tracker, heard: tokens, resetAt: [37, 90, 91, 160], unstable: true, rng: &rng)
    check(tracker.cursor == n, "reaches the end (\(tracker.cursor)/\(n))")
    check(maxBackstep(trace) == 0, "never moves backwards")
    let lag = zip(trace, 1...n).map { $1 - $0 }.max() ?? 0
    check(lag <= 3, "stays within three words (max lag \(lag))")
}

print("tracker: noisy recognition (substitutions, dropped words, fillers)")
do {
    var worstLag = 0, worstShortfall = 0, worstBack = 0
    for seed in 1...40 {
        var local = SplitMix64(state: UInt64(seed))
        var heard: [String] = []
        var position: [Int] = []          // true script position after each heard word
        var lastSolid = 0                 // position after the last two-in-a-row correctly heard words
        var previousCorrect = false
        for (index, token) in tokens.enumerated() {
            let roll = Int.random(in: 0..<100, using: &local)
            if roll < 12 {
                heard.append(wrongWords.randomElement(using: &local)!)       // misheard
                previousCorrect = false
            } else if roll < 18 {
                previousCorrect = false
                continue                                                      // dropped
            } else {
                heard.append(token)
                if previousCorrect { lastSolid = index + 1 }
                previousCorrect = true
            }
            position.append(index + 1)
            if Int.random(in: 0..<100, using: &local) < 6 {
                heard.append(fillerWords.randomElement(using: &local)!)       // filler
                position.append(index + 1)
                previousCorrect = false
            }
        }
        let tracker = Tracker(tokens: tokens)
        let trace = run(tracker, heard: heard, unstable: true, rng: &local)
        // lag measured a few words later, since evidence needs a word or two to settle
        for k in 6..<trace.count { worstLag = max(worstLag, position[k - 3] - trace[k]) }
        worstShortfall = max(worstShortfall, lastSolid - tracker.cursor)
        worstBack = max(worstBack, maxBackstep(trace))
    }
    check(worstShortfall <= 0, "always reaches the last clearly heard words (worst shortfall \(worstShortfall))")
    check(worstLag <= 6, "keeps up through noise (worst lag \(worstLag) words)")
    check(worstBack == 0, "noise never causes a backward jump (worst \(worstBack))")
}

print("tracker: ad-lib in the middle")
do {
    let tracker = Tracker(tokens: tokens)
    let aside = TextNormalizer.tokens("honestly I see something like that at pretty much every customer we work with these days")
    let heard = Array(tokens[0..<80]) + aside + Array(tokens[80...])
    let trace = run(tracker, heard: heard, rng: &rng)
    let during = trace[80..<(80 + aside.count)]
    check(during.allSatisfy { abs($0 - 80) <= 2 }, "cursor holds during the ad-lib (range \(during.min()!)...\(during.max()!))")
    check(trace[80 + aside.count + 2] >= 82, "picks up again within three words")
    check(tracker.cursor == n, "reaches the end")
}

print("tracker: skipping ahead")
do {
    let tracker = Tracker(tokens: tokens)
    let heard = Array(tokens[0..<60]) + Array(tokens[95...])
    let trace = run(tracker, heard: heard, rng: &rng)
    check(trace[59] == 60, "at 60 before the skip")
    var caughtUp: Int? = nil
    for k in 60..<trace.count {
        let expected: Int = k + 36          // heard[k] is tokens[k + 35], so the cursor should be one past it
        if trace[k] == expected { caughtUp = k; break }
    }
    let took: Int = caughtUp.map { $0 - 59 } ?? -1
    check(took >= 1 && took <= 5, "catches up within five words of a 35-word skip (took \(took))")
    check(tracker.cursor == n, "reaches the end")
}

print("tracker: re-take of a sentence")
do {
    let tracker = Tracker(tokens: tokens)
    let heard = Array(tokens[0..<120]) + Array(tokens[100...])
    let trace = run(tracker, heard: heard, rng: &rng)
    check(trace[119] == 120, "at 120 before the re-take")
    var back: Int? = nil
    for k in 120..<trace.count where trace[k] < 115 { back = k; break }
    let tookBack: Int = back.map { $0 - 119 } ?? -1
    check(tookBack >= 1 && tookBack <= 7, "follows the reader back within a few words (took \(tookBack))")
    check(tracker.cursor == n, "reaches the end")
}

print("tracker: repeated phrases")
do {
    let refrain = ScriptParser.parse("""
    We migrate the data. We validate the data. We certify the data. Then we migrate the code. \
    We validate the code. We certify the code. Then we migrate the jobs. We validate the jobs. We certify the jobs.
    """).tokenStrings
    let tracker = Tracker(tokens: refrain)
    let trace = run(tracker, heard: refrain, unstable: true, rng: &rng)
    check(tracker.cursor == refrain.count, "reaches the end")
    check(maxBackstep(trace) == 0, "never jumps back to an earlier copy of the phrase")
    let ahead = zip(trace, 1...refrain.count).map { $0 - $1 }.max() ?? 0
    check(ahead <= 0, "never jumps ahead to a later copy of the phrase")
}

print("tracker: compound words")
do {
    let jargon = ScriptParser.parse("We moved the workload onto Lakebase and governed it with Unity Catalog in one afternoon.").tokenStrings
    let tracker = Tracker(tokens: jargon)
    let heard = TextNormalizer.tokens("we moved the workload onto lake base and governed it with unity catalogue in one afternoon")
    _ = run(tracker, heard: heard, rng: &rng)
    check(tracker.cursor == jargon.count, "\"lake base\" follows \"Lakebase\" (\(tracker.cursor)/\(jargon.count))")
}

print("tracker: speed")
do {
    let long = Array(repeating: tokens, count: 12).flatMap { $0 }
    let tracker = Tracker(tokens: long)
    let start = Date()
    _ = run(tracker, heard: long, rng: &rng)
    let perUpdate = Date().timeIntervalSince(start) / Double(long.count) * 1000
    check(tracker.cursor == long.count, "tracks a \(long.count)-word script to the end")
    check(perUpdate < 2, String(format: "%.3f ms per update", perUpdate))
}

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
