import Foundation
import Accelerate

enum AnalysisError: LocalizedError {
    case tooShort
    case fftSetup

    var errorDescription: String? {
        switch self {
        case .tooShort: return "The audio is too short to analyse."
        case .fftSetup: return "Could not initialise the FFT."
        }
    }
}

/// Chord recognition pipeline:
///   decode → STFT (Accelerate/vDSP) → chroma folding (Metal) → temporal smoothing
///   → chord-template cosine scoring (Metal) → HMM/Viterbi smoothing → segments.
/// Also estimates the musical key (Krumhansl–Schmuckler) and tempo (onset autocorrelation).
final class ChordAnalyzer {
    let sampleRate: Double = 22_050
    let fftSize = 8192
    let hop = 2048
    let minFreq: Double = 60
    let maxFreq: Double = 2100

    /// - Parameters:
    ///   - harmonyURLs: separated stems that carry the harmony (guitar, piano, other). When given,
    ///     chords are read from them instead of the full mix, so vocals and drums don't blur them.
    ///   - bassURL: the bass stem. The bass note decides the chord root (C♯m vs E share two notes;
    ///     the bass tells them apart). Without it, the low end of the mix is used.
    ///   - beatGrid: tempo and first-beat time to align chords to (e.g. set by the user); estimated if nil.
    func analyze(url: URL, harmonyURLs: [URL] = [], bassURL: URL? = nil, beatGrid: (bpm: Double, offset: Double)? = nil,
                 chart: ChordChart? = nil, progress: @escaping (String, Double) -> Void) throws -> SongAnalysis {
        progress("Decoding audio", 0.02)
        let samples = try AudioLoader.loadMono(url: url, sampleRate: sampleRate)
        guard samples.count > fftSize * 2 else { throw AnalysisError.tooShort }
        let duration = Double(samples.count) / sampleRate
        let usedStems = !harmonyURLs.isEmpty

        progress("Rendering waveform", 0.08)
        let peaks = Self.peaks(samples, count: 2400)

        progress("Estimating tempo", 0.10)
        let onsets = OnsetDetector.detect(samples, sampleRate: sampleRate, lowHz: 40, highHz: 8000)
        let bpm = Self.halvedIfHalfTime(Self.tempo(fromFlux: onsets.flux, frameRate: onsets.frameRate),
                                        samples: samples, sampleRate: sampleRate)
        // Beat grid the chords are aligned to.
        let gridBPM = beatGrid?.bpm ?? bpm
        let gridOffset = beatGrid?.offset ?? OnsetDetector.beatOffset(onsets, bpm: bpm)

        // Harmony source: the instrument stems mixed together, or the full mix.
        var harmony = samples
        if usedStems {
            progress("Loading instrument stems", 0.12)
            var mix = [Float](repeating: 0, count: samples.count)
            for u in harmonyURLs {
                guard let x = try? AudioLoader.loadMono(url: u, sampleRate: sampleRate) else { continue }
                for i in 0..<min(mix.count, x.count) { mix[i] += x[i] }
            }
            if mix.contains(where: { $0 != 0 }) { harmony = mix }
        }

        progress("Computing spectrum", 0.14)
        let spec = try spectrogram(harmony, minFreq: minFreq, maxFreq: maxFreq) { p in
            progress("Computing spectrum", 0.14 + 0.40 * p)
        }
        let frames = spec.frames, bins = spec.bins

        progress("Reading the bass line", 0.56)
        var bassSamples = samples
        if let b = bassURL, let x = try? AudioLoader.loadMono(url: b, sampleRate: sampleRate) { bassSamples = x }
        var bass = try bassChroma(bassSamples, frames: frames)
        if bassURL != nil && usedStems {
            // Passages without bass (e.g. a first verse with piano only): take the lowest notes of
            // the instruments instead, at half weight.
            let low = try bassChroma(harmony, frames: frames)
            for f in 0..<frames where bass[(f * 12)..<(f * 12 + 12)].allSatisfy({ $0 == 0 }) {
                for p in 0..<12 { bass[f * 12 + p] = 0.5 * low[f * 12 + p] }
            }
        }

        // Map every FFT bin to a pitch class, weighted by how close it is to the semitone centre.
        var binPC = [Int32](repeating: -1, count: bins)
        var binW = [Float](repeating: 0, count: bins)
        for i in 0..<bins {
            let f = Double(i + spec.minBin) * sampleRate / Double(fftSize)
            guard f > 0 else { continue }
            let midi = 69 + 12 * log2(f / 440)
            let nearest = midi.rounded()
            let dev = abs(midi - nearest)
            binPC[i] = Int32(((Int(nearest) % 12) + 12) % 12)
            binW[i] = Float(cos(dev * .pi))      // 1 at the centre, 0 halfway between semitones
        }

        progress("Building chromagram on GPU", 0.62)
        var usedMetal = true
        var chroma: [Float]
        if let gpu = MetalCompute.foldChroma(mags: spec.mags, frames: frames, bins: bins, binPC: binPC, binWeight: binW) {
            chroma = gpu
        } else {
            usedMetal = false
            chroma = Self.cpuFold(mags: spec.mags, frames: frames, bins: bins, binPC: binPC, binW: binW)
        }

        progress("Smoothing harmony", 0.70)
        chroma = Self.smooth(chroma, frames: frames, radius: 4)

        // Frame energy (for "no chord" detection) and contrast enhancement.
        var energy = [Float](repeating: 0, count: frames)
        var keyProfile = [Float](repeating: 0, count: 12)
        for f in 0..<frames {
            var mn = Float.greatestFiniteMagnitude, mx: Float = 0, sum: Float = 0
            for p in 0..<12 {
                let v = chroma[f * 12 + p]
                mn = min(mn, v); mx = max(mx, v); sum += v
            }
            energy[f] = sum
            for p in 0..<12 {
                let v = chroma[f * 12 + p] - mn * 0.85
                chroma[f * 12 + p] = v
                if mx > 0 { keyProfile[p] += v / mx }
            }
        }

        progress("Matching chord templates on GPU", 0.76)
        let (templates, qualityOf, rootOf) = Self.chordTemplates()
        let tCount = qualityOf.count
        let scores: [Float]
        if let gpu = MetalCompute.scoreChords(chroma: chroma, frames: frames, templates: templates, templateCount: tCount) {
            scores = gpu
        } else {
            usedMetal = false
            scores = Self.cpuScore(chroma: chroma, frames: frames, templates: templates, templateCount: tCount)
        }
        // Bass evidence: a chord whose root (or, for inversions, third/fifth) is in the bass wins.
        let bassWeight: Float = bassURL != nil ? 0.16 : 0.08
        var combined = scores
        for f in 0..<frames {
            for t in 0..<tCount {
                let r = rootOf[t]
                let third = (r + (qualityOf[t] == .minor || qualityOf[t] == .minor7 ? 3 : 4)) % 12
                let fifth = (r + 7) % 12
                let b = bass[f * 12 + r] + 0.3 * bass[f * 12 + third] + 0.2 * bass[f * 12 + fifth]
                combined[f * tCount + t] += bassWeight * b
            }
        }

        progress("Decoding chord sequence", 0.86)
        let frameDur = Double(hop) / sampleRate
        let offset = Double(fftSize) / 2 / sampleRate

        // Beat-synchronous decoding: chords change on beats, as they do in music. Frame scores are
        // averaged per beat; without a usable tempo the frames are decoded directly.
        let beatDur = gridBPM >= 40 && gridBPM <= 240 ? 60 / gridBPM : 0
        let frameTime = { (f: Int) -> Double in Double(f) * frameDur + offset }
        var unitStart: [Double] = []            // start time of each beat (or frame)
        var unitScores: [Float] = []            // combined scores per unit
        var unitRaw: [Float] = []               // template scores per unit (for confidence)
        var unitEnergy: [Float] = []
        if beatDur > 0 {
            let gridStart = gridOffset - (gridOffset / beatDur).rounded(.up) * beatDur   // first beat ≤ 0
            let units = Int(((duration - gridStart) / beatDur).rounded(.up))
            var sum = [Float](repeating: 0, count: units * tCount)
            var raw = [Float](repeating: 0, count: units * tCount)
            var en = [Float](repeating: 0, count: units)
            var count = [Int](repeating: 0, count: units)
            for f in 0..<frames {
                let u = min(units - 1, max(0, Int((frameTime(f) - gridStart) / beatDur)))
                count[u] += 1
                en[u] += energy[f]
                for t in 0..<tCount {
                    sum[u * tCount + t] += combined[f * tCount + t]
                    raw[u * tCount + t] += scores[f * tCount + t]
                }
            }
            for u in 0..<units where count[u] > 0 {
                let c = Float(count[u])
                for t in 0..<tCount { sum[u * tCount + t] /= c; raw[u * tCount + t] /= c }
                en[u] /= c
            }
            // drop empty beats (start/end of the file)
            for u in 0..<units where count[u] > 0 {
                unitStart.append(gridStart + Double(u) * beatDur)
                unitScores += sum[(u * tCount)..<((u + 1) * tCount)]
                unitRaw += raw[(u * tCount)..<((u + 1) * tCount)]
                unitEnergy.append(en[u])
            }
        } else {
            for f in 0..<frames { unitStart.append(f == 0 ? 0 : frameTime(f)) }
            unitScores = combined
            unitRaw = scores
            unitEnergy = energy
        }
        let units = unitStart.count
        // Chance of keeping the chord from one unit to the next.
        let stay: Float = beatDur > 0 ? 0.78 : 0.94

        func decode(bias: [Float]) -> [ChordSegment] {
            let path = Self.viterbi(scores: unitScores, frames: units, templateCount: tCount,
                                    qualityOf: qualityOf, bias: bias, stay: stay,
                                    energy: unitEnergy, medianEnergy: Self.median(unitEnergy))
            var segments: [ChordSegment] = []
            var runStart = 0
            for u in 1...units {
                if u == units || path[u] != path[runStart] {
                    let s = path[runStart]
                    var conf: Float = 0, margin: Float = 0
                    if s < tCount {
                        let minor = qualityOf[s] == .minor || qualityOf[s] == .minor7
                        for k in runStart..<u {
                            conf += unitRaw[k * tCount + s]
                            // How far ahead of the best *different* chord (another root, or major
                            // vs. minor) this one is; a 7th of the same chord is no rival.
                            var rival: Float = 0
                            for t in 0..<tCount where rootOf[t] != rootOf[s]
                                || ((qualityOf[t] == .minor || qualityOf[t] == .minor7) != minor) {
                                rival = max(rival, unitScores[k * tCount + t])
                            }
                            margin += unitScores[k * tCount + s] - rival
                        }
                        conf /= Float(u - runStart)
                        margin /= Float(u - runStart)
                    }
                    let start = max(0, unitStart[runStart])
                    let end = u == units ? duration : unitStart[u]
                    var seg = ChordSegment(
                        start: start, end: end,
                        root: s < tCount ? rootOf[s] : -1,
                        quality: s < tCount ? qualityOf[s] : .none,
                        confidence: conf)
                    if s < tCount { seg.certainty = max(0, min(1, 0.5 + margin * Self.certaintyScale)) }
                    segments.append(seg)
                    runStart = u
                }
            }
            // A chord lasting a single beat is almost always a detection blip.
            return Self.cleanUp(segments, minDuration: beatDur > 0 ? beatDur * 1.5 : 0.45)
        }

        // Pass 1 without assumptions, to find the key.
        var segments = decode(bias: [Float](repeating: 1, count: tCount))
        var key = Self.estimateKey(chords: segments, profile: keyProfile)

        // Pass 2: chords that belong to the key are slightly preferred, as a musician hearing the
        // song would (C♯m rather than C♯7 in E major). Strong evidence still wins.
        progress("Building chord chart", 0.94)
        let bias = (0..<tCount).map { t -> Float in
            let probe = ChordSegment(start: 0, end: 1, root: rootOf[t], quality: qualityOf[t], confidence: 1)
            return Self.isDiatonic(probe, key: key.root, minor: key.minor) ? 1.0 : 0.95
        }
        segments = decode(bias: bias)
        key = Self.estimateKey(chords: segments, profile: keyProfile)

        progress("Finding bars and sections", 0.97)
        let low = OnsetDetector.detect(samples, sampleRate: sampleRate, lowHz: 40, highHz: 150)
        var downbeat = SongStructure.downbeat(chords: segments, bpm: gridBPM, beatOffset: gridOffset,
                                              lowFlux: low.flux, lowFrameRate: low.frameRate)
        // With bars known, the key is checked against the chords that open each phrase.
        let phrases = SongStructure.phraseStarts(chords: segments, bpm: gridBPM, downbeat: downbeat)
        let phraseKey = Self.estimateKey(chords: segments, profile: keyProfile, phraseStarts: phrases)
        if phraseKey != key {
            key = phraseKey
            let bias2 = (0..<tCount).map { t -> Float in
                let probe = ChordSegment(start: 0, end: 1, root: rootOf[t], quality: qualityOf[t], confidence: 1)
                return Self.isDiatonic(probe, key: key.root, minor: key.minor) ? 1.0 : 0.95
            }
            segments = decode(bias: bias2)
            downbeat = SongStructure.downbeat(chords: segments, bpm: gridBPM, beatOffset: gridOffset,
                                              lowFlux: low.flux, lowFrameRate: low.frameRate)
        }

        // A pasted chord chart: its chords, placed where the audio has them.
        var aligned: ChartAligner.Result?
        if let chart, !chart.isEmpty, beatDur > 0 {
            progress("Aligning the chord chart", 0.98)
            aligned = ChartAligner.align(chart: chart, unitScores: unitScores, unitStart: unitStart,
                                         unitEnergy: unitEnergy, templateCount: tCount, duration: duration,
                                         downbeat: downbeat, beat: beatDur)
            if let a = aligned {
                segments = a.segments
                downbeat = SongStructure.downbeat(chords: segments, bpm: gridBPM, beatOffset: gridOffset,
                                                  lowFlux: low.flux, lowFrameRate: low.frameRate)
                key = Self.estimateKey(chords: segments, profile: keyProfile,
                                       phraseStarts: SongStructure.phraseStarts(chords: segments, bpm: gridBPM, downbeat: downbeat))
            }
        }

        progress("Done", 1)
        var result = SongAnalysis(chords: segments, keyRoot: key.root, keyIsMinor: key.minor,
                                  bpm: gridBPM, peaks: peaks, analyzedAt: Date(), usedMetal: usedMetal)
        result.chordsFromStems = usedStems
        result.beatOffset = downbeat
        result.sections = SongStructure.sections(chords: segments, bpm: gridBPM, downbeat: downbeat, duration: duration)
        if let a = aligned {
            result.chordsFromChart = true
            result.chartShift = a.shift
            let musicEnd = segments.last(where: \.isChord)?.end ?? duration
            let named = SongStructure.sections(fromChart: a.sections, bpm: gridBPM, downbeat: downbeat, duration: musicEnd)
            if !named.isEmpty { result.sections = named }
        }
        return result
    }

