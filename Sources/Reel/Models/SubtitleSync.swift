import Foundation
import NaturalLanguage

// Subtitles ▸ Sync Subtitles to Sound…: lines a subtitle track up with what is said. This file is the pure part (no audio, no windows): what to
// listen to, how recognized words are matched to cue text, and how a shift and a rate are fitted. The listening is in SubtitleSyncRunner.swift.
//
// One convention throughout: a cue stated at `c` seconds belongs at `rate * c + offset` seconds on the video's clock.

/// One subtitle cue as the matching sees it.
struct SyncCue: Equatable, Sendable {
    var start: Double
    var end: Double
    var text: String
}

/// A stretch of the sound that was listened to: where it sits on the video's clock and the words recognized in it.
struct SyncWindow: Equatable, Sendable {
    var start: Double
    var end: Double
    var words: [TimedWord]
}

enum SyncMethod: String, Equatable, Sendable {
    case words
    case speechActivity

    /// For messages and the report.
    var plainName: String { self == .words ? "matching the spoken words" : "matching when speech starts and stops" }
}

/// What the fit found and whether it is believable enough to use.
struct SubtitleSyncResult: Equatable, Sendable {
    enum Confidence: String, Equatable, Sendable { case high, medium, low }

    enum Refusal: String, Equatable, Sendable {
        /// Too few words lined up to be sure.
        case tooFewMatches
        /// Words were recognized, but they are not the words of these subtitles.
        case differentText
        /// Parts of the file match at different offsets and none of them explains most of it.
        case differentCut
        /// Nothing was recognized as speech.
        case noSpeech
        /// The timing pattern of these subtitles does not follow the speech.
        case noTimingMatch
        /// The fix is bigger than the range that is searched (ten minutes).
        case tooLarge
    }

    enum Verdict: Equatable, Sendable {
        case apply
        case alreadyInSync
        case refused(Refusal)
    }

    var method: SyncMethod
    /// Seconds to add after the rate is applied: video time = rate * cue time + offset.
    var offset: Double
    var rate: Double
    /// "25/23.976" when the rate was set to a frame-rate ratio.
    var snappedRatio: String?
    /// Places where a recognized word or phrase was found in the subtitles (distinct places, not candidates).
    var anchors: Int
    /// How many of them agree with the fit.
    var inliers: Int
    var windowsHeard: Int
    var windowsAgreeing: Int
    /// The median distance of the agreeing places from the fitted line, in seconds.
    var medianResidual: Double
    /// Part of the file fits at another offset (a different cut).
    var piecewise: Bool
    var confidence: Confidence
    var verdict: Verdict
    /// For the speech-activity method: the share of the subtitles' time that falls on speech (Jaccard), 0...1.
    var overlap: Double?
    /// The 90th percentile of the same distances.
    var residualP90 = 0.0

    var isApplicable: Bool { verdict == .apply }

    /// The subtitle delay this result stands for (rounded to the delay's own step so the menu shows it).
    var delay: Double { ((offset / 0.1).rounded() * 0.1 * 1000).rounded() / 1000 }

    /// "was 2.4 seconds late", "was 1.2 seconds early", "ran 4% fast", "ran 4% slow".
    var shiftWords: String? {
        guard abs(offset) >= 0.05 else { return nil }
        let amount = String(format: "%.1f", abs(offset))
        return "\(amount == "1.0" ? "1 second" : amount + " seconds") \(offset < 0 ? "late" : "early")"
    }

    var rateWords: String? {
        let off = abs(rate - 1)
        guard off >= 0.0005 else { return nil }
        let percent = off * 100
        let text = percent >= 0.95 ? String(format: "%.0f%%", percent.rounded()) : String(format: "%.1f%%", percent)
        // A rate above 1 puts every cue earlier than the speech by more as the film goes on: the subtitles run ahead.
        return "ran \(text) \(rate > 1 ? "fast" : "slow")"
    }

    /// The finding in a sentence ("Subtitles were 2.4 seconds late and ran 4% fast.").
    var summary: String {
        switch verdict {
        case .alreadyInSync:
            return "These subtitles already match the sound."
        case .apply:
            let parts = [shiftWords.map { "were " + $0 }, rateWords].compactMap { $0 }
            guard !parts.isEmpty else { return "These subtitles already match the sound." }
            return "Subtitles " + parts.joined(separator: " and ") + "."
        case .refused(let why):
            switch why {
            case .tooFewMatches: return "Reel could not match these subtitles to the sound: only \(inliers) words lined up, too few to be sure."
            case .differentText: return "These subtitles do not seem to be the words spoken in this video."
            case .differentCut: return "These subtitles fit only part of this video, as if it were another cut."
            case .noSpeech: return "Reel heard no speech in the parts it listened to."
            case .noTimingMatch: return "Reel could not match when these subtitles appear to when people speak."
            case .tooLarge: return "These subtitles are off by more than 10 minutes, further than Reel looks."
            }
        }
    }
}

