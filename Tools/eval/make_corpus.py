#!/usr/bin/env python3
"""
Synthetic evaluation corpus for SlowFlowX with exact ground truth.

Every case is a short song with separated stems (like Demucs output) and a full mix, plus the
truth for everything the app analyses: chords (per beat), beats, key, tempo, tuning (reference
offset in cents and guitar tuning), and the notes of each part – guitar notes with string/fret.

The songs are synthetic (additive plucked strings, organ-like keys, noise drums, a sung-like
vowel tone), so absolute accuracy here is an upper bound for real recordings. The point is to
catch gross errors (wrong key, chords flickering, C#m read as E, bass bleed in guitar parts,
impossible tunings) and to measure every change against the same numbers.

Usage: python3 make_corpus.py OUTDIR            (needs numpy only)
"""
import json, os, sys, math, wave
import numpy as np

SR = 22050
rng = np.random.default_rng(1234)

NOTE = {'C': 0, 'C#': 1, 'Db': 1, 'D': 2, 'D#': 3, 'Eb': 3, 'E': 4, 'F': 5, 'F#': 6, 'Gb': 6,
        'G': 7, 'G#': 8, 'Ab': 8, 'A': 9, 'A#': 10, 'Bb': 10, 'B': 11}
PC_NAME = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B']
TUNINGS = {'std': [40, 45, 50, 55, 59, 64], 'eb': [39, 44, 49, 54, 58, 63], 'dropd': [38, 45, 50, 55, 59, 64]}

def parse_chord(c):
    r = c[:2] if len(c) > 1 and c[1] in '#b' else c[:1]
    return NOTE[r], ('min' if c[len(r):] == 'm' else 'maj')

def chord_pcs(root, q):
    return [root % 12, (root + (3 if q == 'min' else 4)) % 12, (root + 7) % 12]

def hz(midi, cents=0.0):
    return 440.0 * 2 ** ((midi - 69) / 12 + cents / 1200)

# ---------------------------------------------------------------- instruments

def pluck(f, dur, bright=1.0, decay=1.6, n_harm=10):
    """Plucked string: harmonics with faster decay for higher partials and a short noise attack."""
    n = max(1, int(dur * SR))
    t = np.arange(n) / SR
    out = np.zeros(n)
    for k in range(1, n_harm + 1):
        fk = f * k * (1 + 0.0004 * k * k)          # slight inharmonicity
        if fk > SR / 2.2: break
        amp = (bright ** (k - 1)) / k
        out += amp * np.sin(2 * np.pi * fk * t + rng.uniform(0, 6.28)) * np.exp(-t * decay * (1 + 0.35 * k))
    att = min(n, int(0.004 * SR))
    out[:att] += rng.normal(0, 0.15, att) * np.linspace(1, 0, att)
    rel = min(n, int(0.03 * SR))
    out[-rel:] *= np.linspace(1, 0, rel)
    return out

def organ(f, dur):
    n = max(1, int(dur * SR)); t = np.arange(n) / SR
    out = sum(a * np.sin(2 * np.pi * f * k * t) for k, a in [(1, 1), (2, .45), (3, .25), (4, .12)])
    env = np.minimum(1, t / 0.02) * np.minimum(1, (dur - t) / 0.05).clip(0, 1)
    return out * env

def voice(f, dur):
    n = max(1, int(dur * SR)); t = np.arange(n) / SR
    vib = 1 + 0.006 * np.sin(2 * np.pi * 5.5 * t) * np.minimum(1, t / 0.3)
    ph = 2 * np.pi * f * np.cumsum(vib) / SR
    out = sum(a * np.sin(k * ph) for k, a in [(1, 1), (2, .5), (3, .35), (4, .15), (5, .1)])
    env = np.minimum(1, t / 0.04) * np.minimum(1, (dur - t) / 0.06).clip(0, 1)
    return out * env

