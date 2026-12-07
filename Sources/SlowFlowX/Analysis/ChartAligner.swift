import Foundation

/// Aligns a pasted chord chart to the audio. The chart fixes which chords come in which order;
/// a left-to-right hidden Markov model over the chart positions finds when each one is played,
/// beat by beat. Charts are rarely complete ("Verse 2" without chords, a riff written once
/// with "x4"), so the path may also jump back to the start of any section.
/// Every transposition is tried: charts for capo or E♭ tuning are written as shapes.
enum ChartAligner {
    struct Result {
        var segments: [ChordSegment]
        var shift: Int                                  // semitones from written to sounding
        var sections: [(start: Double, end: Double, name: String)]
    }

    static func align(chart: ChordChart, unitScores: [Float], unitStart: [Double], unitEnergy: [Float],
                      templateCount tCount: Int, duration: Double, downbeat: Double? = nil, beat: Double = 0) -> Result? {
        let N = chart.chords.count, T = unitStart.count
        guard N > 0, T > 1 else { return nil }
        let beta: Float = 18
        let logStay = log(Float(0.8)), logAdvance = log(Float(0.19))
        let logSkip = log(Float(0.004)), logJump = log(Float(0.006))
        let starts = Set(chart.sections.filter { $0.chordCount > 0 }.map(\.firstChord)).union([0])
        let sectionStarts = Set(chart.sections.filter { $0.chordCount > 0 }.map(\.firstChord))

        // Parts start on a bar line, and nearly always on a 4-bar phrase: entering a section
        // elsewhere costs extra. This decides boundaries such as a verse ending on F and a
        // chorus starting on F.
        var entryCost = [Float](repeating: 0, count: T)
        if let d = downbeat, beat > 0 {
            let median = unitEnergy.sorted()[unitEnergy.count / 2]
            let firstLoud = unitEnergy.firstIndex { median > 0 && $0 / median >= 0.12 } ?? 0
            let barOf = { (t: Int) -> Int in Int(((unitStart[t] - d) / beat).rounded()) }
            let firstBar = Int((Double(barOf(firstLoud)) / 4).rounded())   // nearest bar line
            for t in 0..<T {
                let b = barOf(t)
                if ((b % 4) + 4) % 4 != 0 { entryCost[t] = 6 }            // not beat 1
                else if (((b / 4 - firstBar) % 4) + 4) % 4 != 0 { entryCost[t] = 3 }   // not a phrase start
            }
        }

        func templateIndex(_ c: ChordChart.Chord, shift: Int) -> Int {
            let q = ChordQuality.detectable.firstIndex(of: c.quality) ?? 0
            return q * 12 + (c.root + shift) % 12
        }

        var best: (score: Float, shift: Int, path: [Int])?
        for shift in 0..<12 {
            let tIdx = chart.chords.map { templateIndex($0, shift: shift) }
            var delta = [Float](repeating: -.greatestFiniteMagnitude, count: N)
            var next = delta
            var psi = [Int32](repeating: -1, count: T * N)
            for j in starts { delta[j] = beta * unitScores[tIdx[j]] }
            for t in 1..<T {
                var maxV = -Float.greatestFiniteMagnitude, maxI = 0
                for j in 0..<N where delta[j] > maxV { maxV = delta[j]; maxI = j }
                for j in 0..<N {
                    var v = delta[j] + logStay, from = j
                    let entry: Float = sectionStarts.contains(j) ? entryCost[t] : 0
                    if j >= 1, delta[j - 1] + logAdvance - entry > v { v = delta[j - 1] + logAdvance - entry; from = j - 1 }
                    if j >= 2, delta[j - 2] + logSkip - entry > v { v = delta[j - 2] + logSkip - entry; from = j - 2 }
                    if starts.contains(j), maxV + logJump - entry > v { v = maxV + logJump - entry; from = maxI }
                    next[j] = v + beta * unitScores[t * tCount + tIdx[j]]
                    psi[t * N + j] = Int32(from)
                }
                // keep the numbers small
                let m = next.max() ?? 0
                for j in 0..<N { delta[j] = next[j] - m }
            }
            var end = 0
            for j in 1..<N where delta[j] > delta[end] { end = j }
            // Rescore the path on absolute emissions so shifts compare fairly.
            var path = [Int](repeating: 0, count: T)
            path[T - 1] = end
            for t in stride(from: T - 1, to: 0, by: -1) { path[t - 1] = Int(psi[t * N + path[t]]) }
            var score: Float = 0
            for t in 0..<T { score += unitScores[t * tCount + tIdx[path[t]]] }
            // Capo / tuning from the chart header, or no shift, win a tie.
            if shift == chart.expectedShift { score += 0.5 } else if shift == 0 { score += 0.25 }
            if best == nil || score > best!.score { best = (score, shift, path) }
        }
        guard let b = best else { return nil }

        // Runs of chart positions → chord segments; quiet beats are "no chord".
        let medianEnergy = unitEnergy.sorted()[unitEnergy.count / 2]
        var segments: [ChordSegment] = []
        for t in 0..<T {
            let c = chart.chords[b.path[t]]
            let quiet = medianEnergy > 0 && unitEnergy[t] / medianEnergy < 0.12
            let root = quiet ? -1 : (c.root + b.shift) % 12
            let quality: ChordQuality = quiet ? .none : c.quality
            let suffix: String? = quiet ? nil : c.suffix
            let bass: Int? = quiet ? nil : c.bass.map { ($0 + b.shift) % 12 }
            let start = max(0, unitStart[t])
            let end = t + 1 < T ? unitStart[t + 1] : duration
            if var last = segments.last, last.root == root, last.quality == quality, last.suffix == suffix, last.bass == bass {
                last.end = end
                segments[segments.count - 1] = last
            } else {
                var seg = ChordSegment(start: start, end: end, root: root, quality: quality, confidence: 1)
                seg.suffix = suffix
                seg.bass = bass
                segments.append(seg)
            }
        }
        // Chart sections as they are played.
        var sections: [(start: Double, end: Double, name: String)] = []
        for t in 0..<T {
            let sec = chart.chords[b.path[t]].section
            let name = chart.sections.indices.contains(sec) ? chart.sections[sec].name : ""
            let start = max(0, unitStart[t]), end = t + 1 < T ? unitStart[t + 1] : duration
            if let last = sections.last, last.name == name {
                sections[sections.count - 1].end = end
            } else {
                sections.append((start, end, name))
            }
        }
        return Result(segments: segments, shift: b.shift, sections: sections)
    }
}