    /// Maps the score margin over the best rival chord to 0…1 (0.5 = a tie). Calibrated on the
    /// evaluation corpus (see docs/eval).
    static let certaintyScale: Float = 6

    // MARK: - STFT

    private struct Spectrogram {
        let mags: [Float]
        let frames: Int
        let bins: Int
        let minBin: Int
    }

    private func spectrogram(_ x: [Float], minFreq: Double, maxFreq: Double, progress: (Double) -> Void) throws -> Spectrogram {
        let n = fftSize, half = n / 2
        let log2n = vDSP_Length(log2(Double(n)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { throw AnalysisError.fftSetup }
        defer { vDSP_destroy_fftsetup(setup) }

        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: n, isHalfWindow: false)
        let minBin = max(1, Int(minFreq * Double(n) / sampleRate))
        let maxBin = min(half - 1, Int(maxFreq * Double(n) / sampleRate))
        let bins = maxBin - minBin + 1
        let frames = max(1, (x.count - n) / hop + 1)

        var mags = [Float](repeating: 0, count: frames * bins)
        var windowed = [Float](repeating: 0, count: n)
        var re = [Float](repeating: 0, count: half)
        var im = [Float](repeating: 0, count: half)
        var power = [Float](repeating: 0, count: half)

        x.withUnsafeBufferPointer { xp in
            guard let base = xp.baseAddress else { return }
            for f in 0..<frames {
                vDSP_vmul(base + f * hop, 1, window, 1, &windowed, 1, vDSP_Length(n))
                re.withUnsafeMutableBufferPointer { rp in
                    im.withUnsafeMutableBufferPointer { ip in
                        var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                        windowed.withUnsafeBufferPointer { wp in
                            wp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { cp in
                                vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(half))
                            }
                        }
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                        power.withUnsafeMutableBufferPointer { pp in
                            vDSP_zvmags(&split, 1, pp.baseAddress!, 1, vDSP_Length(half))
                        }
                    }
                }
                let rowBase = f * bins
                for b in 0..<bins { mags[rowBase + b] = sqrt(power[b + minBin]) }
                if f % 256 == 0 { progress(Double(f) / Double(frames)) }
            }
        }

        // Normalise so the GPU log-compression behaves the same regardless of loudness.
        let peak = vDSP.maximum(mags)
        if peak > 0 { mags = vDSP.multiply(1 / peak, mags) }
        return Spectrogram(mags: mags, frames: frames, bins: bins, minBin: minBin)
    }

