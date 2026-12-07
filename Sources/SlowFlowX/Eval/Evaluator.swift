import Foundation

/// Headless evaluation of the analysis pipeline against a corpus with known answers.
///
///     SlowFlowX --eval <corpus dir> [--label name]
///
/// Every sub-folder of the corpus is one case (see Tools/eval/make_corpus.py): mix.wav, stems
/// (bass, drums, guitar, other, vocals), chords.lab, beats.txt, notes_<part>.csv, case.json.
/// Runs the real app code and writes report-<label>.md / .json into the corpus folder, then exits.
/// Every change to the analysis is judged by these numbers.
enum Evaluator {
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--eval"), i + 1 < args.count else { return }
        let dir = URL(fileURLWithPath: args[i + 1])
        let label = args.firstIndex(of: "--label").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "current"
        let only = args.firstIndex(of: "--only").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        let results = run(corpus: dir, only: only)
        write(results, to: dir, label: label)
        exit(0)
    }

    // MARK: - Ground truth

    struct TruthChord { let start, end: Double; let root: Int; let minor: Bool }
    struct TruthNote { let start, end: Double; let midi: Int; let string: Int?; let fret: Int? }

    struct CaseResult: Codable {
        var name: String
        var chordsMix = 0.0, chordsStems = 0.0          // fraction of time with the right chord
        var chordChangesPerMinute = 0.0, truthChangesPerMinute = 0.0
        var keyCorrect = false, keyFound = ""
        var tempoFound = 0.0, tempoTruth = 0.0, tempoCorrect = false
        var beatF = 0.0
        var flagRecall = 0.0, flagPrecision = 0.0, flaggedShare = 0.0
        var chordsChart = 0.0, chartShift = 0, chartSections = ""
        var downbeatCorrect = false, sections = "", sectionsTruth = ""
        var notesF: [String: Double] = [:]               // part → onset+pitch F-measure
        var notesP: [String: Double] = [:]
        var notesR: [String: Double] = [:]
        var guitarSide: [String: String] = [:]          // part → stereo position used ("-" = no split)
        var tuningTruth = "", tuningFound: [String: String] = [:]
        var tabAgreement: [String: Double] = [:]          // fingering of the true notes vs. the true string/fret
        var tabUnplayable: [String: Int] = [:]            // columns beyond the hand span / >4 fingers
        var seconds = 0.0
        var error: String?
    }

    static func loadChords(_ url: URL) -> [TruthChord] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let names = ["C": 0, "C#": 1, "D": 2, "D#": 3, "E": 4, "F": 5, "F#": 6, "G": 7, "G#": 8, "A": 9, "A#": 10, "B": 11]
        return text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t")
            guard f.count == 3, let s = Double(f[0]), let e = Double(f[1]) else { return nil }
            let parts = f[2].split(separator: ":")
            guard let r = names[String(parts[0])] else { return nil }
            return TruthChord(start: s, end: e, root: r, minor: parts.count > 1 && parts[1] == "min")
        }
    }

    static func loadNotes(_ url: URL) -> [TruthNote] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").dropFirst().compactMap { line in
            let f = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 3, let s = Double(f[0]), let e = Double(f[1]), let m = Int(f[2]) else { return nil }
            return TruthNote(start: s, end: e, midi: m,
                             string: f.count > 3 ? Int(f[3]) : nil, fret: f.count > 4 ? Int(f[4]) : nil)
        }
    }

    static func loadBeats(_ url: URL) -> [Double] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { Double($0.split(separator: "\t").first ?? "") }
    }

    // MARK: - Metrics

    /// Fraction of annotated time where the predicted chord has the right root and major/minor
    /// quality (MIREX "majmin"; 7ths count as their triad). Sampled every 50 ms.
    static func chordScore(_ pred: [ChordSegment], _ truth: [TruthChord]) -> Double {
        var correct = 0, total = 0
        for c in truth {
            var t = c.start + 0.025
            while t < c.end {
                total += 1
                if let p = pred.first(where: { $0.start <= t && t < $0.end }), p.isChord,
                   p.root == c.root, (p.quality == .minor || p.quality == .minor7) == c.minor {
                    correct += 1
                }
                t += 0.05
            }
        }
        return total > 0 ? Double(correct) / Double(total) : 0
    }

    /// How well the "uncertain" flag finds the wrong chords: (share of wrong time that is flagged,
    /// share of flagged time that is wrong, share of all time flagged).
    static func flagScore(_ pred: [ChordSegment], _ truth: [TruthChord]) -> (recall: Double, precision: Double, flagged: Double) {
        var wrong = 0, wrongFlagged = 0, flagged = 0, total = 0
        for c in truth {
            var t = c.start + 0.025
            while t < c.end {
                total += 1
                let p = pred.first(where: { $0.start <= t && t < $0.end })
                let ok = p.map { $0.isChord && $0.root == c.root && ($0.quality == .minor || $0.quality == .minor7) == c.minor } ?? false
                let flag = p?.isUncertain ?? false
                if !ok { wrong += 1; if flag { wrongFlagged += 1 } }
                if flag { flagged += 1 }
                t += 0.05
            }
        }
        return (wrong > 0 ? Double(wrongFlagged) / Double(wrong) : 1,
                flagged > 0 ? Double(flagged - (flagged - wrongFlagged)) / Double(flagged) : 1,
                total > 0 ? Double(flagged) / Double(total) : 0)
    }

    /// Beat F-measure with a ±70 ms window (one-to-one matching).
    static func beatF(pred: [Double], truth: [Double]) -> Double {
        guard !pred.isEmpty, !truth.isEmpty else { return 0 }
        var used = Set<Int>(), hits = 0
        for t in truth {
            if let j = pred.indices.first(where: { !used.contains($0) && abs(pred[$0] - t) <= 0.07 }) {
                used.insert(j); hits += 1
            }
        }
        let p = Double(hits) / Double(pred.count), r = Double(hits) / Double(truth.count)
        return p + r > 0 ? 2 * p * r / (p + r) : 0
    }

    /// Note precision / recall / F: onset within 50 ms and the same MIDI pitch (one-to-one).
    static func noteScores(pred: [MelodyNote], truth: [TruthNote]) -> (p: Double, r: Double, f: Double) {
        guard !pred.isEmpty, !truth.isEmpty else { return (0, 0, 0) }
        let sortedPred = pred.sorted { $0.start < $1.start }
        var used = [Bool](repeating: false, count: sortedPred.count)
        var hits = 0
        var lo = 0
        for t in truth.sorted(by: { $0.start < $1.start }) {
            while lo < sortedPred.count && sortedPred[lo].start < t.start - 0.05 { lo += 1 }
            var j = lo
            while j < sortedPred.count && sortedPred[j].start <= t.start + 0.05 {
                if !used[j] && sortedPred[j].midi == t.midi { used[j] = true; hits += 1; break }
                j += 1
            }
        }
        let p = Double(hits) / Double(pred.count), r = Double(hits) / Double(truth.count)
        return (p, r, p + r > 0 ? 2 * p * r / (p + r) : 0)
    }

    // MARK: - Run

    static func run(corpus: URL, only: String?) -> [CaseResult] {
        let fm = FileManager.default
        let cases = ((try? fm.contentsOfDirectory(at: corpus, includingPropertiesForKeys: nil)) ?? [])
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("case.json").path) }
            .filter { only == nil || $0.lastPathComponent.contains(only!) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var out: [CaseResult] = []
        for dir in cases {
            let t0 = Date()
            var r = CaseResult(name: dir.lastPathComponent)
            do { try evaluate(dir, into: &r) } catch { r.error = "\(error)" }
            r.seconds = Date().timeIntervalSince(t0)
            print(String(format: "%@  chords %.0f%%/%.0f%%  key %@  tempo %.1f  beatF %.2f  (%.0fs)",
                         r.name, r.chordsMix * 100, r.chordsStems * 100, r.keyCorrect ? "ok" : "WRONG",
                         r.tempoFound, r.beatF, r.seconds))
            fflush(stdout)
            out.append(r)
        }
        return out
    }

    static func evaluate(_ dir: URL, into r: inout CaseResult) throws {
        let meta = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("case.json"))) as? [String: Any] ?? [:]
        let keyRoot = meta["keyRoot"] as? Int ?? 0
        let keyMinor = meta["keyMinor"] as? Bool ?? false
        let bpmTruth = meta["bpm"] as? Double ?? Double(meta["bpm"] as? Int ?? 0)
        let firstBeat = meta["firstBeat"] as? Double ?? 0
        let tuning = meta["guitarTuning"] as? String ?? "std"
        r.tuningTruth = tuning
        r.tempoTruth = bpmTruth

        let file = { (n: String) in dir.appendingPathComponent(n) }
        let truthChords = loadChords(file("chords.lab"))
        let truthBeats = loadBeats(file("beats.txt"))
        let span = (truthChords.last?.end ?? 1) - (truthChords.first?.start ?? 0)
        r.truthChangesPerMinute = Double(max(0, truthChords.count - 1)) / span * 60

        // Chords, key, tempo, beats – full mix, then with stems
        let mix = try ChordAnalyzer().analyze(url: file("mix.wav")) { _, _ in }
        r.chordsMix = chordScore(mix.chords, truthChords)
        let flags = flagScore(mix.chords, truthChords)
        r.flagRecall = flags.recall; r.flagPrecision = flags.precision; r.flaggedShare = flags.flagged
        // As in the app once stems exist: the beat grid comes from the drum stem.
        let drumGrid = ChordAnalyzer.beatGrid(fromDrums: file("drums.wav"))
        let stems = try ChordAnalyzer().analyze(url: file("mix.wav"), harmonyURLs: [file("guitar.wav"), file("other.wav")],
                                                bassURL: file("bass.wav"), beatGrid: drumGrid) { _, _ in }
        r.chordsStems = chordScore(stems.chords, truthChords)
        let changes = stems.chords.filter(\.isChord).count
        r.chordChangesPerMinute = Double(max(0, changes - 1)) / span * 60
        r.keyCorrect = stems.keyRoot == keyRoot && stems.keyIsMinor == keyMinor
        r.keyFound = stems.keyName()
        r.tempoFound = stems.bpm
        r.tempoCorrect = abs(stems.bpm - bpmTruth) / bpmTruth < 0.04
        if stems.bpm > 0 {
            let period = 60 / stems.bpm
            let off = stems.beatOffset ?? 0
            var beats: [Double] = []
            var t = off.truncatingRemainder(dividingBy: period)
            let end = (truthBeats.last ?? 0) + 0.5
            while t < end { if t >= (truthBeats.first ?? 0) - 0.5 { beats.append(t) }; t += period }
            r.beatF = beatF(pred: beats, truth: truthBeats)
            // Bar 1: the found downbeat must sit on a true downbeat (first beat = beat 1).
            let bar = 4 * 60 / bpmTruth
            var d = (off - firstBeat).truncatingRemainder(dividingBy: bar)
            if d < 0 { d += bar }
            r.downbeatCorrect = min(d, bar - d) < 0.07
        }
        r.sections = (stems.sections ?? []).map { "\($0.label)\($0.bars)" }.joined(separator: " ")
        r.sectionsTruth = meta["form"] as? String ?? ""

        // A pasted chord chart, aligned on the full mix alone (no stems: the hard case).
        if let text = try? String(contentsOf: file("chart.txt"), encoding: .utf8) {
            let chart = ChordChart.parse(text)
            let withChart = try ChordAnalyzer().analyze(url: file("mix.wav"), chart: chart) { _, _ in }
            r.chordsChart = chordScore(withChart.chords, truthChords)
            r.chartShift = withChart.chartShift ?? 0
            r.chartSections = (withChart.sections ?? []).map { "\($0.label)\($0.bars)" }.joined(separator: " ")
        }

        // Parts from their stems
        let parts: [(MelodySource, String, String)] = [(.bass, "bass.wav", "notes_bass.csv"),
                                                       (.lead, "guitar.wav", "notes_lead.csv"),
                                                       (.rhythm, "guitar.wav", "notes_rhythm.csv"),
                                                       (.vocal, "vocals.wav", "notes_vocal.csv")]
        for (source, stem, truthFile) in parts {
            let truth = loadNotes(file(truthFile))
            let track = try MelodyAnalyzer().analyze(url: file(stem), source: source, rhythmURL: file("drums.wav"),
                                                     tempoHint: bpmTruth) { _, _ in }
            let s = noteScores(pred: track.notes, truth: truth)
            r.notesP[source.rawValue] = s.p
            r.notesR[source.rawValue] = s.r
            r.notesF[source.rawValue] = s.f
            if source != .vocal { r.tuningFound[source.rawValue] = track.tuningID ?? "std" }
            if source == .lead || source == .rhythm { r.guitarSide[source.rawValue] = track.stereoPart ?? "-" }
        }

        // Fingering of the true notes (isolates the tab layer from transcription errors)
        let presetID = ["std": "std", "eb": "eb", "dropd": "dropd"][tuning] ?? "std"
        let instrument = Tuning.preset(presetID) ?? .guitar
        let grid = RhythmGrid(bpm: bpmTruth, offset: firstBeat)
        for (part, truthFile) in [("lead", "notes_lead.csv"), ("rhythm", "notes_rhythm.csv")] {
            let truth = loadNotes(file(truthFile)).sorted { $0.start != $1.start ? $0.start < $1.start : $0.midi < $1.midi }
            guard !truth.isEmpty else { continue }
            let notes = truth.map { MelodyNote(start: $0.start, end: $0.end, midi: $0.midi, confidence: 0.8) }
            // The app places solos in the key's scale box (lead track with the song's key).
            var lead = MelodyTrack(source: .lead, notes: notes, analyzedAt: Date(), usedMetal: false)
            lead.tuningID = presetID
            lead.scaleRoot = keyMinor ? keyRoot : (keyRoot + 9) % 12
            let preferred = part == "lead" && !(meta["leadLow"] as? Bool ?? false) ? lead.soloPosition(transpose: 0) : nil
            let layout = TabFingering.layout(for: notes, instrument: instrument, transpose: 0, grid: grid,
                                             preferredPosition: preferred)
            var agree = 0
            for (i, t) in truth.enumerated() {
                if let p = layout.positions[i], p.string == t.string, p.fret == t.fret { agree += 1 }
            }
            r.tabAgreement[part] = Double(agree) / Double(truth.count)
            var bad = 0
            for g in layout.groups {
                let frets = g.compactMap { layout.positions[$0] }.map(\.fret).filter { $0 > 0 }
                if let lo = frets.min(), let hi = frets.max(), hi - lo > 4 { bad += 1 }
            }
            r.tabUnplayable[part] = bad
        }
    }

    // MARK: - Report

    static func write(_ results: [CaseResult], to dir: URL, label: String) {
        func pct(_ x: Double) -> String { String(format: "%.0f%%", x * 100) }
        func avg(_ f: (CaseResult) -> Double) -> Double {
            results.isEmpty ? 0 : results.map(f).reduce(0, +) / Double(results.count)
        }
        var md = "# SlowFlowX evaluation – \(label)\n\n"
        md += "Generated \(ISO8601DateFormatter().string(from: Date())) on \(results.count) cases.\n\n"
        md += "| Case | Chords mix | Chords stems | Changes/min (truth) | Key | Tempo | Chart (mix), shift | Beat F | Bar 1 | Sections | Bass F | Lead F (P/R) | Rhythm F | Vocal F | Tuning guess (truth) | Tab lead / rhythm | Unplayable |\n"
        md += "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|\n"
        for r in results {
            if let e = r.error { md += "| \(r.name) | error: \(e) |\n"; continue }
            let tun = (r.tuningFound["rhythm"] ?? "-") + " (\(r.tuningTruth))"
            md += "| \(r.name) | \(pct(r.chordsMix)) | \(pct(r.chordsStems)) | "
            md += String(format: "%.0f (%.0f)", r.chordChangesPerMinute, r.truthChangesPerMinute) + " | "
            md += (r.keyCorrect ? "✅ " : "❌ ") + r.keyFound + " | "
            md += String(format: "%@ %.1f", r.tempoCorrect ? "✅" : "❌", r.tempoFound) + " | "
            md += pct(r.chordsChart) + " (\(r.chartShift))" + (r.chartSections.isEmpty ? "" : " " + r.chartSections) + " | "
            md += String(format: "%.2f", r.beatF) + " | "
            md += (r.downbeatCorrect ? "✅" : "❌") + " | " + r.sections
                + (r.sectionsTruth.isEmpty ? "" : (r.sections == r.sectionsTruth ? " ✅" : " ❌ (\(r.sectionsTruth))")) + " | "
            md += pct(r.notesF["bass"] ?? 0) + " | "
            md += pct(r.notesF["lead"] ?? 0) + " (" + pct(r.notesP["lead"] ?? 0) + "/" + pct(r.notesR["lead"] ?? 0) + ") "
                + (r.guitarSide["lead"] ?? "-") + "/" + (r.guitarSide["rhythm"] ?? "-") + " | "
            md += pct(r.notesF["rhythm"] ?? 0) + " | " + pct(r.notesF["vocal"] ?? 0) + " | " + tun + " | "
            md += pct(r.tabAgreement["lead"] ?? 0) + " / " + pct(r.tabAgreement["rhythm"] ?? 0) + " | "
            md += "\((r.tabUnplayable["lead"] ?? 0) + (r.tabUnplayable["rhythm"] ?? 0)) |\n"
        }
        let ok = results.filter { $0.error == nil }
        md += "\n## Averages\n\n"
        md += "| Metric | Value |\n|---|---|\n"
        md += "| Chords, full mix | \(pct(avg { $0.chordsMix })) |\n"
        md += "| Chords, with stems | \(pct(avg { $0.chordsStems })) |\n"
        md += "| Chords, chart on full mix | \(pct(avg { $0.chordsChart })) |\n"
        md += "| Uncertain flag (full mix): wrong time flagged / flagged time wrong / time flagged | \(pct(avg { $0.flagRecall })) / \(pct(avg { $0.flagPrecision })) / \(pct(avg { $0.flaggedShare })) |\n"
        md += "| Key correct | \(ok.filter(\.keyCorrect).count)/\(ok.count) |\n"
        md += "| Tempo correct (±4%) | \(ok.filter(\.tempoCorrect).count)/\(ok.count) |\n"
        md += "| Beat F | \(String(format: "%.2f", avg { $0.beatF })) |\n"
        md += "| Bar 1 correct | \(ok.filter(\.downbeatCorrect).count)/\(ok.count) |\n"
        for p in ["bass", "lead", "rhythm", "vocal"] {
            md += "| Notes F – \(p) | \(pct(avg { $0.notesF[p] ?? 0 })) |\n"
        }
        md += "| Tuning guess correct (rhythm) | \(ok.filter { $0.tuningFound["rhythm"] == $0.tuningTruth }.count)/\(ok.count) |\n"
        md += "| Tab agreement lead / rhythm | \(pct(avg { $0.tabAgreement["lead"] ?? 0 })) / \(pct(avg { $0.tabAgreement["rhythm"] ?? 0 })) |\n"
        try? md.write(to: dir.appendingPathComponent("report-\(label).md"), atomically: true, encoding: .utf8)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(results) {
            try? data.write(to: dir.appendingPathComponent("report-\(label).json"))
        }
        print(md)
    }
}
