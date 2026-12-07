import Foundation

/// A chord chart pasted by the player (Ultimate Guitar style: chord lines above lyric lines,
/// [Verse] / [Chorus] headers, "Capo 2", "Tuning: E♭"). The chart says *which* chords are
/// played and in which order; the audio says *when*. `ChordAnalyzer` aligns the two.
struct ChordChart: Codable, Hashable {
    struct Chord: Codable, Hashable {
        var root: Int                 // 0…11 as written (before capo/tuning)
        var quality: ChordQuality     // nearest quality the analyser can hear
        var suffix: String            // as written: "", "m", "7", "sus4", "add9", "5", …
        var bass: Int?                // slash chord bass note
        var section: Int              // index into `sections`
    }
    struct Section: Codable, Hashable {
        var name: String
        var firstChord: Int           // index into `chords` (== chords.count for an empty section)
        var chordCount: Int
    }

    var text: String
    var chords: [Chord] = []
    var sections: [Section] = []
    var capo = 0
    /// Semitones the guitar is tuned down (1 = E♭ tuning, 2 = D tuning), from the chart header.
    var tunedDown = 0

    /// Semitones from the written shapes to the sounding chords, from capo and tuning.
    var expectedShift: Int { ((capo - tunedDown) % 12 + 12) % 12 }

    var isEmpty: Bool { chords.isEmpty }

    var summary: String {
        var s = "\(chords.count) chords in \(sections.filter { $0.chordCount > 0 }.count) sections"
        if capo > 0 { s += " · capo \(capo)" }
        if tunedDown == 1 { s += " · E♭ tuning" } else if tunedDown > 1 { s += " · tuned down \(tunedDown)" }
        return s
    }

    // MARK: Parsing