def drum(kind, dur=0.25):
    n = int(dur * SR); t = np.arange(n) / SR
    if kind == 'kick':
        f = 110 * np.exp(-t * 25) + 45
        return np.sin(2 * np.pi * np.cumsum(f) / SR) * np.exp(-t * 18)
    if kind == 'snare':
        return (rng.normal(0, 1, n) * 0.7 + np.sin(2 * np.pi * 190 * t) * 0.5) * np.exp(-t * 22)
    return rng.normal(0, 1, n) * np.exp(-t * 60) * 0.35            # hat

def add(buf, x, start):
    i = int(start * SR)
    if i >= len(buf): return
    j = min(len(buf), i + len(x))
    buf[i:j] += x[:j - i]

# ---------------------------------------------------------------- guitar voicings

OPEN_SHAPES = {   # standard-tuning open chords (fret per string low E..high e, None = muted)
    ('E', 'maj'): [0, 2, 2, 1, 0, 0], ('A', 'maj'): [None, 0, 2, 2, 2, 0], ('D', 'maj'): [None, None, 0, 2, 3, 2],
    ('G', 'maj'): [3, 2, 0, 0, 0, 3], ('C', 'maj'): [None, 3, 2, 0, 1, 0], ('E', 'min'): [0, 2, 2, 0, 0, 0],
    ('A', 'min'): [None, 0, 2, 2, 1, 0], ('D', 'min'): [None, None, 0, 2, 3, 1],
}

def guitar_voicing(root, q, tuning):
    """The shape a guitarist would play: an open chord if there is one, otherwise an E- or
    A-shape barre chord, whichever sits lower on the neck. Tunings are handled as shapes:
    in Eb tuning an 'Am shape' sounds G#m; in Drop D the low string moves up two frets."""
    std = TUNINGS['std']
    shift = std[1] - tuning[1]                     # semitones the upper strings are tuned down
    shape_root = (root + shift) % 12              # chord name of the shape
    name = PC_NAME[shape_root]
    shape = OPEN_SHAPES.get((name, q))
    if shape is None:
        r_e = (shape_root - std[0]) % 12 or 12    # barre fret on the low E string
        r_a = (shape_root - std[1]) % 12 or 12    # barre fret on the A string
        e_shape = [r_e, r_e + 2, r_e + 2, r_e + (1 if q == 'maj' else 0), r_e, r_e]
        a_shape = [None, r_a, r_a + 2, r_a + 2, r_a + (2 if q == 'maj' else 1), r_a]
        shape = e_shape if r_e <= r_a else a_shape
    shape = list(shape)
    if tuning[0] != std[0] - shift and shape[0] is not None:   # drop tuning: low string differs
        f = shape[0] + (std[0] - shift - tuning[0])
        frs = [x for x in shape[1:] if x]
        shape[0] = f if (not frs or max(frs + [f]) - min(frs + [f]) <= 3) else None
    return {s: f for s, f in enumerate(shape) if f is not None}

def pos_for(midi, tuning, hand):
    """String/fret for a single note near the hand position (ground-truth fingering for leads)."""
    best = None
    for s in range(6):
        f = midi - tuning[s]
        if 0 <= f <= 20:
            cost = abs(f - hand) if f > 0 else 2
            if best is None or cost < best[0]: best = (cost, s, f)
    return None if best is None else (best[1], best[2])

# ---------------------------------------------------------------- cases