enum SubtitleSync {
    // MARK: Tunables

    /// Words of the recognizer and of the cues must agree within this many seconds to count for a line (cue words are placed by their share of the
    /// cue's text, which is only so exact).
    static let firstTolerance = 1.2
    static let finalTolerance = 0.8
    /// The least number of agreeing places, the share of all places they must be, and the largest typical distance.
    static let minimumInliers = 6
    static let minimumInlierShare = 0.5
    static let maximumResidual = 0.6
    /// How far off the subtitles may be and still be found: ten minutes either way. The correction carries the shift in the cue times, so it is not
    /// bound by the subtitle delay's own range (a minute), which stays free for the viewer's nudges on top.
    static let searchLimit = 600.0
    /// What counts as "more than ten minutes": the search stops at the limit and its last refinement is half a second wide, so a shift of exactly
    /// ten minutes can come out a few hundredths over.
    static let refusalLimit = searchLimit + 1
    /// A fit this close to no change is reported as "already in sync".
    static let inSyncOffset = 0.15
    static let inSyncRate = 0.0005

    /// Frame-rate ratios subtitles are commonly off by: PAL/film speedups, NTSC pulldown and their inverses.
    static let ratios: [(rate: Double, name: String)] = [
        (25.0 / 23.976, "25/23.976"), (23.976 / 25.0, "23.976/25"), (25.0 / 24.0, "25/24"), (24.0 / 25.0, "24/25"),
        (24.0 / 23.976, "24/23.976"), (23.976 / 24.0, "23.976/24"), (30.0 / 29.97, "30/29.97"), (29.97 / 30.0, "29.97/30"),
        (30.0 / 25.0, "30/25"), (25.0 / 30.0, "25/30"), (30.0 / 23.976, "30/23.976"), (23.976 / 30.0, "23.976/30"),
    ]

    /// The on-device recognizer reports a word starting this long before it is heard: measured with the system voice on a six-minute file, the first
    /// word of 64 sentences began 0.12 to 0.15 s early, the same at every position in the file (the same engine makes Generate Subtitles' times). Word
    /// times are moved by it before anything is compared.
    static let recognizerLead = 0.12

    /// The windows with the recognizer's habit taken out.
    static func leadCorrected(_ windows: [SyncWindow]) -> [SyncWindow] {
        windows.map { w in SyncWindow(start: w.start, end: w.end, words: w.words.map { TimedWord(text: $0.text, start: $0.start + recognizerLead, end: $0.end + recognizerLead) }) }
    }

    // MARK: Text

    /// The comparable words of some text: case, accents, width and punctuation gone; numbers and letters kept.
    static func tokens(_ text: String) -> [String] {
        let folded = Transcript.fold(text)
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = folded
        var out: [String] = []
        tokenizer.enumerateTokens(in: folded.startIndex..<folded.endIndex) { range, _ in
            let token = folded[range].filter { $0.isLetter || $0.isNumber || $0 == "'" || $0 == "\u{2019}" }
                .replacingOccurrences(of: "\u{2019}", with: "'")
            if !token.isEmpty { out.append(token) }
            return true
        }
        return out
    }

    /// One word with the time it is placed at.
    struct TimedToken: Equatable, Sendable {
        var token: String
        var time: Double
        var window: Int
        /// The first word of its cue: its time is the cue's own start, with no guess about how the cue's words are spread.
        var isCueStart = false
    }

    /// The words of every cue, each placed inside its cue by its share of the cue's letters.
    static func cueTokens(_ cues: [SyncCue]) -> [TimedToken] {
        var out: [TimedToken] = []
        for cue in cues.sorted(by: { $0.start < $1.start }) {
            let words = tokens(Transcript.plain(cue.text))
            guard !words.isEmpty else { continue }
            let total = Double(words.reduce(0) { $0 + $1.count })
            let length = max(0, cue.end.isFinite ? cue.end - cue.start : 0)
            var cumulative = 0.0
            for (i, word) in words.enumerated() {
                out.append(TimedToken(token: word, time: cue.start + (total > 0 ? cumulative / total : 0) * length, window: -1, isCueStart: i == 0))
                cumulative += Double(word.count)
            }
        }
        return out
    }

