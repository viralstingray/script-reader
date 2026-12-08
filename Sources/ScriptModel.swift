import Foundation

// MARK: - Model

/// One whitespace-delimited word exactly as it is shown on screen.
struct ScriptWord {
    let range: NSRange      // location in Script.display (UTF-16)
    let sentence: Int       // index into Script.sentences
    let firstToken: Int     // index into Script.tokens
    let tokenCount: Int     // 0 for things nobody pronounces, e.g. "—"
}

/// One normalised, speakable unit. "$65K" is one word but three tokens: sixty, five, k.
struct ScriptToken {
    let norm: String
    let word: Int
}

struct Script {
    var display = ""
    var words: [ScriptWord] = []
    var tokens: [ScriptToken] = []
    var sentences: [Range<Int>] = []       // ranges of word indices
    var cueRanges: [NSRange] = []          // stage directions: shown, never tracked
    var cues: [ScriptCue] = []             // every stage direction in order, hidden ones too (range length 0)
    var headingRanges: [NSRange] = []

    var tokenStrings: [String] { tokens.map { $0.norm } }

    /// The word the tracker cursor is pointing at (words.count once the script is finished).
    func wordIndex(forCursor cursor: Int) -> Int {
        cursor < tokens.count ? tokens[max(0, cursor)].word : words.count
    }

    /// The first cursor position at or after the given word.
    func cursor(forWord word: Int) -> Int {
        var w = max(0, word)
        while w < words.count {
            if words[w].tokenCount > 0 { return words[w].firstToken }
            w += 1
        }
        return tokens.count
    }

    /// The word whose range contains (or is nearest before) a character index.
    func wordIndex(atCharacter index: Int) -> Int? {
        guard !words.isEmpty else { return nil }
        var lo = 0, hi = words.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if words[mid].range.location <= index { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }
}

// MARK: - Normalisation

enum TextNormalizer {
    private static let spellOut: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .spellOut
        f.locale = Locale(identifier: "en_US")
        return f
    }()
    private static let digitNames = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]

    /// Lower-cased, punctuation-free tokens with numbers spelled out, so the script's
    /// "$65K" and the recogniser's "65k" or "sixty-five K" all compare equal.
    static func tokens(_ text: String) -> [String] {
        var out: [String] = []
        var letters = ""
        var digits = ""
        func flushLetters() {
            if !letters.isEmpty { out.append(letters); letters = "" }
        }
        func flushDigits() {
            if !digits.isEmpty { out.append(contentsOf: spell(digits)); digits = "" }
        }

        let folded = text.folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: nil).lowercased()
        let chars = Array(folded)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            let nextIsDigit = i + 1 < chars.count && chars[i + 1].isASCII && chars[i + 1].isNumber
            if c.isASCII && c.isNumber {
                flushLetters()
                digits.append(c)
            } else if (c == "," || c == ".") && !digits.isEmpty && nextIsDigit {
                if c == "." { digits.append(c) }        // keep decimals, drop thousands separators
            } else if c.isLetter {
                flushDigits()
                letters.append(c)
            } else if c == "'" || c == "\u{2019}" || c == "\u{2018}" {
                // apostrophes vanish: "it's" -> "its"
            } else {
                flushLetters()
                flushDigits()
                switch c {
                case "&": out.append("and")
                case "%": out.append("percent")
                case "+": out.append("plus")
                default: break
                }
            }
            i += 1
        }
        flushLetters()
        flushDigits()
        return out
    }

    private static func spell(_ number: String) -> [String] {
        let parts = number.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        var words: [String] = []
        let whole = parts.first ?? ""
        if whole.count > 12 || (whole.hasPrefix("0") && whole.count > 1) {
            words += whole.compactMap { $0.wholeNumberValue }.map { digitNames[$0] }
        } else if let n = Int(whole), let spoken = spellOut.string(from: NSNumber(value: n)) {
            words += spoken.split(whereSeparator: { !$0.isLetter }).map(String.init)
        }
        for fraction in parts.dropFirst() where !fraction.isEmpty {
            words.append("point")
            words += fraction.compactMap { $0.wholeNumberValue }.map { digitNames[$0] }
        }
        return words
    }
}

