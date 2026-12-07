import Foundation
import Accelerate

/// Part transcription from an isolated stem with Basic Pitch (Core ML, polyphonic), then
/// clean-up per part. Lead and rhythm guitar are taken from where they sit in the stereo
/// guitar stem. Parts are never transcribed from the full mix.
final class MelodyAnalyzer {
    let sampleRate: Double = 22_050
    let minSamples = 8192

    /// Polyphonic transcription with Basic Pitch (Core ML / Neural Engine).
    private func analyzeNeural(_ x: [Float], model: BasicPitch, source: MelodySource, rhythmURL: URL?, tempoHint: Double?,
                               exclude: [BasicPitch.Note] = [],
                               progress: @escaping (String, Double) -> Void) throws -> MelodyTrack {
        progress("Detecting notes (neural model)", 0.05)
        var raw = try model.transcribe(x, options: .forPart(source)) { p in
            progress("Detecting notes (neural model)", 0.05 + 0.83 * p)
        }
        if !exclude.isEmpty {
            // Notes that the other guitar plays at least as loudly belong to it (leakage between
            // the stereo positions), not to this part.
            let others = exclude.sorted { $0.start < $1.start }
            raw.removeAll { n in
                // starts before this note ends and ends after it starts, same pitch, covers half of it
                var lo = 0, hi = others.count
                while lo < hi { let m = (lo + hi) / 2; if others[m].start < n.start - 8 { lo = m + 1 } else { hi = m } }
                var i = lo
                let dur = max(n.end - n.start, 0.01)
                while i < others.count, others[i].start < n.end {
                    let o = others[i]
                    if o.midi == n.midi && o.amplitude >= 0.3 * n.amplitude
                        && min(o.end, n.end) - max(o.start, n.start) > 0.5 * dur { return true }
                    i += 1
                }
                return false
            }
        }
        progress("Cleaning up the part", 0.9)
        let notes = NoteCleanup.clean(raw, source: source)
        progress("Finding the beat", 0.95)
        let (tempo, beatOffset) = beatGrid(fallback: x, rhythmURL: rhythmURL, tempoHint: tempoHint)
        let tuning: Tuning? = source == .vocal ? nil : Tuning.suggest(for: notes, bass: source == .bass)
        progress("Done", 1)
        var track = MelodyTrack(source: source, notes: notes, analyzedAt: Date(), usedMetal: false,
                                bpm: tempo, beatOffset: beatOffset)
        track.tuningID = tuning?.id
        track.engine = "basic-pitch"
        return track
    }

    // MARK: - Lead / rhythm from a stereo guitar stem

    private struct SplitCache {
        var key: String
        var parts: [GuitarSplitter.Part]
        var polyphony: [Double]
        var pitch: [Double]
        var notes: [[BasicPitch.Note]]
    }
    nonisolated(unsafe) private static var splitCache: SplitCache?
    private static let splitLock = NSLock()