    /// The recognized words of every window, in order, as comparable tokens (a recognized run of several words is spread over its time).
    static func spokenTokens(_ windows: [SyncWindow]) -> [[TimedToken]] {
        windows.enumerated().map { index, window in
            var out: [TimedToken] = []
            for word in window.words.sorted(by: { $0.start < $1.start }) {
                let pieces = tokens(word.text)
                guard !pieces.isEmpty else { continue }
                let span = max(0, word.end - word.start)
                for (i, piece) in pieces.enumerated() {
                    out.append(TimedToken(token: piece, time: word.start + span * Double(i) / Double(pieces.count), window: index))
                }
            }
            return out
        }
    }

    // MARK: Anchors

    /// A place where something said was found in the subtitles: the video time it was said at, and where the subtitles place it.
    struct Anchor: Equatable, Sendable {
        var spoken: Double
        var cue: Double
        /// What kind of match found it: 3 words in a row, 2, or one distinctive word.
        var strength: Int
        /// The spoken word it came from (anchors of one spoken word are alternatives to each other).
        var source: Int
        var window: Int
        /// The place in the subtitles is the first word of a cue.
        var cueStart = false
    }

    static func anchors(cueWords: [TimedToken], spoken: [[TimedToken]]) -> [Anchor] {
        func key(_ words: [TimedToken], _ i: Int, _ n: Int) -> String { words[i..<(i + n)].map(\.token).joined(separator: " ") }
        var uni: [String: [Int]] = [:], bi: [String: [Int]] = [:], tri: [String: [Int]] = [:]
        for i in cueWords.indices {
            uni[cueWords[i].token, default: []].append(i)
            if i + 1 < cueWords.count { bi[key(cueWords, i, 2), default: []].append(i) }
            if i + 2 < cueWords.count { tri[key(cueWords, i, 3), default: []].append(i) }
        }
        var out: [Anchor] = []
        var source = 0
        for (w, words) in spoken.enumerated() {
            var inWindow: [String: Int] = [:]
            for word in words { inWindow[word.token, default: 0] += 1 }
            for i in words.indices {
                source += 1
                var found: [Int] = []
                var strength = 0
                if i + 2 < words.count, let hits = tri[key(words, i, 3)], hits.count <= 4 { found = hits; strength = 3 }
                if found.isEmpty, i + 1 < words.count, let hits = bi[key(words, i, 2)], hits.count <= 3 { found = hits; strength = 2 }
                if found.isEmpty, words[i].token.count >= 6, inWindow[words[i].token] == 1, let hits = uni[words[i].token], hits.count == 1 { found = hits; strength = 1 }
                for hit in found {
                    out.append(Anchor(spoken: words[i].time, cue: cueWords[hit].time, strength: strength, source: source, window: w, cueStart: cueWords[hit].isCueStart))
                }
            }
        }
        return out
    }

    // MARK: Fitting

    struct Fit: Equatable, Sendable {
        var offset: Double
        var rate: Double
        /// Distinct spoken words with an anchor within the tolerance of the line.
        var inlierSources: Set<Int>
        var anchors: [Anchor]
        var medianResidual: Double
    }

    private static func residual(_ a: Anchor, offset: Double, rate: Double) -> Double { a.spoken - (rate * a.cue + offset) }