CASES = [
    # name, key, minor, bpm, progression (chord, beats), guitar tuning, cents, options
    ('E_major_I_V_vi_IV', 'E', False, 119, [('E', 4), ('B', 4), ('C#m', 4), ('A', 4)], 'std', 0, {}),
    ('E_major_no_bass_verse', 'E', False, 119, [('E', 4), ('B', 4), ('C#m', 4), ('A', 4)], 'std', 0, {'bass_from_bar': 8}),
    ('C_major_pop', 'C', False, 100, [('C', 4), ('G', 4), ('Am', 4), ('F', 4)], 'std', 0, {}),
    # Like "Don't Cry": Am Dm G C shapes in Eb tuning, sounding G#m C#m F# B
    ('Gsharp_minor_Eb_shapes', 'G#m', True, 124, [('G#m', 4), ('C#m', 4), ('F#', 4), ('B', 4)], 'eb', 0, {}),
    ('G_major_two_beat_changes', 'G', False, 128, [('G', 2), ('D', 2), ('Em', 4), ('C', 2), ('D', 2), ('G', 4)], 'std', 0, {}),
    ('D_major_dropD_riff', 'D', False, 140, [('D', 4), ('C', 4), ('G', 4), ('D', 4)], 'dropd', 0, {'lead_low': True, 'power': True}),
    ('F_major_detuned_-30c', 'F', False, 96, [('F', 4), ('Dm', 4), ('Bb', 4), ('C', 4)], 'std', -30, {}),
    ('B_minor_slow', 'Bm', True, 72, [('Bm', 4), ('G', 4), ('D', 4), ('A', 4)], 'std', 0, {}),
    ('E_minor_fast_rock', 'Em', True, 160, [('Em', 4), ('C', 4), ('D', 4), ('Em', 4)], 'std', 0, {}),
    ('Ab_major_flat_key', 'Ab', False, 110, [('Ab', 4), ('Eb', 4), ('Fm', 4), ('Db', 4)], 'std', 0, {}),
    # A song with a form: the progression comes from the parts (bars per part in 'form').
    ('C_major_song_form', 'C', False, 104, None, 'std', 0, {'form': [
        ('Intro', [('Am', 8), ('F', 8)], 4),
        ('A', [('C', 4), ('G', 4), ('Am', 4), ('F', 4)], 8),
        ('B', [('F', 4), ('G', 4), ('C', 4), ('Am', 4)], 8),
        ('A', [('C', 4), ('G', 4), ('Am', 4), ('F', 4)], 8),
        ('B', [('F', 4), ('G', 4), ('C', 4), ('Am', 4)], 8),
        ('Outro', [('C', 16)], 4)]}),
    # Double-tracked rhythm guitar left and right, lead in the middle (classic rock production).
    ('A_minor_double_tracked', 'Am', True, 116, [('Am', 4), ('G', 4), ('F', 4), ('E', 4)], 'std', 0, {'double_rhythm': True}),
]

def write_wav(path, x, stereo=False):
    x = np.asarray(x, dtype=np.float64)
    pk = np.max(np.abs(x)) or 1.0
    x = (x / pk * 0.89 * 32767).astype('<i2')
    with wave.open(path, 'wb') as w:
        w.setnchannels(2 if stereo else 1); w.setsampwidth(2); w.setframerate(SR)
        w.writeframes(x.T.copy().tobytes() if stereo else x.tobytes())