// MARK: - Parsing

/// Turns any supported source into a Script:
///   - plain text / markdown (headings and [bracketed cues] are shown but not tracked)
///   - a markdown table with a "Narration" column (the video-script skill's readable script)
///   - demo-studio script.json ({ segments: [{ id, text, action }] })
///
/// A cue carries commands (an action cue) when:
///   - a [bracketed cue] contains an arrow: `[note -> key right; click "Save"]`, on its own line or
///     inside spoken text. A selector that needs `[` or `]` cannot be written this way;
///   - a JSON segment has a `"do"` key (a string, or an array of strings);
///   - a narration table has a column headed `do` or `… automation …`.
/// An on-screen table column and a JSON `action` stay plain notes even when they hold an arrow.
enum ScriptParser {
    /// A cue as a source format produces it, before it has a place in the display.
    private struct CueDraft {
        var note: String
        var source = ""
        var commands: [ActionCommand] = []
        var error: String?

        static func plain(_ note: String) -> CueDraft { CueDraft(note: note) }

        /// A cue written with commands. They all parse or the cue is broken: never a partial list.
        static func action(note: String, source: String) -> CueDraft {
            var draft = CueDraft(note: note, source: source)
            if source.isEmpty {
                draft.error = "nothing after the arrow"
            } else {
                do {
                    draft.commands = try ActionParser.parse(source)
                } catch let failure as ActionParser.Failure {
                    draft.error = failure.message
                } catch {
                    draft.error = "the commands could not be read"
                }
            }
            return draft
        }

        var isAction: Bool { !source.isEmpty || error != nil }

        /// What follows the marker: the note (or the commands when there is none), then what is wrong.
        private var label: String {
            let shown = note.isEmpty ? ScriptParser.oneLine(source) : note
            guard let error else { return shown }
            return shown.isEmpty ? error : shown + " \u{2014} " + ScriptParser.oneLine(error)
        }
        private var marker: String { error == nil ? "\u{26A1}\u{FE0E} " : "\u{26A0}\u{FE0E} " }

        /// The cue on a line of its own.
        var lineText: String { isAction ? marker + label : "\u{25B8} " + note }
        /// An action cue inside a spoken line. (A plain inline note is shown exactly as written.)
        var inlineText: String { "[" + marker + label + "]" }
    }

    private enum Block {
        case heading(String)
        case cue(CueDraft)
        case spoken(String)         // may hold placeholders for inline action cues: see CueLifter
        case gap
    }

    /// Lifts bracketed action cues out of a raw line before `cleanInline` can corrupt their URLs and
    /// selectors. Each one is swapped for a placeholder, two private-use characters around its index,
    /// which `cleanInline` leaves alone and `assemble` turns back into a cue.
    private final class CueLifter {
        private(set) var drafts: [CueDraft] = []
        private let open: Character
        private let close: Character
        private let bracket = try! NSRegularExpression(pattern: #"\[[^\]\n]*\]"#)
        /// A placeholder (group 1 is its index) or a bracketed note (group 2).
        let cue: NSRegularExpression
        /// The same with the white space before it: what is removed when cues are hidden.
        let hiddenCue: NSRegularExpression

        init(avoiding text: String) {
            // Two private-use characters the script does not use itself.
            var free: [Character] = []
            var value: UInt32 = 0xE000
            while free.count < 2, value <= 0xF8FF {
                if let scalar = Unicode.Scalar(value), !text.unicodeScalars.contains(scalar) { free.append(Character(scalar)) }
                value += 1
            }
            open = free.count == 2 ? free[0] : "\u{E000}"
            close = free.count == 2 ? free[1] : "\u{E001}"
            let pattern = "\(open)(\\d+)\(close)|(\\[[^\\]\\n\(open)]*\\])"
            cue = try! NSRegularExpression(pattern: pattern)
            hiddenCue = try! NSRegularExpression(pattern: "\\s*(?:" + pattern + ")")
        }

        func reset() { drafts.removeAll() }

        /// Bracket groups that hold an arrow become placeholders. Markdown images and links
        /// (`![…]`, `[…](…)`) are left for `cleanInline`.
        func lift(_ raw: String) -> String {
            guard raw.contains("[") else { return raw }
            let ns = raw as NSString
            var out = ""
            var copied = 0
            for match in bracket.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
                let range = match.range
                if range.location > 0, ns.character(at: range.location - 1) == 0x21 { continue }             // !
                if NSMaxRange(range) < ns.length, ns.character(at: NSMaxRange(range)) == 0x28 { continue }  // (
                let inside = ns.substring(with: NSRange(location: range.location + 1, length: range.length - 2))
                guard let split = ActionParser.splitArrow(inside) else { continue }
                out += ns.substring(with: NSRange(location: copied, length: range.location - copied))
                out += "\(open)\(drafts.count)\(close)"
                drafts.append(.action(note: ScriptParser.cleanInline(split.note), source: split.commands))
                copied = NSMaxRange(range)
            }
            return copied == 0 ? raw : out + ns.substring(from: copied)
        }

