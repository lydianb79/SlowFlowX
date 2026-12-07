import Foundation

/// Hand corrections of the chord list. Edited chords are marked and survive a re-analysis.
enum ChordEditing {
    static func set(_ chords: inout [ChordSegment], index: Int, root: Int, quality: ChordQuality) {
        guard chords.indices.contains(index) else { return }
        var c = chords[index]
        c.root = quality == .none ? -1 : root
        c.quality = root < 0 ? .none : quality
        c.suffix = nil
        c.bass = nil
        c.certainty = nil
        c.confidence = 1
        c.edited = true
        chords[index] = c
        joinEqualNeighbours(&chords)
    }

    static func split(_ chords: inout [ChordSegment], at time: Double, grid: RhythmGrid?) {
        guard let i = chords.lastIndex(where: { $0.start <= time && time < $0.end }) else { return }
        var t = time
        if let g = grid {   // on the nearest beat
            let beats = ((time - g.offset) / g.beat).rounded()
            t = g.offset + beats * g.beat
        }
        let c = chords[i]
        guard t - c.start > 0.15, c.end - t > 0.15 else { return }
        var first = c, second = c
        first.end = t
        second.start = t
        first.edited = true; second.edited = true
        chords[i] = first
        chords.insert(second, at: i + 1)
    }

    static func mergeWithNext(_ chords: inout [ChordSegment], index: Int) {
        guard chords.indices.contains(index), chords.indices.contains(index + 1) else { return }
        chords[index].end = chords[index + 1].end
        chords[index].edited = true
        chords.remove(at: index + 1)
    }

    /// New analysis results with the player's edited chords laid over them.
    static func keepEdits(from old: [ChordSegment], in new: [ChordSegment]) -> [ChordSegment] {
        let edits = old.filter { $0.edited == true }
        guard !edits.isEmpty else { return new }
        var out: [ChordSegment] = []
        for seg in new {
            // cut the new segment around every edited range
            var pieces = [seg]
            for e in edits {
                pieces = pieces.flatMap { p -> [ChordSegment] in
                    guard p.end > e.start && p.start < e.end else { return [p] }
                    var parts: [ChordSegment] = []
                    if p.start < e.start { var a = p; a.end = e.start; parts.append(a) }
                    if p.end > e.end { var b = p; b.start = e.end; parts.append(b) }
                    return parts
                }
            }
            out += pieces.filter { $0.end - $0.start > 0.05 }
        }
        out += edits
        out.sort { $0.start < $1.start }
        joinEqualNeighbours(&out)
        return out
    }

    static func joinEqualNeighbours(_ chords: inout [ChordSegment]) {
        var out: [ChordSegment] = []
        for c in chords {
            if var last = out.last, last.root == c.root, last.quality == c.quality, last.suffix == c.suffix,
               last.bass == c.bass, abs(last.end - c.start) < 0.01 {
                last.end = c.end
                last.edited = (last.edited ?? false) || (c.edited ?? false) ? true : nil
                out[out.count - 1] = last
            } else {
                out.append(c)
            }
        }
        chords = out
    }
}
