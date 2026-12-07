import Foundation

/// A part of the song (intro, a repeated A part, …) on whole bars.
struct SongSection: Codable, Hashable, Identifiable {
    var start: Double
    var end: Double
    /// "Intro", "A", "B", … "Outro". Parts with the same chords share a letter.
    var label: String
    var firstBar: Int        // 1-based
    var bars: Int

    var id: Double { start }
}

/// Bars and sections, derived from the beat grid and the chords. One grid serves every view:
/// the waveform, the chord sheet and the tab all count bars from the same downbeat.
enum SongStructure {
    static let beatsPerBar = 4

    /// Which beat of the grid is beat 1. Chords mostly change on the downbeat, and longer chords
    /// almost always start there; the low end (kick, bass notes) is heavier on beat 1 as well.
    /// Returns the time of a downbeat.
    static func downbeat(chords: [ChordSegment], bpm: Double, beatOffset: Double, lowFlux: [Float] = [],
                         lowFrameRate: Double = 0) -> Double {
        guard bpm > 0 else { return beatOffset }
        let beat = 60 / bpm
        var score = [Double](repeating: 0, count: beatsPerBar)
        for c in chords where c.isChord {
            let k = Int(((c.start - beatOffset) / beat).rounded())
            guard abs(c.start - (beatOffset + Double(k) * beat)) < beat * 0.3 else { continue }
            let p = ((k % beatsPerBar) + beatsPerBar) % beatsPerBar
            score[p] += 1 + min(c.duration / beat, 8) / 4
        }
        let chordTotal = score.reduce(0, +)
        if chordTotal > 0 { score = score.map { $0 / chordTotal } }
        // Low-band accents on each phase, as a tie-breaker (two-beat chord changes).
        if !lowFlux.isEmpty, lowFrameRate > 0 {
            var acc = [Double](repeating: 0, count: beatsPerBar)
            var k = Int((-beatOffset / beat).rounded(.up))
            while true {
                let t = beatOffset + Double(k) * beat
                let f = Int(t * lowFrameRate)
                if f >= lowFlux.count { break }
                if f >= 1 {
                    let v = lowFlux[max(0, f - 1)...min(lowFlux.count - 1, f + 1)].max() ?? 0
                    acc[((k % beatsPerBar) + beatsPerBar) % beatsPerBar] += Double(v)
                }
                k += 1
            }
            let total = acc.reduce(0, +)
            if total > 0 { for p in 0..<beatsPerBar { score[p] += 0.5 * acc[p] / total } }
        }
        let best = score.indices.max { score[$0] < score[$1] } ?? 0
        let bar = beat * Double(beatsPerBar)
        let t = beatOffset + Double(best) * beat
        return t - (t / bar).rounded(.down) * bar       // earliest downbeat ≥ 0
    }

    /// Sections named by a chord chart, moved onto the nearest bar lines.
    static func sections(fromChart parts: [(start: Double, end: Double, name: String)], bpm: Double,
                         downbeat: Double, duration: Double) -> [SongSection] {
        guard bpm > 0 else { return [] }
        let bar = 60 / bpm * Double(beatsPerBar)
        func barIndex(_ t: Double) -> Int { Int(((t - downbeat) / bar).rounded()) }
        var out: [SongSection] = []
        let lastIndex = parts.lastIndex { !$0.name.isEmpty && $0.name != "Start" }
        for (i, p) in parts.enumerated() where !p.name.isEmpty && p.name != "Start" {
            // The final chord rings on: a part only gets the bars it fills.
            let pEnd = min(p.end, duration)
            let endBar = i == lastIndex ? Int(((pEnd - downbeat) / bar + 0.2).rounded(.down)) : barIndex(pEnd)
            let b0 = barIndex(p.start), b1 = max(b0 + 1, endBar)
            let start = max(0, downbeat + Double(b0) * bar), end = min(duration, downbeat + Double(b1) * bar)
            guard end > start else { continue }
            if let last = out.last, last.label == p.name, abs(last.end - start) < 0.01 {
                out[out.count - 1].end = end; out[out.count - 1].bars += b1 - b0
            } else {
                out.append(SongSection(start: start, end: end, label: p.name, firstBar: b0 + 1, bars: b1 - b0))
            }
        }
        return out
    }

    /// Start times of the 4-bar phrases between the first and the last chord.
    static func phraseStarts(chords: [ChordSegment], bpm: Double, downbeat: Double) -> [Double] {
        guard bpm > 0, let first = chords.first(where: \.isChord)?.start,
              let last = chords.last(where: \.isChord)?.end else { return [] }
        let phrase = 60 / bpm * Double(beatsPerBar) * 4
        var t = downbeat + ((first - downbeat) / (phrase / 4)).rounded() * (phrase / 4)   // bar line nearest the first chord
        var out: [Double] = []
        while t < last - phrase / 4 { out.append(max(t, first)); t += phrase }
        return out
    }