def make(case, outdir, bars=16):
    name, key, minor, bpm, prog, tun, cents, opt = case
    form = opt.get('form')
    if form:
        prog = []
        for _, part, nbars in form:
            beats_left = nbars * 4
            while beats_left > 0:
                for c, nb in part:
                    if beats_left <= 0: break
                    prog.append((c, min(nb, beats_left))); beats_left -= nb
        bars = sum(n for _, _, n in form)
    tuning = TUNINGS[tun]
    beat = 60.0 / bpm
    offset = 0.5                                     # first downbeat
    prog_beats = sum(b for _, b in prog)
    total_beats = bars * 4
    dur = offset + total_beats * beat + 2.0
    N = int(dur * SR)
    stems = {k: np.zeros(N) for k in ['bass', 'keys', 'drums', 'vocals']}
    gL = np.zeros(N); gR = np.zeros(N)              # rhythm left, lead right (stereo guitar stem)
    gL2 = np.zeros(N)                                # second rhythm take (double-tracked songs)
    double = opt.get('double_rhythm', False)
    notes = {'bass': [], 'rhythm': [], 'lead': [], 'vocal': []}
    chords = []
    t_beat = 0
    i = 0
    bass_from = opt.get('bass_from_bar', 0) * 4
    while t_beat < total_beats:
        c, nb = prog[i % len(prog)]; i += 1
        nb = min(nb, total_beats - t_beat)
        root, q = parse_chord(c)
        start = offset + t_beat * beat; end = start + nb * beat
        chords.append((start, end, PC_NAME[root % 12] + (':min' if q == 'min' else ':maj')))
        pcs = chord_pcs(root, q)
        # keys: sustained triad around C4..C5
        for k, pc in enumerate(pcs):
            m = 60 + ((pc - 0) % 12)
            add(stems['keys'], 0.18 * organ(hz(m, cents), nb * beat - 0.02), start)
        # rhythm guitar: strummed shape every 2 beats (8ths in the fast song)
        shape = guitar_voicing(root, q, tuning)
        if opt.get('power'):                       # drop-D riffing: one-finger power chords on the low three strings
            f = (root - tuning[0]) % 12
            shape = {0: f, 1: f, 2: f}
        step = 1 if bpm >= 150 else 2
        for b in range(0, nb, step):
            st = start + b * beat
            for j, (s, f) in enumerate(sorted(shape.items())):
                m = tuning[s] + f
                t0 = st + j * 0.012
                d = step * beat * 0.95
                add(gL, 0.16 * pluck(hz(m, cents), d, bright=0.75), t0)
                if double:                           # another take: a little early/late, slightly detuned
                    t2 = max(0.0, t0 + rng.uniform(-0.018, 0.018))
                    add(gL2, 0.16 * pluck(hz(m, cents + 6), d, bright=0.7), t2)
                notes['rhythm'].append((t0, t0 + d, m, s, f))
        # bass: root on 8ths (octave 2), from bass_from
        if t_beat >= bass_from:
            bm = 28 + ((root - 4) % 12)              # E1..D#2
            if bm < 31: bm += 12
            for e in range(nb * 2):
                t0 = start + e * beat / 2
                add(stems['bass'], 0.5 * pluck(hz(bm, cents), beat / 2 * 0.9, bright=0.5, decay=2.5, n_harm=6), t0)
                notes['bass'].append((t0, t0 + beat / 2 * 0.9, bm))
        t_beat += nb
    # lead guitar: scale melody on the right channel in bars 9..16 (fills), picked 8ths
    scale = [0, 2, 4, 5, 7, 9, 11] if not minor else [0, 2, 3, 5, 7, 8, 10]
    k_root = NOTE[key.rstrip('m')]
    base = 52 if opt.get('lead_low') else 64
    lead_pitches = sorted({base - 12 + ((k_root + s) % 12) + 12 * o for s in scale for o in range(0, 3)
                           if 0 <= base - 12 + ((k_root + s) % 12) + 12 * o - base + 12 <= 24})
    idx = len(lead_pitches) // 2
    # A solo sits in the key's first pentatonic box: index finger on the minor root on the low string.
    minor_root = k_root if minor else (k_root + 9) % 12
    box = (minor_root - tuning[0]) % 12 or 12
    hand = box + 1.5 if not opt.get('lead_low') else 3
    t = offset + 8 * 4 * beat
    while t < offset + total_beats * beat - beat:
        idx = int(np.clip(idx + rng.choice([-2, -1, -1, 1, 1, 2]), 0, len(lead_pitches) - 1))
        m = lead_pitches[idx]
        d = beat / 2 if rng.random() < 0.7 else beat
        sf = pos_for(m, tuning, hand)
        if sf:
            add(gR, 0.3 * pluck(hz(m, cents), d * 0.95, bright=0.85, decay=1.0), t)
            notes['lead'].append((t, t + d * 0.95, m, sf[0], sf[1]))
        t += d
    # vocals: chord tones in E4..C6, two notes per bar, bars 1..8 only
    for (st, en, lab) in chords:
        if st > offset + 8 * 4 * beat: break
        r = NOTE[lab.split(':')[0]]; q = lab.split(':')[1]
        pcs = chord_pcs(r, q)
        for h in range(2):
            pc = pcs[rng.integers(0, 3)]
            m = 64 + ((pc - 4) % 12)
            if m > 76: m -= 12
            d = (en - st) / 2 * 0.9
            add(stems['vocals'], 0.25 * voice(hz(m, cents), d), st + h * (en - st) / 2)
            notes['vocal'].append((st + h * (en - st) / 2, st + h * (en - st) / 2 + d, m))
    # drums: kick 1&3, snare 2&4, hats on 8ths
    beats = []
    for b in range(total_beats):
        t0 = offset + b * beat
        beats.append(t0)
        add(stems['drums'], 0.8 * drum('kick' if b % 2 == 0 else 'snare'), t0)
        add(stems['drums'], drum('hat', 0.08), t0); add(stems['drums'], drum('hat', 0.08), t0 + beat / 2)

    d = os.path.join(outdir, name); os.makedirs(d, exist_ok=True)
    if double:                                       # rhythm spread wide, lead in the middle
        guitar = np.vstack([gL + 0.7 * gR, gL2 + 0.7 * gR])
    else:
        guitar = np.vstack([gL + 0.15 * gR, gR + 0.15 * gL])
    write_wav(os.path.join(d, 'guitar.wav'), guitar, stereo=True)
    for k in ['bass', 'drums', 'vocals']:
        write_wav(os.path.join(d, k + '.wav'), stems[k])
    write_wav(os.path.join(d, 'other.wav'), stems['keys'])
    mix = stems['bass'] * 0.9 + stems['drums'] * 0.6 + stems['vocals'] + stems['keys'] + (gL + gL2 * 0.9 + gR) * 0.9
    write_wav(os.path.join(d, 'mix.wav'), mix)
    with open(os.path.join(d, 'chords.lab'), 'w') as f:
        for st, en, lab in chords: f.write(f"{st:.3f}\t{en:.3f}\t{lab}\n")
    with open(os.path.join(d, 'beats.txt'), 'w') as f:
        for i, b in enumerate(beats): f.write(f"{b:.3f}\t{i % 4 + 1}\n")
    for part, ns in notes.items():
        with open(os.path.join(d, f'notes_{part}.csv'), 'w') as f:
            f.write('start,end,midi,string,fret\n')
            for n in ns:
                f.write(f"{n[0]:.4f},{n[1]:.4f},{n[2]}" + (f",{n[3]},{n[4]}" if len(n) > 3 else ",,") + "\n")
    # A chord chart as a player would paste it: progression written once per part with "x N",
    # E♭-tuning songs written as the shapes (one semitone up), a second verse without chords.
    def written(c):
        r, q = parse_chord(c)
        if tun == 'eb': r += 1
        return PC_NAME[r % 12] + ('m' if q == 'min' else '')
    lines = [f'{name.replace("_", " ")}', 'Tuning: Eb (half step down)' if tun == 'eb' else '', '']
    if form:
        seen = set()
        for label, part, nbars in form:
            title = {'A': 'Verse', 'B': 'Chorus'}.get(label, label)
            lines.append(f'[{title}]')
            if label in seen and label == 'A':
                lines.append('These are words of the second verse'); continue   # no chords written
            seen.add(label)
            reps = max(1, nbars * 4 // sum(nb for _, nb in part))
            lines.append(' '.join(written(c) for c, _ in part) + (f'  x{reps}' if reps > 1 else ''))
            lines.append('words words words')
    else:
        reps = max(1, total_beats // sum(nb for _, nb in prog))
        lines += ['[Verse]', ' '.join(written(c) for c, _ in prog) + f'  x{reps}', 'la la la la']
    with open(os.path.join(d, 'chart.txt'), 'w') as f: f.write('\n'.join(lines) + '\n')
    meta = {'name': name, 'keyRoot': NOTE[key.rstrip('m')], 'keyMinor': minor, 'bpm': bpm, 'firstBeat': offset,
            'tuningCents': cents, 'guitarTuning': tun, 'duration': dur,
            'leadFrom': offset + 32 * beat,
            'form': ' '.join(f'{l}{n}' for l, _, n in form) if form else '', 'leadLow': bool(opt.get('lead_low')), 'notes': 'synthetic; stems are perfect separations'}
    with open(os.path.join(d, 'case.json'), 'w') as f: json.dump(meta, f, indent=1)
    return name

if __name__ == '__main__':
    out = sys.argv[1] if len(sys.argv) > 1 else 'TestData/synthetic'
    os.makedirs(out, exist_ok=True)
    for c in CASES:
        print('generated', make(c, out))
