import Foundation

// MARK: - Word comparison

enum WordMatch {
    enum Kind { case exact, fuzzy, none }

    /// Words that carry little evidence on their own; they score half.
    static let stopWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "if", "of", "to", "in", "on", "at", "for", "with", "by",
        "from", "as", "is", "are", "was", "were", "be", "been", "it", "its", "this", "that", "these", "those",
        "i", "you", "we", "they", "he", "she", "our", "your", "their", "my", "me", "us", "them", "not", "no",
        "do", "does", "did", "have", "has", "had", "will", "would", "can", "could", "there", "here", "what",
        "which", "who", "when", "where", "how", "why", "all", "just", "about", "into", "up", "out", "then",
        "than", "also", "very", "one", "im", "thats", "youre", "dont", "theres",
    ]

    static func compare(_ a: String, _ b: String) -> Kind {
        if a == b { return .exact }
        let la = a.utf8.count, lb = b.utf8.count
        let short = min(la, lb), long = max(la, lb)
        if short >= 3, long == short + 1, a + "s" == b || b + "s" == a { return .fuzzy }     // plurals
        guard short >= 4 else { return .none }
        let shared = zip(a.utf8, b.utf8).prefix { $0 == $1 }.count
        if shared >= max(4, (long * 6 + 9) / 10) { return .fuzzy }                           // migrate / migration
        let allowed = short >= 7 ? 2 : 1
        if long - short <= allowed, editDistance(Array(a.utf8), Array(b.utf8)) <= allowed { return .fuzzy }
        return .none
    }

    private static func editDistance(_ a: [UInt8], _ b: [UInt8]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}

// MARK: - Tracker

/// Follows a reader through a script.
///
/// Every time the recogniser revises its hypothesis, the last few heard words are
/// locally aligned (Smith-Waterman) against a window of script around the cursor.
/// The cursor moves to wherever the *most recent* words fit best, weighted so that:
///   - reading on normally needs almost no evidence (one matching word),
///   - skipping ahead needs more the further it goes,
///   - jumping back (a re-take of a line) needs a clearly matching phrase,
///   - ad-libs, filler and misheard words simply leave the cursor where it is.
final class Tracker {
    struct Config {
        var tailLength = 10      // heard words considered per update
        var lookBehind = 60      // script tokens searched behind the cursor
        var lookAhead = 90       // ...and ahead of it
        var carryCap = 12        // how much earlier context may "pay for" a gap
        var minBackJump = 3      // smaller backward moves are recogniser jitter, ignored
    }

    var config = Config()
    let tokens: [String]
    private let isStop: [Bool]
    private let pairs: [String]          // pairs[s] = tokens[s-1] + tokens[s]
    private(set) var cursor = 0          // index of the next token the reader should say

    init(tokens: [String]) {
        self.tokens = tokens
        self.isStop = tokens.map { $0.utf8.count <= 1 || WordMatch.stopWords.contains($0) }
        var joined = [String](repeating: "", count: tokens.count)
        if tokens.count > 1 {
            for s in 1..<tokens.count { joined[s] = tokens[s - 1] + tokens[s] }
        }
        self.pairs = joined
    }

    func jump(to newCursor: Int) {
        cursor = min(max(0, newCursor), tokens.count)
    }

    /// Feed the normalised tail of the current hypothesis. Returns true if the cursor moved.
    @discardableResult
    func update(hypothesisTail: [String]) -> Bool {
        let tail = Array(hypothesisTail.suffix(config.tailLength))
        let m = tail.count
        guard m > 0, !tokens.isEmpty else { return false }
        let lo = max(0, cursor - config.lookBehind)
        let hi = min(tokens.count, cursor + config.lookAhead)
        let w = hi - lo
        guard w > 0 else { return false }

        let none = Int.min / 2
        // carry[i][j]: best local alignment of tail[..<i] with window[..<j] ending at (i, j), capped.
        // ended[i][j]: the same, but only if it ends on a real match of tail[i-1] with window[j-1].
        var carry = [[Int]](repeating: [Int](repeating: 0, count: w + 1), count: m + 1)
        var ended = [[Int]](repeating: [Int](repeating: none, count: w + 1), count: m + 1)

        for i in 1...m {
            let heard = tail[i - 1]
            let heardPair = i >= 2 ? tail[i - 2] + heard : ""
            let heardLength = heard.utf8.count
            for j in 1...w {
                let s = lo + j - 1
                var match = none
                switch WordMatch.compare(heard, tokens[s]) {
                case .exact: match = carry[i - 1][j - 1] + (isStop[s] ? 2 : 4)
                case .fuzzy: match = carry[i - 1][j - 1] + (isStop[s] ? 1 : 2)
                case .none: break
                }
                let scriptLength = tokens[s].utf8.count
                // Heard as two words, written as one: "lake base" -> "lakebase".
                if i >= 2, scriptLength >= 5, abs(heardPair.utf8.count - scriptLength) <= 2 {
                    let kind = WordMatch.compare(heardPair, tokens[s])
                    if kind != .none { match = max(match, carry[i - 2][j - 1] + (kind == .exact ? 4 : 2)) }
                }
                // Heard as one word, written as two: "lakebase" -> "lake base".
                if j >= 2, heardLength >= 5, abs(pairs[s].utf8.count - heardLength) <= 2 {
                    let kind = WordMatch.compare(heard, pairs[s])
                    if kind != .none { match = max(match, carry[i - 1][j - 2] + (kind == .exact ? 4 : 2)) }
                }
                ended[i][j] = match
                let substituted = carry[i - 1][j - 1] - 2    // misheard word
                let extraHeard = carry[i - 1][j] - 2         // filler / ad-lib
                let skippedScript = carry[i][j - 1] - 2      // word dropped by reader or recogniser
                carry[i][j] = min(config.carryCap, max(0, match, substituted, extraHeard, skippedScript))
            }
        }

        // A candidate position must be backed by a match within the last three heard words.
        var bestScore = -Double.infinity
        var bestCursor = cursor
        for j in 1...w {
            var score = ended[m][j]
            if m >= 2 { score = max(score, ended[m - 1][j] - 2) }
            if m >= 3 { score = max(score, ended[m - 2][j] - 4) }
            guard score > 0 else { continue }

            let candidate = lo + j
            let distance = candidate - cursor
            var adjusted = Double(score)
            var target = candidate
            if distance > 0 {
                let needed = distance == 1 ? 2 : distance <= 4 ? 4 : distance <= 20 ? 8 : 12
                guard score >= needed else { continue }
                adjusted += distance <= 4 ? 0.01 * Double(5 - distance) : -0.1 * Double(distance - 4)
            } else if distance > -config.minBackJump {
                target = cursor                                  // evidence says: stay put
            } else {
                guard score >= 12 else { continue }
                adjusted -= 3 + 0.05 * Double(-distance)
            }
            if adjusted > bestScore {
                bestScore = adjusted
                bestCursor = target
            }
        }

        guard bestCursor != cursor else { return false }
        cursor = bestCursor
        return true
    }
}
