import Foundation

// MARK: - Chords

enum ChordQuality: String, Codable, CaseIterable {
    case major, minor, dominant7, minor7, none

    var suffix: String {
        switch self {
        case .major: return ""
        case .minor: return "m"
        case .dominant7: return "7"
        case .minor7: return "m7"
        case .none: return ""
        }
    }

    /// Chord tones as semitone offsets from the root.
    var intervals: [Int] {
        switch self {
        case .major: return [0, 4, 7]
        case .minor: return [0, 3, 7]
        case .dominant7: return [0, 4, 7, 10]
        case .minor7: return [0, 3, 7, 10]
        case .none: return []
        }
    }

    /// Qualities used by the analyser (order matters: template index = qualityIndex * 12 + root).
    static let detectable: [ChordQuality] = [.major, .minor, .dominant7, .minor7]
}

enum ChordNaming {
    static let names = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]

    static let sharpNames = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]
    static let flatNames = ["C", "D♭", "D", "E♭", "E", "F", "G♭", "G", "A♭", "A", "B♭", "B"]

    static func noteName(_ pc: Int) -> String { names[((pc % 12) + 12) % 12] }

    static func spelled(_ pc: Int, sharps: Bool) -> String {
        (sharps ? sharpNames : flatNames)[((pc % 12) + 12) % 12]
    }

    /// Sharp keys spell accidentals with ♯ (G♯m in E major), flat keys with ♭ (B♭ in F major).
    static func keyUsesSharps(root: Int, minor: Bool) -> Bool {
        let major = ((minor ? root + 3 : root) % 12 + 12) % 12
        return ![5, 10, 3, 8, 1].contains(major)          // F, B♭, E♭, A♭, D♭ use flats
    }

    /// Spelling for chord names of the song on screen (set from its key, including transpose).
    /// nil = no key known: the neutral mix of ♯ and ♭ used before.
    nonisolated(unsafe) static var chordSpellingSharps: Bool?

    static func useSpelling(for analysis: SongAnalysis?, transpose: Int) {
        chordSpellingSharps = analysis.map { keyUsesSharps(root: $0.keyRoot + transpose, minor: $0.keyIsMinor) }
    }

    static func name(root: Int, quality: ChordQuality, transpose: Int = 0, suffix: String? = nil, bass: Int? = nil) -> String {
        guard root >= 0, quality != .none else { return "N.C." }
        let pc = root + transpose
        func spell(_ p: Int) -> String { chordSpellingSharps.map { spelled(p, sharps: $0) } ?? noteName(p) }
        var name = spell(pc) + (suffix ?? quality.suffix)
        if let b = bass, (b - root + 12) % 12 != 0 { name += "/" + spell(b + transpose) }
        return name
    }
}

struct ChordSegment: Codable, Hashable, Identifiable {
    var start: Double
    var end: Double
    var root: Int            // 0...11, -1 = no chord
    var quality: ChordQuality
    var confidence: Float
    /// Name as written in a pasted chord chart ("sus4", "add9") and slash bass; nil = detected.
    var suffix: String? = nil
    var bass: Int? = nil
    /// How sure the analysis is (0…1; < 0.5 means another chord fits about as well). nil = from
    /// a chart or set by hand.
    var certainty: Float? = nil
    /// The player changed this chord.
    var edited: Bool? = nil

    var isUncertain: Bool { (certainty ?? 1) < 0.55 && edited != true }

    var id: Double { start }
    var duration: Double { end - start }
    var isChord: Bool { root >= 0 && quality != .none }

    func name(transpose: Int = 0) -> String {
        ChordNaming.name(root: root, quality: quality, transpose: transpose, suffix: suffix, bass: bass)
    }

    func pitchClasses(transpose: Int = 0) -> [Int] {
        guard isChord else { return [] }
        return quality.intervals.map { (($0 + root + transpose) % 12 + 12) % 12 }
    }
}

struct SongAnalysis: Codable, Hashable {
    var chords: [ChordSegment]
    var keyRoot: Int
    var keyIsMinor: Bool
    var bpm: Double
    var peaks: [Float]
    var analyzedAt: Date
    var usedMetal: Bool
    /// True once the user set the tempo (tap / tempo menu / beat here) – never overwritten automatically.
    var tempoLocked: Bool? = nil
    /// Time of a downbeat (beat 1 of a bar, seconds), when known. Bars in every view count from it.
    var beatOffset: Double? = nil
    /// Parts of the song (Intro, A, B, …) on whole bars.
    var sections: [SongSection]? = nil
    /// Chords come from a pasted chart aligned to the audio; shift = semitones from the
    /// written shapes to the sounding chords (capo / tuning / chart in another key).
    var chordsFromChart: Bool? = nil
    var chartShift: Int? = nil
    /// Chords were read from the separated instrument stems (bass for the root).
    var chordsFromStems: Bool? = nil