    static func parse(_ text: String) -> ChordChart {
        var chart = ChordChart(text: text)
        let lower = text.lowercased()
        if let m = lower.range(of: #"capo[^0-9\n]{0,12}([0-9]{1,2})"#, options: .regularExpression) {
            chart.capo = Int(lower[m].filter(\.isNumber)) ?? 0
        }
        if lower.range(of: #"(half[ -]?step down|tuning:?\s*(e♭|eb|d#)|e♭ tuning|eb tuning|\b(eb|d#) ab db gb bb eb\b)"#,
                       options: .regularExpression) != nil {
            chart.tunedDown = 1
        } else if lower.range(of: #"(whole[ -]?step down|tuning:?\s*d standard|d standard)"#, options: .regularExpression) != nil {
            chart.tunedDown = 2
        }

        func baseName(_ n: String) -> String { n.lowercased().filter(\.isLetter) }
        // A part written without chords ("[Verse 2]" with lyrics only) is played like the
        // previous part of that name: its chords are copied, so the chart reads straight through.
        func fillEmptyLast() {
            guard let last = chart.sections.last, last.chordCount == 0, last.name != "Start",
                  let model = chart.sections.dropLast().last(where: { baseName($0.name) == baseName(last.name) && $0.chordCount > 0 })
            else { return }
            let idx = chart.sections.count - 1
            for k in model.firstChord..<(model.firstChord + model.chordCount) {
                var c = chart.chords[k]
                c.section = idx
                chart.chords.append(c)
            }
            chart.sections[idx].chordCount = model.chordCount
        }
        func openSection(_ name: String) {
            fillEmptyLast()
            if let last = chart.sections.last, last.chordCount == 0, last.name == "Start" { chart.sections.removeLast() }
            chart.sections.append(Section(name: name, firstChord: chart.chords.count, chordCount: 0))
        }
        openSection("Start")

        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            var body = line
            // "Intro: Am F C G" – a header and its chords on one line.
            if let colon = line.firstIndex(of: ":"), colon != line.index(before: line.endIndex),
               let name = sectionName(String(line[...colon])) {
                openSection(name)
                body = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            } else if let name = sectionName(line) {
                openSection(name); continue
            }
            guard let (tokens, repeats) = chordLine(body) else { continue }
            for _ in 0..<repeats {
                for t in tokens {
                    var c = t
                    c.section = chart.sections.count - 1
                    chart.chords.append(c)
                    chart.sections[chart.sections.count - 1].chordCount += 1
                }
            }
        }
        fillEmptyLast()
        return chart
    }

    /// "[Verse 1]", "Chorus:", "(Bridge)", "Intro" … → section name.
    private static func sectionName(_ line: String) -> String? {
        var s = line
        if s.hasPrefix("[") && s.hasSuffix("]") { s = String(s.dropFirst().dropLast()) }
        else if s.hasPrefix("(") && s.hasSuffix(")") { s = String(s.dropFirst().dropLast()) }
        else if s.hasSuffix(":") { s = String(s.dropLast()) }
        else if !(line.hasPrefix("[")) && line.split(separator: " ").count > 3 { return nil }
        s = s.trimmingCharacters(in: .whitespaces)
        let words = ["intro", "verse", "pre-chorus", "prechorus", "pre chorus", "chorus", "refrain", "bridge",
                     "solo", "outro", "interlude", "instrumental", "riff", "break", "coda", "hook", "ending", "post-chorus"]
        let l = s.lowercased()
        guard words.contains(where: { l.hasPrefix($0) }) || line.hasPrefix("[") else { return nil }
        // A bracketed line full of chords ("[Am] [F]") is not a header.
        if line.hasPrefix("["), chordLine(s) != nil { return nil }
        return s.isEmpty ? nil : s
    }

    /// A line made of chord names (plus bar lines, dashes and "x2"): its chords and repeat count.
    private static func chordLine(_ line: String) -> ([Chord], Int)? {
        let cleaned = line.replacingOccurrences(of: "|", with: " ")
            .replacingOccurrences(of: "[", with: " ").replacingOccurrences(of: "]", with: " ")
        var chords: [Chord] = []
        var repeats = 1
        var other = 0
        for tok in cleaned.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
            var t = String(tok)
            if ["-", "--", "/", "%", ".", "..", "...", "||:", ":||", "n.c.", "N.C.", "NC"].contains(t) { continue }
            let tl = t.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            if tl.range(of: #"^[x×]\s*[0-9]+$|^[0-9]+\s*[x×]$"#, options: .regularExpression) != nil {
                repeats = max(1, min(16, Int(tl.filter(\.isNumber)) ?? 1)); continue
            }
            t = t.trimmingCharacters(in: CharacterSet(charactersIn: "(),*"))
            if let c = parseChord(t) { chords.append(c) } else { other += 1 }
        }
        guard !chords.isEmpty, other <= chords.count / 3 else { return nil }
        return (chords, repeats)
    }

    private static let letters: [Character: Int] = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11]

    static func parseChord(_ s: String) -> Chord? {
        var rest = Substring(s)
        guard let first = rest.first, let base = letters[first] else { return nil }
        rest = rest.dropFirst()
        var root = base
        if let a = rest.first, "#♯b♭".contains(a) { root += (a == "#" || a == "♯") ? 1 : -1; rest = rest.dropFirst() }
        var bass: Int?
        if let slash = rest.firstIndex(of: "/") {
            let b = rest[rest.index(after: slash)...]
            guard let bl = b.first, let bv = letters[bl] else { return nil }
            var v = bv
            if b.count > 1, let a = b.dropFirst().first, "#♯b♭".contains(a) { v += (a == "#" || a == "♯") ? 1 : -1 }
            guard b.count <= 2 else { return nil }
            bass = (v + 12) % 12
            rest = rest[..<slash]
        }
        let suffix = String(rest)
        guard suffix.range(of: #"^(maj|min|m|M|dim|aug|sus|add|\+|°|ø|[0-9]|b|#|\(|\))*$"#, options: .regularExpression) != nil,
              suffix.count <= 8 else { return nil }
        let isMaj = suffix.hasPrefix("maj") || suffix.hasPrefix("M")
        let isMinor = !isMaj && (suffix.hasPrefix("m") || suffix.hasPrefix("min") || suffix.hasPrefix("dim") || suffix.contains("ø") || suffix.contains("°"))
        let hasSeventh = !isMaj && (suffix.contains("7") || suffix.contains("9") || suffix.contains("11") || suffix.contains("13"))
            && !suffix.contains("add")
        let quality: ChordQuality = isMinor ? (hasSeventh ? .minor7 : .minor) : (hasSeventh ? .dominant7 : .major)
        let display = suffix.replacingOccurrences(of: "min", with: "m")
        return Chord(root: (root + 12) % 12, quality: quality, suffix: display, bass: bass, section: 0)
    }
}
