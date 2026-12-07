import SwiftUI

/// Paste a chord chart (e.g. from a tab site). The chart's chords are placed on the audio.
struct ChordChartSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.appTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    let song: Song
    @State private var text = ""

    var body: some View {
        let parsed = ChordChart.parse(text)
        VStack(alignment: .leading, spacing: 12) {
            Text("Chord Chart").font(.title3.weight(.semibold))
            Text("Paste the chords of \(song.displayTitle) – chord lines above the lyrics, [Verse] / [Chorus] headers, “Capo 2” or “Tuning: E♭” are understood. SlowFlowX keeps the chart's chords and finds where each one is played.")
                .font(.system(size: 12))
                .foregroundStyle(theme.subtextColor)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(theme.elevatedColor))
                .frame(minWidth: 560, minHeight: 320)
            HStack {
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("Nothing pasted yet").foregroundStyle(theme.subtextColor)
                } else if parsed.isEmpty {
                    Label("No chords found in this text", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else {
                    Label(parsed.summary, systemImage: "checkmark.circle")
                        .foregroundStyle(theme.textColor)
                }
                Spacer()
                if song.chordChart != nil {
                    Button("Remove Chart") { model.removeChordChart(song.id); dismiss() }
                        .help("Go back to chords detected from the audio alone")
                }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Use Chart") { model.setChordChart(song.id, text: text); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(parsed.isEmpty)
            }
            .font(.system(size: 12))
        }
        .padding(20)
        .onAppear { text = song.chordChart?.text ?? "" }
    }
}