    /// The anchors within `tolerance` of the line, one per spoken word (the nearest of its alternatives).
    private static func inliers(_ anchors: [Anchor], offset: Double, rate: Double, tolerance: Double) -> [Anchor] {
        var best: [Int: (Double, Anchor)] = [:]
        for a in anchors {
            let r = abs(residual(a, offset: offset, rate: rate))
            guard r <= tolerance else { continue }
            if let old = best[a.source], old.0 <= r { continue }
            best[a.source] = (r, a)
        }
        return best.values.map(\.1).sorted { $0.cue < $1.cue }
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    /// Least squares on the anchors, a line through (cue, spoken). With `rate` fixed only the offset is found (the median, which shrugs off strays).
    private static func refine(_ points: [Anchor], rate fixed: Double?) -> (offset: Double, rate: Double) {
        guard !points.isEmpty else { return (0, fixed ?? 1) }
        if let fixed { return (median(points.map { $0.spoken - fixed * $0.cue }), fixed) }
        let n = Double(points.count)
        let mx = points.reduce(0) { $0 + $1.cue } / n, my = points.reduce(0) { $0 + $1.spoken } / n
        var sxx = 0.0, sxy = 0.0
        for p in points { sxx += (p.cue - mx) * (p.cue - mx); sxy += (p.cue - mx) * (p.spoken - my) }
        guard sxx > 1 else { return (median(points.map { $0.spoken - $0.cue }), 1) }
        let rate = sxy / sxx
        return (my - rate * mx, rate)
    }

    /// Snaps a fitted rate to the nearest frame-rate ratio (or to exactly 1) when it is very close to it.
    static func snapped(_ rate: Double) -> (rate: Double, name: String?) {
        if abs(rate - 1) < inSyncRate { return (1, nil) }
        // The nearest ratio, when within 0.07 % of it (24/25 and 23.976/25 differ by 0.1 %).
        if let near = ratios.min(by: { abs(rate / $0.rate - 1) < abs(rate / $1.rate - 1) }), abs(rate / near.rate - 1) < 0.0007 { return (near.rate, near.name) }
        return (rate, nil)
    }

    /// The best line through the anchors. Every anchor gives an offset (rate 1) and every far-apart pair gives an offset and a rate; the line with the most
    /// agreeing spoken words wins, ties going to the smaller total distance. Deterministic.
    static func fit(_ allAnchors: [Anchor], allowRate: Bool) -> Fit? {
        guard !allAnchors.isEmpty else { return nil }
        // At most about 300 anchors take part in the search (evenly spread through the file).
        var sample = allAnchors.sorted { $0.cue < $1.cue }
        if sample.count > 300 { sample = stride(from: 0.0, to: Double(sample.count), by: Double(sample.count) / 300).map { sample[Int($0)] } }

        func score(_ offset: Double, _ rate: Double) -> (count: Int, sum: Double) {
            var best: [Int: Double] = [:]
            for a in sample {
                let r = abs(residual(a, offset: offset, rate: rate))
                if r <= firstTolerance, best[a.source].map({ r < $0 }) ?? true { best[a.source] = r }
            }
            return (best.count, best.values.reduce(0, +))
        }

        var bestLine: (offset: Double, rate: Double, count: Int, sum: Double)?
        func consider(_ offset: Double, _ rate: Double) {
            let s = score(offset, rate)
            if let b = bestLine, (s.count, -s.sum) <= (b.count, -b.sum) { return }
            bestLine = (offset, rate, s.count, s.sum)
        }
        for a in sample { consider(a.spoken - a.cue, 1) }
        if allowRate {
            let spread = sample.last!.cue - sample.first!.cue
            if spread >= 30 {
                // Pairs: at least 20 s apart, a rate between 0.9 and 1.1. (Subsampled to keep the search short.)
                let pool = sample.count > 120 ? stride(from: 0.0, to: Double(sample.count), by: Double(sample.count) / 120).map { sample[Int($0)] } : sample
                for i in pool.indices {
                    for j in pool.indices where pool[j].cue - pool[i].cue >= 20 {
                        let rate = (pool[j].spoken - pool[i].spoken) / (pool[j].cue - pool[i].cue)
                        guard rate > 0.9, rate < 1.1 else { continue }
                        consider(pool[i].spoken - rate * pool[i].cue, rate)
                    }
                }
                // The frame-rate ratios, each with the best offset for it.
                for ratio in ratios { for a in sample { consider(a.spoken - ratio.rate * a.cue, ratio.rate) } }
            }
        }
        guard var line = bestLine else { return nil }
        // Refine on the agreeing anchors with a narrower tolerance, a few times.
        var offset = line.offset, rate = line.rate
        for pass in 0..<4 {
            let tolerance = pass == 0 ? firstTolerance : finalTolerance
            let points = inliers(allAnchors, offset: offset, rate: rate, tolerance: tolerance)
            guard points.count >= 2 else { break }
            let next = refine(points, rate: (!allowRate || rate == 1) ? 1 : nil)
            if abs(next.rate - 1) > 0.1 { break }
            offset = next.offset; rate = next.rate
        }
        line.offset = offset; line.rate = rate
        let finalPoints = inliers(allAnchors, offset: offset, rate: rate, tolerance: finalTolerance)
        return Fit(offset: offset, rate: rate, inlierSources: Set(finalPoints.map(\.source)), anchors: finalPoints,
                   medianResidual: median(finalPoints.map { abs(residual($0, offset: offset, rate: rate)) }))
    }

    // MARK: Words

    /// Lines the subtitles up by the words said, or says why not.
    static func analyzeWords(cues: [SyncCue], windows rawWindows: [SyncWindow]) -> SubtitleSyncResult {
        let windows = leadCorrected(rawWindows)
        let cueWords = cueTokens(cues)
        let spoken = spokenTokens(windows)
        let spokenCount = spoken.reduce(0) { $0 + $1.count }
        let heard = windows.filter { !$0.words.isEmpty }.count
        func result(_ verdict: SubtitleSyncResult.Verdict, offset: Double = 0, rate: Double = 1, ratio: String? = nil, anchors: Int = 0, inliers: Int = 0,
                    agreeing: Int = 0, residual: Double = 0, piecewise: Bool = false, confidence: SubtitleSyncResult.Confidence = .low) -> SubtitleSyncResult {
            SubtitleSyncResult(method: .words, offset: offset, rate: rate, snappedRatio: ratio, anchors: anchors, inliers: inliers, windowsHeard: heard,
                               windowsAgreeing: agreeing, medianResidual: residual, piecewise: piecewise, confidence: confidence, verdict: verdict, overlap: nil)
        }
        guard spokenCount >= 5, heard > 0 else { return result(.refused(.noSpeech)) }
        guard !cueWords.isEmpty else { return result(.refused(.differentText)) }
        let found = anchors(cueWords: cueWords, spoken: spoken)
        let distinct = Set(found.map(\.source)).count
        guard let first = fit(found, allowRate: false) else { return result(.refused(distinct == 0 ? .differentText : .tooFewMatches), anchors: distinct, inliers: distinct) }
        var best = first
        var rate = 1.0
        var ratio: String?
        if let withRate = fit(found, allowRate: true), abs(withRate.rate - 1) >= 0.0005,
           withRate.inlierSources.count >= first.inlierSources.count + max(4, first.inlierSources.count / 7) {
            let s = snapped(withRate.rate)
            rate = s.rate
            ratio = s.name
            best = withRate
            if s.rate != withRate.rate {
                // Snapped: the offset is found again for exactly that rate.
                let points = inliers(found, offset: withRate.offset, rate: withRate.rate, tolerance: finalTolerance)
                let offset = refine(points, rate: s.rate).offset
                let again = inliers(found, offset: offset, rate: s.rate, tolerance: finalTolerance)
                best = Fit(offset: offset, rate: s.rate, inlierSources: Set(again.map(\.source)), anchors: again,
                           medianResidual: median(again.map { abs(residual($0, offset: offset, rate: s.rate)) }))
            }
        } else {
            rate = 1
        }
        // The line through all agreeing words carries the guess about where words fall inside a cue. A cue is meant to appear when its first word is
        // spoken, so when enough cue-initial words agree, they set the offset and the distance that is reported.
        var startResiduals: [Double]?
        let startAnchors = best.anchors.filter(\.cueStart)
        if startAnchors.count >= 4 {
            best.offset = median(startAnchors.map { $0.spoken - rate * $0.cue })
            startResiduals = startAnchors.map { abs(residual($0, offset: best.offset, rate: rate)) }
            best.medianResidual = median(startResiduals!)
        }
        let total = distinct
        let agree = best.inlierSources.count
        // Which windows agree: more than half of a window's places are on the line.
        var perWindow: [Int: (on: Int, all: Int)] = [:]
        var seen = Set<Int>()
        for a in found where seen.insert(a.source).inserted { perWindow[a.window, default: (0, 0)].all += 1 }
        for a in best.anchors { perWindow[a.window, default: (0, 0)].on += 1 }
        // A stretch of sound that lies before the first subtitle or after the last one (once corrected) has nothing to match: common words
        // there still land on cues elsewhere, and that is not "part of the file fits elsewhere".
        let firstCue = cues.map(\.start).min() ?? 0, lastCue = cues.map(\.end).max() ?? 0
        func uncovered(_ index: Int) -> Bool {
            guard windows.indices.contains(index), rate > 0 else { return false }
            let from = (windows[index].start - best.offset) / rate, to = (windows[index].end - best.offset) / rate
            return to < firstCue || from > lastCue
        }
        let withAnchors = perWindow.filter { $0.value.all >= 2 && !uncovered($0.key) }
        let agreeing = withAnchors.filter { Double($0.value.on) / Double($0.value.all) >= 0.5 }.count
        let share = total > 0 ? Double(agree) / Double(total) : 0
        let piecewise = agreeing < withAnchors.count && agree >= minimumInliers && withAnchors.values.contains { $0.on == 0 && $0.all >= 3 }
        let strongInliers = best.anchors.filter { $0.strength >= 2 }.count
        let spread = (best.anchors.last?.spoken ?? 0) - (best.anchors.first?.spoken ?? 0)
        let windowsOnLine = Set(best.anchors.map(\.window)).count

        func make(_ verdict: SubtitleSyncResult.Verdict, _ confidence: SubtitleSyncResult.Confidence) -> SubtitleSyncResult {
            var out = result(verdict, offset: best.offset, rate: rate, ratio: ratio, anchors: total, inliers: agree, agreeing: agreeing, residual: best.medianResidual, piecewise: piecewise, confidence: confidence)
            let distances = (startResiduals ?? best.anchors.map { abs(residual($0, offset: best.offset, rate: rate)) }).sorted()
            out.residualP90 = distances.isEmpty ? 0 : distances[min(distances.count - 1, Int(Double(distances.count) * 0.9))]
            return out
        }
        guard agree >= minimumInliers, strongInliers >= 3 else {
            // Words were recognized and none of the subtitles' words line up: a different text. A few that do: too few to say.
            return make(.refused(agree < 3 && total < 12 ? .differentText : .tooFewMatches), .low)
        }
        if share < minimumInlierShare { return make(.refused(piecewise || agreeing >= 1 ? .differentCut : .differentText), .low) }
        guard best.medianResidual <= maximumResidual else { return make(.refused(.tooFewMatches), .low) }
        // Spread over more than one place (unless only one stretch was listened to).
        if windows.count > 1, windowsOnLine < 2, spread < 20 { return make(.refused(.tooFewMatches), .low) }
        // A speed that is not one of the frame-rate ratios is what a step in the timestamps (a cut, a splice, a gap) looks like to one straight line,
        // so it is never "high" on the first listening: the runner listens to more stretches, which show a step as places that do not agree.
        let unfamiliarRate = abs(rate - 1) >= inSyncRate && ratio == nil
        let confidence: SubtitleSyncResult.Confidence = agree >= 20 && share >= 0.75 && best.medianResidual <= 0.4 && !piecewise && !unfamiliarRate ? .high : .medium
        if abs(best.offset) > refusalLimit { return make(.refused(.tooLarge), confidence) }
        if abs(best.offset) < inSyncOffset, abs(rate - 1) < inSyncRate { return make(.alreadyInSync, confidence) }
        return make(.apply, confidence)
    }

    // MARK: Speech activity

    /// The stretches of speech in a window: recognized words closer than `gap` seconds run together.
    static func speechSpans(_ words: [TimedWord], gap: Double = 0.6) -> [ClosedRange<Double>] {
        var spans: [ClosedRange<Double>] = []
        for word in words.sorted(by: { $0.start < $1.start }) where word.end.isFinite && word.start.isFinite {
            let end = max(word.end, word.start + 0.05)
            if let last = spans.last, word.start - last.upperBound <= gap { spans[spans.count - 1] = last.lowerBound...max(last.upperBound, end) } else { spans.append(word.start...end) }
        }
        return spans
    }

    /// The share of the subtitles' time inside the windows that is also speech, for one mapping (video time = rate * cue + offset). Cheap enough to
    /// try thousands of mappings.
    struct ActivityIndex {
        struct Window {
            var start: Double
            var end: Double
            var spans: [ClosedRange<Double>]
            /// Speech time before the start of each span, so the speech up to any time is a binary search and a subtraction.
            var before: [Double]
            var total: Double
        }
        var windows: [Window]
        var cues: [(start: Double, end: Double)]
        var speechTotal: Double

        init(windows: [SyncWindow], cues: [SyncCue]) {
            self.windows = windows.map { window in
                // A word can be reported past the end of its stretch: a range is only made once it is known to run forward.
                let spans = SubtitleSync.speechSpans(window.words).compactMap { span -> ClosedRange<Double>? in
                    let from = max(window.start, span.lowerBound), to = min(window.end, span.upperBound)
                    return from <= to ? from...to : nil
                }
                var before: [Double] = []
                var sum = 0.0
                for s in spans { before.append(sum); sum += s.upperBound - s.lowerBound }
                return Window(start: window.start, end: window.end, spans: spans, before: before, total: sum)
            }
            self.cues = cues.filter { $0.end > $0.start && $0.start.isFinite && $0.end.isFinite && !Transcript.plain($0.text).isEmpty }
                .map { ($0.start, $0.end) }.sorted { $0.start < $1.start }
            speechTotal = self.windows.reduce(0) { $0 + $1.total }
        }

        /// Speech time up to `t` in one window.
        private func speech(_ w: Window, upTo t: Double) -> Double {
            var low = 0, high = w.spans.count
            while low < high { let mid = (low + high) / 2; if w.spans[mid].lowerBound < t { low = mid + 1 } else { high = mid } }
            guard low > 0 else { return 0 }
            let i = low - 1
            return w.before[i] + max(0, min(t, w.spans[i].upperBound) - w.spans[i].lowerBound)
        }

        /// (time both on, time the subtitles are on inside the windows).
        func overlap(offset: Double, rate: Double) -> (both: Double, cues: Double) {
            var both = 0.0, on = 0.0
            for w in windows {
                // The cues that can reach this window: cue time (t - offset) / rate.
                let lo = (w.start - offset) / rate, hi = (w.end - offset) / rate
                var low = 0, high = cues.count
                while low < high { let mid = (low + high) / 2; if cues[mid].end < lo { low = mid + 1 } else { high = mid } }
                var i = max(0, low - 8)
                while i < cues.count, cues[i].start <= hi {
                    let a = max(w.start, rate * cues[i].start + offset), b = min(w.end, rate * cues[i].end + offset)
                    if b > a { on += b - a; both += speech(w, upTo: b) - speech(w, upTo: a) }
                    i += 1
                }
            }
            return (both, on)
        }

        func score(offset: Double, rate: Double) -> Double {
            let o = overlap(offset: offset, rate: rate)
            let union = o.cues + speechTotal - o.both
            return union > 0.001 ? o.both / union : 0
        }
    }

    /// Lines the subtitles up by when speech starts and stops, for subtitles in another language than the speech.
    static func analyzeSpeechActivity(cues: [SyncCue], windows rawWindows: [SyncWindow]) -> SubtitleSyncResult {
        let windows = leadCorrected(rawWindows)
        let heard = windows.filter { !$0.words.isEmpty }.count
        func refused(_ why: SubtitleSyncResult.Refusal, score: Double = 0) -> SubtitleSyncResult {
            SubtitleSyncResult(method: .speechActivity, offset: 0, rate: 1, snappedRatio: nil, anchors: 0, inliers: 0, windowsHeard: heard, windowsAgreeing: 0,
                               medianResidual: 0, piecewise: false, confidence: .low, verdict: .refused(why), overlap: score)
        }
        let index = ActivityIndex(windows: windows, cues: cues)
        guard index.speechTotal >= 20, index.cues.count >= 8 else { return refused(.noSpeech) }

        // Offsets by the pooled overlap over all listened stretches, for no rate change and for every frame-rate ratio.
        let limit = searchLimit
        var scores: [Double] = []
        var best = (score: 0.0, offset: 0.0, rate: 1.0)
        var bestByRate: [(rate: Double, offset: Double, score: Double)] = []
        for rate in [1.0] + ratios.map(\.rate) {
            var top = (score: 0.0, offset: 0.0)
            var offset = -limit
            while offset <= limit {
                let s = index.score(offset: offset, rate: rate)
                if rate == 1 { scores.append(s) }
                if s > top.score { top = (s, offset) }
                offset += 0.25
            }
            bestByRate.append((rate, top.offset, top.score))
            if top.score > best.score { best = (top.score, top.offset, rate) }
        }
        // Refine around the best: offset to 0.05 s, rate to 0.0002.
        var refined = best
        for _ in 0..<2 {
            let center = refined
            var rate = center.rate - (center.rate == 1 ? 0.004 : 0.001)
            while rate <= center.rate + (center.rate == 1 ? 0.004 : 0.001) {
                var offset = center.offset - 0.5
                while offset <= center.offset + 0.5 {
                    let s = index.score(offset: offset, rate: rate)
                    if s > refined.score { refined = (s, offset, rate) }
                    offset += 0.05
                }
                rate += center.rate == 1 ? 0.0005 : 0.0001
            }
        }
        // How far above the crowd: against the offsets at no rate change that are not near the best one (within two minutes of it, so the crowd is
        // the same however wide the search was).
        let crowdRange = 120.0
        let far = scores.enumerated().filter { let distance = abs(-limit + Double($0.offset) * 0.25 - refined.offset); return distance > 3 && distance <= crowdRange }.map(\.element)
        let mean = far.isEmpty ? 0 : far.reduce(0, +) / Double(far.count)
        let sd = far.isEmpty ? 1 : sqrt(far.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(far.count))
        let runnerUp = max(far.max() ?? 0, bestByRate.filter { abs($0.rate - refined.rate) > 0.003 }.map(\.score).max() ?? 0)
        let z = (refined.score - mean) / max(sd, 0.01)
        let mapped = snapped(refined.rate)
        let snappedScore = mapped.rate == refined.rate ? refined.score : index.score(offset: refined.offset, rate: mapped.rate)
        let usedRate = (snappedScore >= refined.score * 0.97) ? mapped.rate : refined.rate
        // A cue is meant to appear when its speech starts: the overlap alone cannot tell where inside a stretch of equal overlap that is, so the
        // offset is moved by the typical distance between a cue's start and the speech start nearest to it.
        let starts = windows.flatMap { w in speechSpans(w.words).map(\.lowerBound) }
        func signedDistances() -> [Double] {
            var out: [Double] = []
            for cue in index.cues {
                let t = usedRate * cue.start + refined.offset
                guard windows.contains(where: { t >= $0.start && t <= $0.end }) else { continue }
                if let closest = starts.min(by: { abs($0 - t) < abs($1 - t) }), abs(closest - t) <= 1.0 { out.append(closest - t) }
            }
            return out
        }
        let shift = median(signedDistances())
        if abs(shift) <= 0.5 { refined.offset += shift }
        let residuals = signedDistances().map { abs($0) }
        let confident = refined.score >= 0.55 && z >= 6 && runnerUp <= refined.score * 0.85
        let heardWindows = windows.filter { !$0.words.isEmpty }.count
        var out = SubtitleSyncResult(method: .speechActivity, offset: refined.offset, rate: usedRate, snappedRatio: usedRate == mapped.rate ? mapped.name : nil, anchors: index.cues.count,
                                     inliers: index.cues.count, windowsHeard: heardWindows, windowsAgreeing: heardWindows, medianResidual: median(residuals), piecewise: false,
                                     confidence: confident ? (refined.score >= 0.7 && z >= 10 ? .high : .medium) : .low, verdict: .apply, overlap: refined.score)
        let sorted = residuals.sorted()
        out.residualP90 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))]
        if !confident { out.verdict = .refused(.noTimingMatch); return out }
        if abs(out.offset) > refusalLimit { out.verdict = .refused(.tooLarge); return out }
        if abs(out.offset) < inSyncOffset, abs(out.rate - 1) < inSyncRate { out.verdict = .alreadyInSync }
        return out
    }

    // MARK: Both

    /// The words first; when the subtitles are not in the spoken language (or the words do not settle it), the timing of speech against the timing of cues,
    /// which has a stricter bar.
    static func analyze(cues: [SyncCue], windows: [SyncWindow]) -> SubtitleSyncResult {
        let byWords = analyzeWords(cues: cues, windows: windows)
        if byWords.verdict == .apply || byWords.verdict == .alreadyInSync { return byWords }
        if byWords.verdict == .refused(.noSpeech) { return byWords }
        let byActivity = analyzeSpeechActivity(cues: cues, windows: windows)
        if byActivity.verdict == .apply || byActivity.verdict == .alreadyInSync { return byActivity }
        // Neither found it: the words' own reason is the more telling one when words were matched at all.
        return byWords
    }

    // MARK: Listening plan

    /// The stretches to listen to, as (start, end) on the video's clock. A video of three minutes or less is listened to whole; a longer one in several
    /// stretches spread over it. `round` adds more between the earlier ones.
    static func plan(duration: Double, round: Int = 0) -> [ClosedRange<Double>] {
        guard duration.isFinite, duration > 0 else { return [] }
        if duration <= 180 { return round == 0 ? [0...duration] : [] }
        guard round >= 0, round <= maximumRound else { return [] }
        let length = duration < 900 ? 60.0 : 75.0
        let count = min(5, max(3, Int(duration / 120)))
        // The middle of each stretch as a share of the file: round 0 evenly, rounds 1 and 2 in between and a little to either side.
        let shift = [0.5, 0.15, 0.85][round]
        return (0..<count).map { i in
            let start = min(max(0, duration * (Double(i) + shift) / Double(count) - length / 2), max(0, duration - length))
            return start...min(duration, start + length)
        }
    }

    /// All the stretches of rounds 0...round.
    static func plan(duration: Double, through round: Int) -> [ClosedRange<Double>] {
        (0...max(0, round)).flatMap { plan(duration: duration, round: $0) }
    }

    static let maximumRound = 2

    // MARK: Applying

    /// The cues as they show once `offset` and `rate` are applied (and `delay` on top), for saving a corrected file.
    /// A cue that ends before the video begins is left out (it would sit at zero with no length); one that begins before it starts at zero.
    static func corrected(_ cues: [GeneratedCue], offset: Double, rate: Double) -> [GeneratedCue] {
        cues.compactMap { cue in
            let end = rate * cue.end + offset
            guard end > 0 else { return nil }
            return GeneratedCue(start: max(0, rate * cue.start + offset), end: end, text: cue.text)
        }
    }
}