    // MARK: - Bass

    /// Pitch class of the bass per frame (35–260 Hz), normalised so the strongest bass note is 1.
    /// Frames where the bass is silent stay at zero and don't influence the chord.
    private func bassChroma(_ x: [Float], frames: Int) throws -> [Float] {
        var out = [Float](repeating: 0, count: frames * 12)
        guard x.count > fftSize else { return out }
        let spec = try spectrogram(x, minFreq: 35, maxFreq: 260) { _ in }
        let n = min(frames, spec.frames)
        var energy = [Float](repeating: 0, count: n)
        var binPC = [Int](repeating: 0, count: spec.bins)
        var binW = [Float](repeating: 0, count: spec.bins)
        for b in 0..<spec.bins {
            let freq = Double(b + spec.minBin) * sampleRate / Double(fftSize)
            let midi = 69 + 12 * log2(freq / 440)
            let nearest = midi.rounded()
            binW[b] = Float(max(0, cos((midi - nearest) * .pi)))
            binPC[b] = ((Int(nearest) % 12) + 12) % 12
        }
        for f in 0..<n {
            for b in 0..<spec.bins {
                let pc = binPC[b]
                let v = spec.mags[f * spec.bins + b] * binW[b]
                out[f * 12 + pc] += v
                energy[f] += v
            }
        }
        out = Self.smooth(out, frames: frames, radius: 3)
        let voiced = energy.filter { $0 > 0 }
        guard !voiced.isEmpty else { return out }
        let floor = Self.median(voiced) * 0.2
        for f in 0..<n {
            let row = out[(f * 12)..<(f * 12 + 12)]
            let mx = row.max() ?? 0
            for p in 0..<12 { out[f * 12 + p] = (energy[f] > floor && mx > 0) ? out[f * 12 + p] / mx : 0 }
        }
        return out
    }