    /// Root of the minor scale of the key (the relative minor in a major key).
    var minorScaleRoot: Int { keyIsMinor ? keyRoot : (keyRoot + 9) % 12 }

    func keyName(transpose: Int = 0) -> String {
        ChordNaming.spelled(keyRoot + transpose, sharps: ChordNaming.keyUsesSharps(root: keyRoot + transpose, minor: keyIsMinor))
            + (keyIsMinor ? " minor" : " major")
    }

    /// Index of the chord active at `time` (binary search).
    func chordIndex(at time: Double) -> Int? {
        guard !chords.isEmpty else { return nil }
        var lo = 0, hi = chords.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if chords[mid].start <= time { lo = mid } else { hi = mid - 1 }
        }
        return chords[lo].start <= time + 0.0001 ? lo : nil
    }

    /// The beat grid every view uses (bars count from `beatOffset`).
    var grid: RhythmGrid? {
        guard bpm > 30, let off = beatOffset else { return nil }
        return RhythmGrid(bpm: bpm, offset: off)
    }

    /// Recompute the sections after the chords or the bar lines changed.
    mutating func refreshSections() {
        if chordsFromChart == true, sections?.isEmpty == false { return }   // named by the chart
        guard let off = beatOffset, bpm > 30 else { sections = nil; return }
        sections = SongStructure.sections(chords: chords, bpm: bpm, downbeat: off,
                                          duration: chords.last?.end ?? 0)
    }

    func section(at time: Double) -> SongSection? {
        sections?.last { $0.start <= time + 0.001 && time < $0.end }
    }

    var uniqueChordCount: Int {
        Set(chords.filter(\.isChord).map { "\($0.root)-\($0.quality.rawValue)" }).count
    }
}

// MARK: - Lyrics

enum LyricsSource: String, Codable {
    case synced, plain, transcription, instrumental, notFound

    var label: String {
        switch self {
        case .synced: return "Synced · LRCLIB"
        case .plain: return "Unsynced · LRCLIB"
        case .transcription: return "Auto-transcribed"
        case .instrumental: return "Instrumental"
        case .notFound: return "Not found"
        }
    }
}

struct LyricLine: Codable, Hashable, Identifiable {
    var id: Int
    var time: Double?
    var text: String
}

struct Lyrics: Codable, Hashable {
    var lines: [LyricLine]
    var source: LyricsSource
    var matchedArtist: String?
    var matchedTitle: String?
    /// Plain lyrics whose line times were estimated from where the vocals are (not exact).
    var estimated: Bool? = nil

    var isSynced: Bool { source == .synced || source == .transcription }
    /// Lines have times (real or estimated), so the view can follow the song.
    var hasTiming: Bool { isSynced || (estimated == true && lines.contains { $0.time != nil }) }
    var badgeLabel: String { source == .plain && estimated == true ? "Timing estimated · LRCLIB" : source.label }

    func lineIndex(at time: Double) -> Int? {
        guard hasTiming else { return nil }
        var result: Int?
        for (i, line) in lines.enumerated() {
            guard let t = line.time else { continue }
            if t <= time + 0.05 { result = i } else { break }
        }
        return result
    }
}

// MARK: - Song

struct Song: Identifiable, Codable, Hashable {
    var id: String               // YouTube video id
    var title: String
    var artist: String?
    var track: String?
    var uploader: String?
    var duration: Double
    var thumbnailURL: URL?
    var sourceURL: String
    var audioFileName: String
    var addedAt: Date
    var analysis: SongAnalysis?
    var lyrics: Lyrics?
    /// Transcribed melody tracks keyed by `MelodySource.rawValue`.
    var melodies: [String: MelodyTrack]? = nil
    /// Separated stems (vocals, drums, bass, …), if created.
    var stems: StemSet? = nil
    /// Chord chart pasted by the player; when set, chords are aligned to it.
    var chordChart: ChordChart? = nil

    var audioURL: URL { LibraryPaths.audio.appendingPathComponent(audioFileName) }
    var displayArtist: String { artist ?? uploader ?? "Unknown artist" }
    var displayTitle: String { track ?? title }
}

// MARK: - Persistence

enum LibraryPaths {
    static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SlowFlowX", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    static var audio: URL {
        let dir = root.appendingPathComponent("Audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var libraryFile: URL { root.appendingPathComponent("library.json") }
}

enum LibraryStore {
    static func load() -> [Song] {
        guard let data = try? Data(contentsOf: LibraryPaths.libraryFile) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([Song].self, from: data)) ?? []
    }

    static func save(_ songs: [Song]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(songs) else { return }
        try? data.write(to: LibraryPaths.libraryFile, options: .atomic)
    }
}

// MARK: - Helpers

func formatTime(_ t: Double) -> String {
    guard t.isFinite, t >= 0 else { return "0:00" }
    let total = Int(t.rounded(.down))
    let h = total / 3600, m = (total % 3600) / 60, s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}