        /// The cue a match of `cue` or `hiddenCue` stands for, and whether it is one of ours (lifted)
        /// rather than a bracketed note. nil for text that only looks like a placeholder.
        func draft(for match: NSTextCheckingResult, in text: NSString) -> (draft: CueDraft, lifted: Bool)? {
            let index = match.range(at: 1)
            if index.location != NSNotFound {
                guard let number = Int(text.substring(with: index)), number < drafts.count else { return nil }
                return (drafts[number], true)
            }
            let written = text.substring(with: match.range(at: 2))
            return (.plain(String(written.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)), false)
        }

        /// True when the whole text is one placeholder: an action cue on a line of its own.
        func wholeLine(_ text: String) -> CueDraft? {
            guard text.first == open, text.last == close, let number = Int(text.dropFirst().dropLast()),
                  number >= 0, number < drafts.count else { return nil }
            return drafts[number]
        }
    }

    static func parse(_ raw: String, showCues: Bool = true) -> Script {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lifter = CueLifter(avoiding: text)
        let blocks = jsonBlocks(text, lifter) ?? tableBlocks(text, lifter) ?? plainBlocks(text, lifter)
        return assemble(blocks, lifter, showCues: showCues)
    }

    // MARK: Sources

    private static func jsonBlocks(_ text: String, _ lifter: CueLifter) -> [Block]? {
        lifter.reset()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else { return nil }

        var items: [[String: Any]] = []
        if let dict = object as? [String: Any] {
            for key in ["segments", "scenes", "beats", "lines", "script"] {
                if let array = dict[key] as? [[String: Any]] { items = array; break }
            }
        } else if let array = object as? [[String: Any]] {
            items = array
        }
        guard !items.isEmpty else { return nil }

        func value(_ item: [String: Any], _ keys: [String]) -> String? {
            for key in keys {
                if let value = item[key] as? String, !oneLine(value).isEmpty { return value }
            }
            return nil
        }
        func first(_ item: [String: Any], _ keys: [String]) -> String? {
            value(item, keys).map(oneLine)
        }
        /// `"do"`: a command list, or an array of them. Kept as written: no markdown clean-up.
        func commands(_ item: [String: Any], note: String) -> CueDraft? {
            let lists: [String]
            switch item["do"] {
            case nil, is NSNull: return nil
            case let text as String: lists = [text]
            case let array as [String]: lists = array
            default: return CueDraft(note: note, error: "the do value must be a string or a list of strings")
            }
            let source = lists.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                .joined(separator: "; ")
            return source.isEmpty ? nil : .action(note: note, source: source)
        }

        var blocks: [Block] = []
        var sawSpoken = false
        for item in items {
            if let title = first(item, ["title", "beat", "name"]) { blocks.append(.heading(title)) }
            let note = first(item, ["action", "on_screen", "onScreen", "visual", "screen"])
            if let action = commands(item, note: note ?? "") {
                blocks.append(.cue(action))
            } else if let note {
                blocks.append(.cue(.plain(note)))
            }
            if let spoken = value(item, ["text", "narration", "voiceover", "vo", "line", "say"]) {
                blocks.append(.spoken(oneLine(lifter.lift(spoken))))
                sawSpoken = true
            }
            blocks.append(.gap)
        }
        return sawSpoken ? blocks : nil
    }

