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