    /// The part of a stereo guitar stem that plays the lead (fewest notes at once, higher up) or
    /// the rhythm (most notes at once). nil when the stem does not split (mono, one guitar).
    static func guitarPart(url: URL, for source: MelodySource, model: BasicPitch, sampleRate: Double,
                           progress: @escaping (String, Double) -> Void) -> (part: GuitarSplitter.Part, otherNotes: [BasicPitch.Note])? {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        let key = url.path + "#\(mtime)"
        splitLock.lock()
        var cache = splitCache?.key == key ? splitCache : nil
        splitLock.unlock()
        if cache == nil {
            progress("Finding the guitars in the stereo field", 0.03)
            guard let parts = GuitarSplitter.split(url: url, sampleRate: sampleRate) else { return nil }
            var poly: [Double] = [], pitch: [Double] = [], allNotes: [[BasicPitch.Note]] = []
            for (i, p) in parts.enumerated() {
                progress("Listening to the \(p.label) guitar", 0.05 + 0.3 * Double(i) / Double(parts.count))
                let raw = (try? model.transcribe(p.samples, options: .forPart(.rhythm)) { _ in }) ?? []
                allNotes.append(raw)
                let strong = raw.filter { $0.amplitude > 0.3 && $0.end - $0.start > 0.08 }
                // Notes per attack: notes starting within 40 ms of each other form one attack.
                var groups = 0, notes = 0, lastStart = -1.0
                for n in strong.sorted(by: { $0.start < $1.start }) {
                    if n.start - lastStart > 0.04 { groups += 1; lastStart = n.start }
                    notes += 1
                }
                poly.append(groups > 0 ? Double(notes) / Double(groups) : 0)
                let midis = strong.map { Double($0.midi) }.sorted()
                pitch.append(midis.isEmpty ? 0 : midis[midis.count / 2])
                if strong.count < 20 { poly[poly.count - 1] = -1 }          // hardly plays: not a part
            }
            cache = SplitCache(key: key, parts: parts, polyphony: poly, pitch: pitch, notes: allNotes)
            splitLock.lock(); splitCache = cache; splitLock.unlock()
        }
        guard let c = cache else { return nil }
        let usable = c.parts.indices.filter { c.polyphony[$0] >= 0 }
        guard usable.count >= 2 else { return nil }
        let chosen: Int?
        if source == .lead {
            // fewest notes per attack; between similar ones the higher part
            chosen = usable.min { a, b in
                let pa = c.polyphony[a] - 0.02 * c.pitch[a], pb = c.polyphony[b] - 0.02 * c.pitch[b]
                return pa < pb
            }
            // Only a real single-note part counts as the lead.
            if let i = chosen, c.polyphony[i] > 1.8 { return nil }
        } else {
            chosen = usable.max { c.polyphony[$0] < c.polyphony[$1] }
        }
        guard let i = chosen else { return nil }
        // The lead is cleaned against the other guitars; the rhythm keeps everything it plays.
        let others = source == .lead && c.parts[i].byWidth ? usable.filter { $0 != i }.flatMap { c.notes[$0] } : []
        return (c.parts[i], others)
    }

    /// - Parameters:
    ///   - url: audio to transcribe (ideally the isolated stem)
    ///   - rhythmURL: audio used for the beat grid — drums stem or full mix. Isolated vocals/guitar
    ///     make poor tempo references, so the beat is taken from here when given.
    ///   - tempoHint: tempo of the whole song (from the chord analysis), used when available
    func analyze(url: URL, source: MelodySource, rhythmURL: URL? = nil, tempoHint: Double? = nil,
                 progress: @escaping (String, Double) -> Void) throws -> MelodyTrack {
        progress("Decoding audio", 0.02)
        let x = try AudioLoader.loadMono(url: url, sampleRate: sampleRate)
        guard x.count > minSamples else { throw AnalysisError.tooShort }
        let bp = try BasicPitch.shared()
        // Lead and rhythm share one guitar stem: take the guitar that sits where the part is.
        if source == .lead || source == .rhythm,
           let pick = Self.guitarPart(url: url, for: source, model: bp, sampleRate: sampleRate, progress: progress) {
            var track = try analyzeNeural(pick.part.samples, model: bp, source: source, rhythmURL: rhythmURL,
                                          tempoHint: tempoHint, exclude: pick.otherNotes, progress: progress)
            track.stereoPart = pick.part.label
            return track
        }
        return try analyzeNeural(x, model: bp, source: source, rhythmURL: rhythmURL, tempoHint: tempoHint, progress: progress)
    }

    // MARK: - Beat grid

    /// Tempo and first-beat offset from the rhythm reference (drums stem / full mix).
    private func beatGrid(fallback x: [Float], rhythmURL: URL?, tempoHint: Double?) -> (Double, Double) {
        var audio = x
        if let r = rhythmURL, let y = try? AudioLoader.loadMono(url: r, sampleRate: sampleRate), y.count > minSamples {
            audio = y
        }
        let hint = tempoHint ?? 0
        let estimated = hint > 30 ? hint : ChordAnalyzer.estimateTempo(audio, sampleRate: sampleRate)
        let tempo = estimated > 30 ? estimated : 120
        let det = OnsetDetector.detect(audio, sampleRate: sampleRate, lowHz: 40, highHz: 8000)
        return (tempo, OnsetDetector.beatOffset(det, bpm: tempo))
    }
}