    private static func tableBlocks(_ text: String, _ lifter: CueLifter) -> [Block]? {
        lifter.reset()
        let lines = text.components(separatedBy: "\n")
        func column(_ header: [String], containing names: [String], exactly exact: [String] = [], not taken: Int? = nil) -> Int? {
            header.indices.first { index in
                index != taken && (exact.contains(header[index]) || names.contains { header[index].contains($0) })
            }
        }
        // A document may hold several narration tables (one per section) among prose, notes and
        // tables that are not narration. Every narration table is read, in order; the Markdown
        // heading above each one becomes its heading; everything else is production notes.
        var blocks: [Block] = []
        var sawSpoken = false
        var pendingHeading: String?
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                pendingHeading = cleanInline(String(trimmed.drop { $0 == "#" }))
            }
            guard line.contains("|"), i + 1 < lines.count, isSeparatorRow(lines[i + 1]) else {
                i += 1
                continue
            }
            let header = cells(line).map { $0.lowercased() }
            var j = i + 2
            // The commands column is settled first, so it is never also the narration or the on-screen column.
            var doColumn = header.firstIndex { cleanInline($0) == "do" || $0.contains("automation") }
            guard let spokenColumn = column(header, containing: ["narration", "voiceover", "voice-over", "voice over", "script", "spoken", "you say"],
                                            exactly: ["vo", "say", "line", "lines", "copy"], not: doColumn) else {
                while j < lines.count, lines[j].contains("|") { j += 1 }      // not narration: skip the whole table
                i = j
                continue
            }
            let cueColumn = column(header, containing: ["on screen", "on-screen", "screen", "action", "visual", "shot"], not: doColumn)
            let beatColumn = column(header, containing: ["beat", "scene", "section", "segment"], not: doColumn)
            // Older scripts have a "Do" column of plain directions ("Show the catalog, click revenue") that was
            // never shown. A column headed just `do` therefore counts only when a cell in it is a command list.
            if let column = doColumn, !header[column].contains("automation") {
                var k = j
                var holdsCommands = false
                while !holdsCommands, k < lines.count, lines[k].contains("|") {
                    let row = cells(lines[k])
                    if column < row.count, let source = commandCell(row[column]) { holdsCommands = (try? ActionParser.parse(source)) != nil }
                    k += 1
                }
                if !holdsCommands { doColumn = nil }
            }
            if let heading = pendingHeading, !heading.isEmpty, beatColumn == nil { blocks.append(.heading(heading)) }
            pendingHeading = nil
            while j < lines.count, lines[j].contains("|") {
                let row = cells(lines[j])
                func cell(_ index: Int?) -> String? {
                    guard let index, index < row.count else { return nil }
                    let value = cleanInline(row[index])
                    return value.isEmpty ? nil : value
                }
                if let beat = cell(beatColumn) { blocks.append(.heading(beat)) }
                let note = cell(cueColumn)
                if let doColumn, doColumn < row.count, let source = commandCell(row[doColumn]) {
                    blocks.append(.cue(.action(note: note ?? "", source: source)))
                } else if let note {
                    blocks.append(.cue(.plain(note)))
                }
                if spokenColumn < row.count {
                    let spoken = cleanInline(lifter.lift(row[spokenColumn]))
                    if !spoken.isEmpty {
                        blocks.append(.spoken(spoken))
                        sawSpoken = true
                    }
                }
                blocks.append(.gap)
                j += 1
            }
            i = j
        }
        if sawSpoken { return blocks }
        return nil
    }

    /// The commands in a table's `do` cell, raw: `cleanInline` would corrupt URLs and selectors.
    /// A code span around the cell (or around each line of it) is dropped, `<br>` separates commands,
    /// and an empty cell or a lone dash means the row has none.
    private static func commandCell(_ cell: String) -> String? {
        func bare(_ text: String) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard trimmed.count >= 2, trimmed.hasPrefix("`"), trimmed.hasSuffix("`"),
                  !trimmed.dropFirst().dropLast().contains("`") else { return trimmed }
            return String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        let source = replace(bare(cell), #"(?i)<br\s*/?>"#, "\u{1}").components(separatedBy: "\u{1}")
            .map(bare).filter { !$0.isEmpty }.joined(separator: "; ")
        return source.isEmpty || matches(source, #"^[-\x{2013}\x{2014}]+$"#) ? nil : source
    }

    private static func plainBlocks(_ text: String, _ lifter: CueLifter) -> [Block] {
        lifter.reset()
        var lines = text.components(separatedBy: "\n")
        // YAML front matter
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---",
           let close = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            lines.removeSubrange(0...close)
        }

        var blocks: [Block] = []
        for line in lines {
            var body = line.trimmingCharacters(in: .whitespaces)
            if body.isEmpty || matches(body, #"^([-*_]\s*){3,}$"#) {
                blocks.append(.gap)
                continue
            }
            if matches(body, #"^#{1,6}\s+\S"#) {
                let title = cleanInline(replace(replace(body, #"^#{1,6}\s+"#, ""), #"\s+#+$"#, ""))
                blocks.append(.gap)
                if !title.isEmpty { blocks.append(.heading(title)) }
                continue
            }
            body = replace(body, #"^>\s?"#, "")                    // block quote
            body = replace(body, #"^([-*+]|\d{1,3}[.)])\s+"#, "")   // list marker
            let cleaned = cleanInline(lifter.lift(body))
            if cleaned.isEmpty { continue }
            if let action = lifter.wholeLine(cleaned) {
                blocks.append(.cue(action))
            } else if cleaned.hasPrefix("["), cleaned.hasSuffix("]"), !cleaned.dropFirst().contains("[") {
                let cue = String(cleaned.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                if !cue.isEmpty { blocks.append(.cue(.plain(cue))) }
            } else {
                blocks.append(.spoken(cleaned))
            }
        }
        return blocks
    }

    // MARK: Assembly

    private static func assemble(_ blocks: [Block], _ lifter: CueLifter, showCues: Bool) -> Script {
        var script = Script()
        let display = NSMutableString()
        var spokenRanges: [NSRange] = []
        var pendingGap = false

        func append(_ text: String) -> NSRange {
            if display.length > 0 { display.append(pendingGap ? "\n\n" : "\n") }
            pendingGap = false
            let range = NSRange(location: display.length, length: (text as NSString).length)
            display.append(text)
            return range
        }
        func add(_ draft: CueDraft, at range: NSRange) {
            script.cues.append(ScriptCue(range: range, note: draft.note, source: draft.source,
                                         commands: draft.commands, error: draft.error, anchor: 0))
        }

        // Cues are in `script.cues` whether or not they are on show. A hidden cue takes no room: its
        // range is empty and sits where the cue would have been.
        for block in blocks {
            switch block {
            case .gap: pendingGap = display.length > 0
            case .heading(let text): script.headingRanges.append(append(text))
            case .cue(let draft):
                add(draft, at: showCues ? append(draft.lineText) : NSRange(location: display.length, length: 0))
            case .spoken(let text):
                let ns = text as NSString
                let whole = NSRange(location: 0, length: ns.length)
                let line = NSMutableString()
                var found: [(draft: CueDraft, range: NSRange)] = []       // ranges within `line`
                var copied = 0
                for match in (showCues ? lifter.cue : lifter.hiddenCue).matches(in: text, range: whole) {
                    guard let cue = lifter.draft(for: match, in: ns) else { continue }
                    line.append(ns.substring(with: NSRange(location: copied, length: match.range.location - copied)))
                    copied = NSMaxRange(match.range)
                    var shown = ""
                    if showCues { shown = cue.lifted ? cue.draft.inlineText : ns.substring(with: match.range) }
                    found.append((cue.draft, NSRange(location: line.length, length: (shown as NSString).length)))
                    line.append(shown)
                }
                line.append(ns.substring(from: copied))

                let trimmed = showCues ? line as String : (line as String).trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {                // nothing but hidden cues
                    for cue in found { add(cue.draft, at: NSRange(location: display.length, length: 0)) }
                    continue
                }
                let lead = showCues ? 0 : line.range(of: trimmed).location     // white space trimmed from the front
                let range = append(trimmed)
                spokenRanges.append(range)
                for cue in found {
                    let offset = min(max(cue.range.location - lead, 0), range.length - cue.range.length)
                    add(cue.draft, at: NSRange(location: range.location + offset, length: cue.range.length))
                }
            }
        }

        let ns = display.copy() as! NSString
        script.display = ns as String
        script.cueRanges = script.cues.map { $0.range }.filter { $0.length > 0 }
        script.cueRanges.sort { $0.location < $1.location }
        let cues = script.cueRanges

        func isCue(_ range: NSRange) -> Bool {
            cues.contains { NSIntersectionRange($0, range).length > 0 }
        }
        func isSpace(_ unit: unichar) -> Bool {
            guard let scalar = Unicode.Scalar(unit) else { return false }
            return CharacterSet.whitespacesAndNewlines.contains(scalar)
        }

        for spoken in spokenRanges {
            ns.enumerateSubstrings(in: spoken, options: [.bySentences, .substringNotRequired]) { _, sentenceRange, _, _ in
                var firstWord = script.words.count
                var i = sentenceRange.location
                let end = NSMaxRange(sentenceRange)
                while i < end {
                    while i < end, isSpace(ns.character(at: i)) { i += 1 }
                    let start = i
                    while i < end, !isSpace(ns.character(at: i)) { i += 1 }
                    guard i > start else { continue }
                    let range = NSRange(location: start, length: i - start)
                    if isCue(range) {
                        if script.words.count > firstWord {
                            script.sentences.append(firstWord..<script.words.count)
                            firstWord = script.words.count
                        }
                        continue
                    }
                    let norms = TextNormalizer.tokens(ns.substring(with: range))
                    let wordIndex = script.words.count
                    script.words.append(ScriptWord(range: range, sentence: script.sentences.count,
                                                   firstToken: script.tokens.count, tokenCount: norms.count))
                    for norm in norms { script.tokens.append(ScriptToken(norm: norm, word: wordIndex)) }
                }
                if script.words.count > firstWord {
                    script.sentences.append(firstWord..<script.words.count)
                }
            }
        }

        // Anchor: the first token whose word starts at or after the end of the cue.
        for index in script.cues.indices {
            let end = NSMaxRange(script.cues[index].range)
            var low = 0, high = script.tokens.count
            while low < high {
                let middle = (low + high) / 2
                if script.words[script.tokens[middle].word].range.location >= end { high = middle } else { low = middle + 1 }
            }
            script.cues[index].anchor = low
        }
        return script
    }

    // MARK: Helpers

    private static func oneLine(_ s: String) -> String {
        replace(s, #"\s+"#, " ").trimmingCharacters(in: .whitespaces)
    }

    private static func cleanInline(_ s: String) -> String {
        var t = s
        t = replace(t, #"<!--.*?-->"#, "")
        t = replace(t, #"<br\s*/?>"#, " ")
        t = replace(t, #"!\[[^\]]*\]\([^)]*\)"#, "")                  // images
        t = replace(t, #"\[([^\]]+)\]\([^)]*\)"#, "$1")               // links keep their text
        t = replace(t, #"\*\*|__|\*|`|~~"#, "")                       // emphasis markers
        t = replace(t, #"(?<![A-Za-z0-9])_+|_+(?![A-Za-z0-9])"#, "")  // _italic_ but not snake_case
        return oneLine(t)
    }

    private static func cells(_ line: String) -> [String] {
        var t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|"), !t.hasSuffix("\\|") { t.removeLast() }
        return t.replacingOccurrences(of: "\\|", with: "\u{1}")
            .components(separatedBy: "|")
            .map { $0.replacingOccurrences(of: "\u{1}", with: "|").trimmingCharacters(in: .whitespaces) }
    }

    private static func isSeparatorRow(_ line: String) -> Bool {
        let parts = cells(line)
        return line.contains("-") && !parts.isEmpty && parts.allSatisfy { matches($0, #"^:?-{2,}:?$"#) }
    }

    private static func replace(_ s: String, _ pattern: String, _ template: String) -> String {
        s.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
    }

    private static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) != nil
    }
}
