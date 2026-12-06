import SwiftUI

struct LyricsPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.appTheme) private var theme
    let song: Song
    @State private var showSearch = false

    var body: some View {
        let player = model.player
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Lyrics", icon: "text.quote") {
                if let lyrics = song.lyrics, lyrics.source != .notFound {
                    Badge(text: lyrics.badgeLabel)
                        .help(lyrics.estimated == true
                              ? "These lyrics have no timestamps; line times are estimated from where the vocals are. Separate stems for better timing, or click a line to jump."
                              : "")
                }
                Button {
                    showSearch = true
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(IconButtonStyle(size: 24))
                .help("Search lyrics manually")
                .popover(isPresented: $showSearch, arrowEdge: .bottom) {
                    LyricsSearchPopover(song: song) { artist, title in
                        showSearch = false
                        model.fetchLyrics(song.id, artist: artist, title: title)
                    }
                }
            }

            if model.lyricsLoading.contains(song.id) {
                Spacer()
                HStack { Spacer(); ProgressView("Looking for lyrics…"); Spacer() }
                Spacer()
            } else if let lyrics = song.lyrics, !lyrics.lines.isEmpty {
                LyricsScroller(lyrics: lyrics,
                               chords: song.analysis?.chords ?? [],
                               time: player.currentTime,
                               transpose: player.pitchSemitones,
                               onSeek: { player.seek(to: $0) })
                    .frame(minHeight: 0, maxHeight: .infinity)
            } else if song.lyrics?.source == .instrumental {
                placeholder(icon: "guitars", title: "Instrumental", text: "This track has no vocals.")
            } else if song.lyrics != nil {
                VStack(spacing: 14) {
                    Spacer()
                    placeholder(icon: "text.magnifyingglass", title: "No lyrics found",
                                text: "Try a manual search with the exact artist and title,\nor transcribe the vocals on-device (approximate).")
                    HStack(spacing: 10) {
                        Button("Search…") { showSearch = true }.buttonStyle(GhostButtonStyle())
                        Button("Transcribe from Audio") { model.transcribeLyrics(song.id) }
                            .buttonStyle(PrimaryButtonStyle())
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                Spacer()
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .card()
        .onAppear { model.estimateLyricsTiming(song.id) }
        .onChange(of: song.id) { _, newID in model.estimateLyricsTiming(newID) }
    }

    private func placeholder(icon: String, title: String, text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 26))
                .foregroundStyle(theme.subtextColor.opacity(0.7))
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(theme.textColor)
            Text(text)
                .font(.system(size: 12))
                .multilineTextAlignment(.center)
                .foregroundStyle(theme.subtextColor)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct LyricsScroller: View {
    @Environment(\.appTheme) private var theme
    let lyrics: Lyrics
    let chords: [ChordSegment]
    let time: Double
    let transpose: Int
    let onSeek: (Double) -> Void

    var body: some View {
        let current = lyrics.lineIndex(at: time)
        ScrollViewReader { proxy in
            ScrollView {
                // Plain VStack: scrollTo is unreliable with lazy rows that haven't been laid out yet.
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(lyrics.lines) { line in
                        LyricRow(line: line,
                                 sheet: chordSheet(for: line),
                                 state: rowState(line.id, current: current),
                                 synced: lyrics.hasTiming)
                            .id(line.id)
                            .onTapGesture { if let t = line.time { onSeek(t) } }
                    }
                }
                .padding(.vertical, 40)
                .padding(.horizontal, 4)
            }
            .mask(
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.08),
                                       .init(color: .black, location: 0.92), .init(color: .clear, location: 1)],
                               startPoint: .top, endPoint: .bottom)
            )
            .onChange(of: current) { _, newValue in
                guard let newValue else { return }
                withAnimation(.easeInOut(duration: 0.35)) { proxy.scrollTo(newValue, anchor: .center) }
            }
            .onChange(of: lyrics.hasTiming) { _, _ in
                if let current { proxy.scrollTo(current, anchor: .center) }
            }
            .onAppear {
                // Opening the panel mid-song: jump straight to the current line.
                if let current {
                    DispatchQueue.main.async { proxy.scrollTo(current, anchor: .center) }
                }
            }
        }
    }

    private func rowState(_ id: Int, current: Int?) -> LyricRow.RowState {
        guard let current else { return .upcoming }
        if id == current { return .current }
        return id < current ? .past : .upcoming
    }

    /// Lays the chords out like a chord sheet: each chord above the word where it changes.
    /// LRCLIB only times whole lines, so the words are spread over the sung part of the line by
    /// syllable count; chords played after the singing (fills, instrumental bars) are listed
    /// after the line instead of being drawn over words that aren't sung then.
    private func chordSheet(for line: LyricLine) -> ChordSheetLine {
        let words = line.text.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        var out = words.map { ChordSheetLine.Word(text: $0, chords: []) }
        guard let start = line.time, !chords.isEmpty else { return ChordSheetLine(words: out, after: []) }
        let next = lyrics.lines.first(where: { ($0.time ?? -1) > start })?.time ?? (start + 6)

        // When each word is sung: syllable-weighted over the sung length of the line
        // (about 0.3 s per syllable, never past the next line).
        let syllables = words.map { ChordSheetLine.syllableCount($0) }
        let total = max(1, syllables.reduce(0, +))
        let sungLength = min(next - start, max(1.0, Double(total) * 0.3 + 0.5))
        let sungEnd = start + sungLength
        var wordStart: [Double] = []
        var acc = 0
        for n in syllables {
            wordStart.append(start + Double(acc) / Double(total) * sungLength)
            acc += n
        }

        var after: [String] = []
        var last: String?
        for seg in chords where seg.isChord && seg.end > start + 0.1 && seg.start < next - 0.1 {
            let name = seg.name(transpose: transpose)
            if name == last { continue }            // the same chord continuing
            last = name
            let t = max(seg.start, start)            // a chord carried over from before sits on the first word
            if !out.isEmpty && t < sungEnd - 0.05 {
                // players change a moment before the syllable, so allow a small lead
                let idx = wordStart.lastIndex { $0 <= t + 0.12 } ?? 0
                if out[idx].chords.last != name { out[idx].chords.append(name) }
            } else {
                after.append(name)
            }
        }
        return ChordSheetLine(words: out, after: after)
    }
}