    // MARK: - Templates

    /// Harmonic-aware chord templates. Each chord tone also contributes energy at its
    /// 3rd harmonic (+7 semitones) and 5th harmonic (+4 semitones), as real instruments do.
    private static func chordTemplates() -> ([Float], [ChordQuality], [Int]) {
        var templates: [Float] = []
        var qualities: [ChordQuality] = []
        var roots: [Int] = []
        for q in ChordQuality.detectable {
            for root in 0..<12 {
                var t = [Float](repeating: 0, count: 12)
                for (i, interval) in q.intervals.enumerated() {
                    let pc = (root + interval) % 12
                    let w: Float = (i == 0) ? 1.0 : (interval == 10 ? 0.75 : 0.9)
                    t[pc] += w
                    t[(pc + 7) % 12] += w * 0.33
                    t[(pc + 4) % 12] += w * 0.2
                }
                let norm = sqrt(t.reduce(0) { $0 + $1 * $1 })
                templates += t.map { $0 / norm }
                qualities.append(q)
                roots.append(root)
            }
        }
        return (templates, qualities, roots)
    }

    // MARK: - Viterbi

    private static func viterbi(scores: [Float], frames: Int, templateCount: Int, qualityOf: [ChordQuality],
                                bias: [Float], stay: Float, energy: [Float], medianEnergy: Float) -> [Int] {
        let S = templateCount + 1                    // last state = "no chord"
        let noChord = templateCount
        let beta: Float = 18
        let logStay: Float = log(stay)
        let logSwitch: Float = log((1 - stay) / Float(S - 1))
        // Chord charts mostly use plain triads: a 7th has to be clearly heard to be named.
        let factor: [Float] = qualityOf.enumerated().map { i, q in
            ((q == .dominant7 || q == .minor7) ? 0.94 : 1.0) * bias[i]
        }

        func emission(_ t: Int, _ s: Int) -> Float {
            if s == noChord {
                let rel = medianEnergy > 0 ? energy[t] / medianEnergy : 1
                return beta * (rel < 0.12 ? 0.98 : 0.30)
            }
            return beta * scores[t * templateCount + s] * factor[s]
        }

        var delta = [Float](repeating: 0, count: S)
        var next = [Float](repeating: 0, count: S)
        var psi = [UInt8](repeating: 0, count: frames * S)
        for s in 0..<S { delta[s] = emission(0, s) }

        for t in 1..<max(frames, 1) {
            var maxV = -Float.greatestFiniteMagnitude, maxI = 0
            for s in 0..<S where delta[s] > maxV { maxV = delta[s]; maxI = s }
            let switchV = maxV + logSwitch
            for s in 0..<S {
                let stay = delta[s] + logStay
                if stay >= switchV {
                    next[s] = stay + emission(t, s) - maxV
                    psi[t * S + s] = UInt8(s)
                } else {
                    next[s] = switchV + emission(t, s) - maxV
                    psi[t * S + s] = UInt8(maxI)
                }
            }
            swap(&delta, &next)
        }

        var path = [Int](repeating: 0, count: frames)
        var best = 0
        for s in 1..<S where delta[s] > delta[best] { best = s }
        path[frames - 1] = best
        if frames > 1 {
            for t in stride(from: frames - 1, to: 0, by: -1) {
                path[t - 1] = Int(psi[t * S + path[t]])
            }
        }
        return path
    }

