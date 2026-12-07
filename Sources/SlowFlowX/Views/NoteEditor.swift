import SwiftUI

/// Popover for one tab note: play it on another string, or delete it (a wrong note).
struct NoteEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.appTheme) private var theme
    let song: Song
    let track: MelodyTrack
    let index: Int
    let transpose: Int
    let done: () -> Void

    var body: some View {
        let note = track.notes[index]
        let instrument = track.instrument
        let pitch = note.midi + transpose
        let chosen = track.stringChoices?[note.id]
        let names = instrument.stringNames
        // strings (and frets) this pitch can be played on
        let options: [(string: Int, fret: Int)] = Array(instrument.tuning.indices.compactMap { s -> (string: Int, fret: Int)? in
            let f = pitch - instrument.tuning[s]
            return f >= 0 && f <= instrument.maxFret ? (s, f) : nil
        }.reversed())

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(ChordNaming.noteName(pitch) + "\(pitch / 12 - 1)")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                Text("at \(formatTime(note.start))").foregroundStyle(theme.subtextColor)
                Spacer()
                if note.confidence < MelodyPanel.weakNote {
                    Label("faint", systemImage: "questionmark.circle")
                        .font(.system(size: 11)).foregroundStyle(.orange)
                        .help("The transcription heard this note only faintly – it may not be played at all")
                }
            }
            Text("Play on").font(.system(size: 11, weight: .semibold)).foregroundStyle(theme.subtextColor)
            HStack(spacing: 4) {
                Button("Auto") { model.setNoteString(song.id, source: track.source, index: index, string: nil); done() }
                    .buttonStyle(GhostButtonStyle(active: chosen == nil))
                    .help("Let SlowFlowX choose the fingering")
                ForEach(options, id: \.string) { o in
                    Button("\(names[o.string]) \(o.fret)") {
                        model.setNoteString(song.id, source: track.source, index: index, string: o.string); done()
                    }
                    .buttonStyle(GhostButtonStyle(active: chosen == o.string))
                    .help("String \(names[o.string]), fret \(o.fret)")
                }
            }
            .font(.system(size: 11))
            Divider()
            HStack {
                Button(role: .destructive) {
                    model.deleteNote(song.id, source: track.source, index: index); done()
                } label: { Label("Delete note", systemImage: "trash") }
                .help("Remove a note that isn't really played")
                Spacer()
                Text("Changes are lost if you transcribe the part again")
                    .font(.system(size: 9.5)).foregroundStyle(theme.subtextColor)
            }
        }
        .padding(14)
        .frame(width: 330)
    }
}
