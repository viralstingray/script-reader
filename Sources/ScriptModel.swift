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
enum ScriptParser {
    private enum Block {
        case heading(String)
        case cue(String)
        case spoken(String)
        case gap
    }

    static func parse(_ raw: String, showCues: Bool = true) -> Script {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var blocks = jsonBlocks(text) ?? tableBlocks(text) ?? plainBlocks(text)
        if !showCues {
            blocks = blocks.compactMap { block -> Block? in
                switch block {
                case .cue: return nil
                case .spoken(let s):
                    let stripped = replace(s, #"\s*\[[^\]\n]*\]"#, "").trimmingCharacters(in: .whitespaces)
                    return stripped.isEmpty ? nil : .spoken(stripped)
                default: return block
                }
            }
        }
        return assemble(blocks)
    }

    // MARK: Sources

    private static func jsonBlocks(_ text: String) -> [Block]? {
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

        func first(_ item: [String: Any], _ keys: [String]) -> String? {
            for key in keys {
                if let value = item[key] as? String {
                    let flat = oneLine(value)
                    if !flat.isEmpty { return flat }
                }
            }
            return nil
        }

        var blocks: [Block] = []
        var sawSpoken = false
        for item in items {
            if let title = first(item, ["title", "beat", "name"]) { blocks.append(.heading(title)) }
            if let cue = first(item, ["action", "on_screen", "onScreen", "visual", "screen"]) { blocks.append(.cue(cue)) }
            if let spoken = first(item, ["text", "narration", "voiceover", "vo", "line", "say"]) {
                blocks.append(.spoken(spoken))
                sawSpoken = true
            }
            blocks.append(.gap)
        }
        return sawSpoken ? blocks : nil
    }

    private static func tableBlocks(_ text: String) -> [Block]? {
        let lines = text.components(separatedBy: "\n")
        func column(_ header: [String], containing names: [String], exactly exact: [String] = []) -> Int? {
            header.firstIndex { cell in exact.contains(cell) || names.contains { cell.contains($0) } }
        }
        for (i, line) in lines.enumerated() where line.contains("|") && i + 1 < lines.count {
            guard isSeparatorRow(lines[i + 1]) else { continue }
            let header = cells(line).map { $0.lowercased() }
            guard let spokenColumn = column(header, containing: ["narration", "voiceover", "voice-over", "voice over", "script", "spoken"],
                                            exactly: ["vo", "say", "line", "lines", "copy"]) else { continue }
            let cueColumn = column(header, containing: ["on screen", "on-screen", "screen", "action", "visual", "shot"])
            let beatColumn = column(header, containing: ["beat", "scene", "section", "segment"])

            var blocks: [Block] = []
            var sawSpoken = false
            var j = i + 2
            while j < lines.count, lines[j].contains("|") {
                let row = cells(lines[j])
                func cell(_ index: Int?) -> String? {
                    guard let index, index < row.count else { return nil }
                    let value = cleanInline(row[index])
                    return value.isEmpty ? nil : value
                }
                if let beat = cell(beatColumn) { blocks.append(.heading(beat)) }
                if let cue = cell(cueColumn) { blocks.append(.cue(cue)) }
                if let spoken = cell(spokenColumn) {
                    blocks.append(.spoken(spoken))
                    sawSpoken = true
                }
                blocks.append(.gap)
                j += 1
            }
            if sawSpoken { return blocks }
        }
        return nil
    }

    private static func plainBlocks(_ text: String) -> [Block] {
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
            let cleaned = cleanInline(body)
            if cleaned.isEmpty { continue }
            if cleaned.hasPrefix("["), cleaned.hasSuffix("]"), !cleaned.dropFirst().contains("[") {
                let cue = String(cleaned.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                if !cue.isEmpty { blocks.append(.cue(cue)) }
            } else {
                blocks.append(.spoken(cleaned))
            }
        }
        return blocks
    }

    // MARK: Assembly

    private static func assemble(_ blocks: [Block]) -> Script {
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

        for block in blocks {
            switch block {
            case .gap: pendingGap = display.length > 0
            case .heading(let text): script.headingRanges.append(append(text))
            case .cue(let text): script.cueRanges.append(append("\u{25B8} " + text))
            case .spoken(let text): spokenRanges.append(append(text))
            }
        }

        let ns = display.copy() as! NSString
        script.display = ns as String

        // Inline [cues] inside spoken lines.
        if let regex = try? NSRegularExpression(pattern: #"\[[^\]\n]*\]"#) {
            for range in spokenRanges {
                regex.enumerateMatches(in: script.display, range: range) { match, _, _ in
                    if let match { script.cueRanges.append(match.range) }
                }
            }
        }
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