    // MARK: - Post-processing

    private static func cleanUp(_ input: [ChordSegment], minDuration: Double) -> [ChordSegment] {
        var out: [ChordSegment] = []
        for seg in input {
            if seg.duration < minDuration, var last = out.last {
                last.end = seg.end
                out[out.count - 1] = last
            } else {
                out.append(seg)
            }
        }
        // merge neighbours that ended up identical
        var merged: [ChordSegment] = []
        for seg in out {
            if var last = merged.last, last.root == seg.root, last.quality == seg.quality {
                let total = last.duration + seg.duration
                last.confidence = total > 0
                    ? (last.confidence * Float(last.duration) + seg.confidence * Float(seg.duration)) / Float(total)
                    : last.confidence
                if let a = last.certainty, let b = seg.certainty, total > 0 {
                    last.certainty = (a * Float(last.duration) + b * Float(seg.duration)) / Float(total)
                }
                last.end = seg.end
                merged[merged.count - 1] = last
            } else {
                merged.append(seg)
            }
        }
        return merged
    }

    // MARK: - Key

    /// Key from the chords themselves: every key scores the time its diatonic chords are played,
    /// loses for chords that don't belong, and gains for its tonic chord (most of all when the
    /// song starts or ends on it). E, B, C♯m, A and G♯m all belong to E major, while A rules
    /// out B major. The pitch profile only breaks ties (e.g. a major key vs. its relative minor).
    static func estimateKey(chords: [ChordSegment], profile: [Float], phraseStarts: [Double] = []) -> (root: Int, minor: Bool) {
        let real = chords.filter(\.isChord)
        let total = real.reduce(0) { $0 + $1.duration }
        guard total > 5 else { return estimateKey(profile) }

        func isMinor(_ q: ChordQuality) -> Bool { q == .minor || q == .minor7 }
        func diatonic(_ c: ChordSegment, key: Int, minor: Bool) -> Bool { isDiatonic(c, key: key, minor: minor) }

        let profileScores = (0..<24).map { k -> Float in
            let rotated = (0..<12).map { profile[($0 + k % 12) % 12] }
            return Self.correlation(rotated, k < 12 ? Self.majorProfile : Self.minorProfile)
        }
        var best = (root: 0, minor: false, score: -Double.infinity)
        for k in 0..<24 {
            let root = k % 12, minor = k >= 12
            var score = 0.0
            for c in real {
                score += diatonic(c, key: root, minor: minor) ? c.duration : -0.6 * c.duration
                let tonic = c.root == root && isMinor(c.quality) == minor
                if tonic { score += 0.6 * c.duration }
            }
            // Songs nearly always open on the tonic; loops often stop anywhere, so the first
            // chord counts more than the last.
            let firstWeight = phraseStarts.isEmpty ? 0.12 : 0.06
            if let first = real.first, first.root == root, isMinor(first.quality) == minor { score += firstWeight * total }
            if let last = real.last, last.root == root, isMinor(last.quality) == minor { score += 0.04 * total }
            // Phrases (4 bars) usually start on the tonic: this separates C major from A minor
            // when the intro opens on Am, or D (mixolydian riff) from G.
            if !phraseStarts.isEmpty {
                var onTonic = 0, counted = 0
                for t in phraseStarts {
                    guard let c = real.last(where: { $0.start <= t + 0.15 }), c.end > t else { continue }
                    counted += 1
                    if c.root == root && isMinor(c.quality) == minor { onTonic += 1 }
                }
                if counted > 0 { score += 0.3 * total * Double(onTonic) / Double(counted) }
            }
            score += 0.15 * total * Double(profileScores[k])
            if score > best.score { best = (root, minor, score) }
        }
        return (best.root, best.minor)
    }