/// One lyric line with its chords attached to words.
struct ChordSheetLine {
    struct Word: Hashable {
        var text: String
        var chords: [String]
    }
    var words: [Word]
    /// Chords played after the sung part of the line (until the next line).
    var after: [String]

    var hasChords: Bool { !after.isEmpty || words.contains { !$0.chords.isEmpty } }

    /// Rough syllable count: groups of vowels (works for English and German lyrics).
    static func syllableCount(_ word: String) -> Int {
        let vowels = Set("aeiouyäöüàáâèéêìíîòóôùúûAEIOUYÄÖÜÀÁÂÈÉÊÌÍÎÒÓÔÙÚÛ")
        var count = 0, inVowel = false
        for ch in word {
            let v = vowels.contains(ch)
            if v && !inVowel { count += 1 }
            inVowel = v
        }
        let lower = word.lowercased()
        if count > 1 && lower.hasSuffix("e") && !lower.hasSuffix("le") { count -= 1 }   // silent e
        return max(1, count)
    }
}

/// Lays out words left to right and wraps them like text.
struct WordFlowLayout: Layout {
    var spacing: CGFloat = 5
    var lineSpacing: CGFloat = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > maxW { y += rowH + lineSpacing; x = 0; rowH = 0 }
            widest = max(widest, x + s.width)
            x += s.width + spacing
            rowH = max(rowH, s.height)
        }
        return CGSize(width: min(widest, maxW), height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + s.width > bounds.maxX { y += rowH + lineSpacing; x = bounds.minX; rowH = 0 }
            v.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(s))
            x += s.width + spacing
            rowH = max(rowH, s.height)
        }
    }
}

private struct LyricRow: View {
    enum RowState { case past, current, upcoming }
    @Environment(\.appTheme) private var theme
    let line: LyricLine
    let sheet: ChordSheetLine
    let state: RowState
    let synced: Bool

    private var fontSize: CGFloat { state == .current ? 19 : 15 }
    private var chordColor: Color {
        state == .current ? theme.accent2Color : theme.accentColor.opacity(state == .past ? 0.5 : 0.85)
    }

    var body: some View {
        Group {
            if sheet.words.isEmpty {
                // instrumental line: just the chords
                VStack(alignment: .leading, spacing: 3) {
                    if !sheet.after.isEmpty { chordText(sheet.after.joined(separator: "  ")) }
                    wordText("♪")
                }
            } else {
                WordFlowLayout(spacing: fontSize * 0.3, lineSpacing: 4) {
                    ForEach(Array(sheet.words.enumerated()), id: \.offset) { _, w in
                        VStack(alignment: .leading, spacing: 1) {
                            if sheet.hasChords {
                                // keep the chord row even for words without a chord so all words line up
                                chordText(w.chords.isEmpty ? " " : w.chords.joined(separator: " "))
                            }
                            wordText(w.text)
                        }
                    }
                    if !sheet.after.isEmpty {
                        VStack(alignment: .leading, spacing: 1) {
                            chordText(sheet.after.joined(separator: "  "))
                            Text("(instr.)")
                                .font(.system(size: fontSize * 0.7, weight: .medium, design: .rounded))
                                .foregroundStyle(theme.subtextColor.opacity(0.6))
                        }
                        .help("Chords played after the sung part of this line")
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(state == .current ? theme.accentColor.opacity(0.10) : Color.clear)
        )
        .contentShape(Rectangle())
        .animation(.easeOut(duration: 0.2), value: state)
    }

    private func chordText(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 11.5, weight: .bold, design: .rounded))
            .foregroundStyle(chordColor)
            .fixedSize()
    }

    private func wordText(_ s: String) -> some View {
        Text(s)
            .font(.system(size: fontSize, weight: state == .current ? .bold : .medium, design: .rounded))
            .foregroundStyle(color)
            .fixedSize()
    }

    private var color: Color {
        guard synced else { return theme.textColor }
        switch state {
        case .current: return theme.textColor
        case .past: return theme.subtextColor.opacity(0.55)
        case .upcoming: return theme.subtextColor
        }
    }
}

private struct LyricsSearchPopover: View {
    @Environment(\.appTheme) private var theme
    let song: Song
    let onSearch: (String, String) -> Void
    @State private var artist = ""
    @State private var title = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Search lyrics")
                .font(.system(size: 13, weight: .semibold))
            TextField("Artist", text: $artist)
                .textFieldStyle(.roundedBorder)
            TextField("Title", text: $title)
                .textFieldStyle(.roundedBorder)
                .onSubmit { onSearch(artist, title) }
            HStack {
                Text("Powered by LRCLIB")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Search") { onSearch(artist, title) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(14)
        .frame(width: 300)
        .onAppear {
            let q = LyricsService.query(for: song)
            artist = q.artist ?? ""
            title = q.title
        }
    }
}
