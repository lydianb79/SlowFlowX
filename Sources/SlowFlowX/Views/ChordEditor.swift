import SwiftUI

/// Popover to correct one chord: pick the root and quality, split it on the playhead's beat,
/// or join it with the next chord. Edits are kept when the song is analysed again.
struct ChordEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.appTheme) private var theme
    let song: Song
    let index: Int
    let segment: ChordSegment
    let transpose: Int
    let done: () -> Void

    @State private var root = 0
    @State private var quality: ChordQuality = .major

    private let qualities: [(ChordQuality, String)] = [(.major, "Major"), (.minor, "Minor"), (.dominant7, "7"),
                                                       (.minor7, "m7"), (.none, "N.C.")]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Chord at \(formatTime(segment.start))").font(.headline)
                Spacer()
                if segment.isUncertain {
                    Label("unsure", systemImage: "questionmark.circle")
                        .font(.system(size: 11)).foregroundStyle(.orange)
                        .help("Another chord fits the audio almost as well – worth a listen")
                }
            }
            // Roots, shown as they sound (with the current transpose).
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(40), spacing: 4), count: 6), spacing: 4) {
                ForEach(0..<12, id: \.self) { pc in
                    let shown = (pc + transpose + 12) % 12
                    Button(ChordNaming.name(root: pc, quality: .major, transpose: transpose)) { root = pc }
                        .buttonStyle(GhostButtonStyle(active: root == pc && quality != .none))
                        .help("Root \(ChordNaming.noteName(shown))")
                }
            }
            Picker("", selection: $quality) {
                ForEach(qualities, id: \.0) { q in Text(q.1).tag(q.0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            HStack {
                Text(quality == .none ? "N.C." : ChordNaming.name(root: root, quality: quality, transpose: transpose))
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(theme.accentColor)
                Spacer()
                Button {
                    model.setChord(song.id, index: index, root: quality == .none ? -1 : root, quality: quality)
                    done()
                } label: { Text("Apply") }
                .keyboardShortcut(.defaultAction)
            }
            Divider()
            HStack(spacing: 8) {
                Button {
                    model.splitChord(song.id, at: model.player.currentTime); done()
                } label: { Label("Split at playhead", systemImage: "scissors") }
                .disabled(!(segment.start..<segment.end).contains(model.player.currentTime))
                .help("Cut this chord in two on the beat nearest the playhead (place the playhead inside the chord)")
                Button {
                    model.mergeChordWithNext(song.id, index: index); done()
                } label: { Label("Join with next", systemImage: "arrow.right.to.line") }
                .disabled(index + 1 >= (song.analysis?.chords.count ?? 0))
            }
            .buttonStyle(GhostButtonStyle())
            .font(.system(size: 11))
        }
        .padding(14)
        .frame(width: 300)
        .onAppear {
            root = segment.root >= 0 ? segment.root : 0
            quality = segment.isChord ? segment.quality : .none
        }
    }
}