    /// The chord belongs to the key (V may carry a 7th; ii, iii, vi may be m7).
    static func isDiatonic(_ c: ChordSegment, key: Int, minor: Bool) -> Bool {
        let deg = ((c.root - key) % 12 + 12) % 12
        let m = c.quality == .minor || c.quality == .minor7
        if !minor {
            switch deg {
            case 0, 5: return !m && c.quality != .dominant7      // I, IV
            case 7: return !m                                       // V, V7
            case 2, 4, 9: return m                                  // ii, iii, vi
            default: return false
            }
        } else {
            switch deg {
            case 0, 5: return m                                     // i, iv
            case 7: return true                                     // v or V(7)
            case 3, 8, 10: return !m && c.quality != .dominant7     // III, VI, VII
            default: return false
            }
        }
    }

    private static let majorProfile: [Float] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    private static let minorProfile: [Float] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

    private static func correlation(_ a: [Float], _ b: [Float]) -> Float {
        let ma = a.reduce(0, +) / 12, mb = b.reduce(0, +) / 12
        var num: Float = 0, da: Float = 0, db: Float = 0
        for i in 0..<12 { num += (a[i] - ma) * (b[i] - mb); da += (a[i] - ma) * (a[i] - ma); db += (b[i] - mb) * (b[i] - mb) }
        return da > 0 && db > 0 ? num / sqrt(da * db) : 0
    }