    /// Splits the song into parts on 4-bar phrases: phrases with (nearly) the same chords get
    /// the same letter, neighbouring phrases with one letter are joined. A part that is played
    /// once at the start or end becomes Intro / Outro.
    static func sections(chords: [ChordSegment], bpm: Double, downbeat: Double, duration: Double) -> [SongSection] {
        guard bpm > 0, duration > 0, chords.contains(where: \.isChord) else { return [] }
        let beat = 60 / bpm, barDur = beat * Double(beatsPerBar)
        let phraseBars = 4
        let phraseDur = barDur * Double(phraseBars)
        // The bar grid starts at the last downbeat before the first chord.
        let firstChord = chords.first(where: \.isChord)!.start
        let lastChord = chords.last(where: \.isChord)!.end
        let gridStart = downbeat + ((firstChord - downbeat) / barDur).rounded() * barDur   // bar line nearest the first chord
        // A last phrase with less than two bars of music (a held final chord, the fade-out)
        // belongs to the part before it.
        let songEnd = min(lastChord, duration)
        var phraseCount = Int(((songEnd - gridStart) / phraseDur).rounded(.down))
        if songEnd - (gridStart + Double(phraseCount) * phraseDur) >= 2 * barDur || phraseCount == 0 { phraseCount += 1 }
        guard phraseCount > 0 else { return [] }

        func chordKey(at t: Double) -> Int {
            guard let c = chords.last(where: { $0.start <= t + 0.001 }), c.end > t, c.isChord else { return -1 }
            return c.root * 16 + c.quality.hashValueStable
        }
        let beatsPerPhrase = phraseBars * beatsPerBar
        var signatures: [[Int]] = []
        for p in 0..<phraseCount {
            let s = gridStart + Double(p) * phraseDur
            signatures.append((0..<beatsPerPhrase).map { chordKey(at: s + (Double($0) + 0.5) * beat) })
        }
        func similarity(_ a: [Int], _ b: [Int]) -> Double {
            // Same chord counts fully, same root with another quality (a misread Am7) mostly.
            var same = 0.0, counted = 0
            for i in 0..<min(a.count, b.count) where a[i] >= 0 || b[i] >= 0 {
                counted += 1
                if a[i] == b[i] { same += 1 } else if a[i] >= 0, b[i] >= 0, a[i] / 16 == b[i] / 16 { same += 0.75 }
            }
            return counted == 0 ? 1 : same / Double(counted)
        }
        // Letters by first appearance.
        var reps: [[Int]] = []
        var letters: [Int] = []
        for sig in signatures {
            if let i = reps.indices.first(where: { similarity(reps[$0], sig) >= 0.7 }) {
                letters.append(i)
            } else {
                reps.append(sig); letters.append(reps.count - 1)
            }
        }
        // Join neighbours with the same letter.
        var runs: [(letter: Int, first: Int, count: Int)] = []
        for (i, l) in letters.enumerated() {
            if let last = runs.last, last.letter == l { runs[runs.count - 1].count += 1 } else { runs.append((l, i, 1)) }
        }
        let occurrences = Dictionary(grouping: runs, by: \.letter).mapValues(\.count)
        // Rename letters in order of appearance, without the intro/outro.
        var names: [Int: String] = [:]
        var next = 0
        func label(_ r: (letter: Int, first: Int, count: Int), index: Int) -> String {
            let once = occurrences[r.letter] == 1 && r.count <= 2 && runs.count > 2
            if once && index == 0 { return "Intro" }
            if once && index == runs.count - 1 { return "Outro" }
            if let n = names[r.letter] { return n }
            let n = String(UnicodeScalar(UInt8(65 + min(next, 25))))
            next += 1
            names[r.letter] = n
            return n
        }
        var out: [SongSection] = []
        for (i, r) in runs.enumerated() {
            let start = max(0, gridStart + Double(r.first) * phraseDur)
            var end = min(duration, gridStart + Double(r.first + r.count) * phraseDur)
            if i == runs.count - 1 { end = max(end, songEnd) }
            guard end > start else { continue }
            let firstBar = Int(((gridStart + Double(r.first) * phraseDur - downbeat) / barDur).rounded()) + 1
            out.append(SongSection(start: start, end: end, label: label(r, index: i),
                                   firstBar: firstBar, bars: r.count * phraseBars))
        }
        return out
    }
}

private extension ChordQuality {
    /// Stable small number per quality (Swift's hashValue changes between launches).
    var hashValueStable: Int { (ChordQuality.allCases.firstIndex(of: self) ?? 0) }
}