    private static func estimateKey(_ profile: [Float]) -> (root: Int, minor: Bool) {
        let major: [Float] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
        let minor: [Float] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]
        func corr(_ a: [Float], _ b: [Float]) -> Float {
            let ma = a.reduce(0, +) / 12, mb = b.reduce(0, +) / 12
            var num: Float = 0, da: Float = 0, db: Float = 0
            for i in 0..<12 { num += (a[i] - ma) * (b[i] - mb); da += (a[i] - ma) * (a[i] - ma); db += (b[i] - mb) * (b[i] - mb) }
            return da > 0 && db > 0 ? num / sqrt(da * db) : 0
        }
        var best: (Int, Bool, Float) = (0, false, -2)
        for root in 0..<12 {
            let rotated = (0..<12).map { profile[($0 + root) % 12] }
            let cMaj = corr(rotated, major), cMin = corr(rotated, minor)
            if cMaj > best.2 { best = (root, false, cMaj) }
            if cMin > best.2 { best = (root, true, cMin) }
        }
        return (best.0, best.1)
    }

    // MARK: - Tempo

    static func estimateTempo(_ x: [Float], sampleRate: Double) -> Double {
        let det = OnsetDetector.detect(x, sampleRate: sampleRate, lowHz: 40, highHz: 8000)
        return halvedIfHalfTime(tempo(fromFlux: det.flux, frameRate: det.frameRate), samples: x, sampleRate: sampleRate)
    }

    /// Tempo and first-beat offset from a separated drum stem, the most reliable source.
    static func beatGrid(fromDrums url: URL) -> (bpm: Double, offset: Double)? {
        guard let x = try? AudioLoader.loadMono(url: url, sampleRate: 22_050) else { return nil }
        let det = OnsetDetector.detect(x, sampleRate: 22_050, lowHz: 40, highHz: 10_000)
        let bpm = halvedIfHalfTime(tempo(fromFlux: det.flux, frameRate: det.frameRate), samples: x, sampleRate: 22_050)
        guard bpm > 30 else { return nil }
        return (bpm, OnsetDetector.beatOffset(det, bpm: bpm))
    }

    /// Slow songs with 8th-note hi-hats or strumming read as double tempo. Kick and snare
    /// mark the beat: when the low band (kick, snare body) pulses at half the found rate and
    /// hardly at all at the found rate, the song is half as fast.
    static func halvedIfHalfTime(_ bpm: Double, samples: [Float], sampleRate: Double) -> Double {
        guard bpm >= 120 else { return bpm }
        let low = OnsetDetector.detect(samples, sampleRate: sampleRate, lowHz: 40, highHz: 250)
        let n = low.flux.count
        guard n > 600 else { return bpm }
        let mean = low.flux.reduce(0, +) / Float(n)
        let f = low.flux.map { max(0, $0 - mean) }
        func ac(_ lagD: Double) -> Float {
            // best value within ±2 frames, so a slightly off tempo still finds its peak
            var best: Float = 0
            for d in -2...2 {
                let lag = Int(lagD.rounded()) + d
                guard lag >= 1, lag < n / 2 else { continue }
                var s: Float = 0
                f.withUnsafeBufferPointer { p in
                    vDSP_dotpr(p.baseAddress!, 1, p.baseAddress! + lag, 1, &s, vDSP_Length(n - lag))
                }
                best = max(best, s / Float(n - lag))
            }
            return best
        }
        let lag = low.frameRate * 60 / bpm
        let atBeat = ac(lag), atTwo = ac(2 * lag)
        return atTwo > 0 && atBeat < 0.4 * atTwo ? bpm / 2 : bpm
    }

    /// Tempo from a spectral-flux onset envelope: autocorrelation scored over several metrical
    /// levels (beat, 2 beats, half beat, bar) so the estimate locks to the beat rather than
    /// the 8th-note or half-time pulse, with a mild prior around 120 BPM.
    static func tempo(fromFlux flux: [Float], frameRate fps: Double) -> Double {
        let n = flux.count
        guard n > 600 else { return 0 }
        let mean = flux.reduce(0, +) / Float(n)
        let f = flux.map { max(0, $0 - mean) }
        let maxLag = min(n - 1, Int(fps * 16) + 2)   // 4 beats at 15 BPM; long lags refine the tempo
        var ac = [Float](repeating: 0, count: maxLag + 1)
        f.withUnsafeBufferPointer { p in
            guard let base = p.baseAddress else { return }
            for lag in 1...maxLag {
                var s: Float = 0
                vDSP_dotpr(base, 1, base + lag, 1, &s, vDSP_Length(n - lag))
                ac[lag] = s / Float(n - lag)
            }
        }
        func acAt(_ lag: Double) -> Float {
            guard lag >= 1, lag < Double(maxLag) else { return 0 }
            let i = Int(lag), fr = Float(lag - Double(i))
            return ac[i] * (1 - fr) + ac[i + 1] * fr
        }
        var best = 0.0, bestScore: Float = -.greatestFiniteMagnitude
        var bpm = 60.0
        while bpm <= 200 {
            let lag = fps * 60 / bpm
            // balanced over metrical levels so neither half- nor double-time is favoured by default
            let score = acAt(lag) + 0.5 * acAt(2 * lag) + 0.25 * acAt(4 * lag) + 0.25 * acAt(lag / 2)
            let prior = Float(exp(-0.5 * pow(log2(bpm / 120) / 0.7, 2)))
            let v = score * prior
            if v > bestScore { bestScore = v; best = bpm }
            bpm += 0.5
        }
        // Refine: the 0.5 BPM search grid drifts by a beat over a few minutes, so the
        // estimate is fine-tuned on the autocorrelation peaks of many beats.
        guard best > 0 else { return best }
        var refined = best, refinedScore: Float = -.greatestFiniteMagnitude
        var b = best - 0.5
        while b <= best + 0.5 {
            let lag = fps * 60 / b
            var score: Float = 0
            for k in 1...16 where Double(k) * lag < Double(maxLag) { score += acAt(Double(k) * lag) }
            if score > refinedScore { refinedScore = score; refined = b }
            b += 0.05
        }
        return refined
    }

    // MARK: - Helpers

    static func peaks(_ x: [Float], count: Int) -> [Float] {
        guard !x.isEmpty, count > 0 else { return [] }
        let bucket = max(1, x.count / count)
        let n = min(count, x.count / bucket)
        var out = [Float](repeating: 0, count: n)
        x.withUnsafeBufferPointer { p in
            guard let base = p.baseAddress else { return }
            for i in 0..<n {
                var m: Float = 0
                vDSP_maxmgv(base + i * bucket, 1, &m, vDSP_Length(bucket))
                out[i] = m
            }
        }
        let sorted = out.sorted()
        let ref = max(sorted[Int(Double(sorted.count - 1) * 0.985)], 1e-6)
        return out.map { min(1, pow($0 / ref, 0.85)) }
    }

    private static func smooth(_ chroma: [Float], frames: Int, radius: Int) -> [Float] {
        var out = [Float](repeating: 0, count: chroma.count)
        for f in 0..<frames {
            let lo = max(0, f - radius), hi = min(frames - 1, f + radius)
            let inv = 1 / Float(hi - lo + 1)
            for p in 0..<12 {
                var s: Float = 0
                for k in lo...hi { s += chroma[k * 12 + p] }
                out[f * 12 + p] = s * inv
            }
        }
        return out
    }

    private static func median(_ v: [Float]) -> Float {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s[s.count / 2]
    }

    private static func cpuFold(mags: [Float], frames: Int, bins: Int, binPC: [Int32], binW: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: frames * 12)
        for f in 0..<frames {
            for k in 0..<bins where binPC[k] >= 0 {
                out[f * 12 + Int(binPC[k])] += log(1 + 1000 * mags[f * bins + k]) * binW[k]
            }
        }
        return out
    }

    private static func cpuScore(chroma: [Float], frames: Int, templates: [Float], templateCount: Int) -> [Float] {
        var out = [Float](repeating: 0, count: frames * templateCount)
        for f in 0..<frames {
            var norm: Float = 0
            for i in 0..<12 { norm += chroma[f * 12 + i] * chroma[f * 12 + i] }
            norm = sqrt(norm)
            guard norm > 1e-9 else { continue }
            for t in 0..<templateCount {
                var d: Float = 0
                for i in 0..<12 { d += chroma[f * 12 + i] * templates[t * 12 + i] }
                out[f * templateCount + t] = d / norm
            }
        }
        return out
    }
}
