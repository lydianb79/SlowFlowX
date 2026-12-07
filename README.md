<p align="center">
  <img src="Resources/AppIcon-1024.png" width="160" alt="SlowFlowX icon">
</p>

<h1 align="center">SlowFlowX</h1>

<p align="center">
  A native macOS practice studio for musicians.<br>
  Paste a YouTube link → see the chords and lyrics → slow it down without changing the pitch.
</p>

---

SlowFlowX downloads the audio of a song and detects its chords on the GPU with **Metal**. It shows time-synced lyrics with the chords above each line, and you can practise any section at any speed, as a loop, transposed to your key.

<p align="center">
  <img src="docs/screenshot.png" alt="SlowFlowX: waveform with chord lane, stem mixer and the sheet-style tab of the vocal melody">
</p>
<p align="center"><sub>Waveform with chord lane, Demucs stem mixer, and the vocal melody as sheet-style guitar tab. The video thumbnail and lyric are blurred in this screenshot.</sub></p>

## Download

Get the latest version from the [**Releases**](https://github.com/lydianb79/SlowFlowX/releases/latest) page:

| File | For |
|---|---|
| `SlowFlowX-<version>-arm64.zip` | Apple Silicon Macs (M1, M2, M3, M4…) |
| `SlowFlowX-<version>-x86_64.zip` | Intel Macs |

Unzip, move **SlowFlowX.app** to Applications, then **right-click → Open** the first time. The app is signed ad-hoc and not notarized, so macOS asks once. Then install the command-line tools listed under [Requirements](#requirements).

## Features

### Import
- **YouTube import**: paste a link and SlowFlowX downloads the audio with [`yt-dlp`](https://github.com/yt-dlp/yt-dlp). If `ffmpeg` is installed, the audio is converted to M4A.
- **Library**: every song you import stays in the sidebar, together with its analysis and lyrics.

### Chord analysis (Metal + Accelerate)
- The audio is turned into a spectrum with **vDSP** (8192-point FFT, 93 ms hop).
- The **`fold_chroma` Metal compute kernel** turns the spectrum into a 12-bin chromagram.
- The **`score_chords` Metal compute kernel** compares every frame against 48 chord templates (maj, min, 7, m7) that take harmonics into account.
- **Beat-synchronous decoding**: an HMM / Viterbi pass decides one chord per beat, so chords change on beats and don't flicker.
- **With stems** (after separation): chords are read from guitar, piano and other, and the **bass stem gives the root**.
- **Key** from the chords (which chords belong to it, which chords open the phrases), with key-aware spelling (G♯m in E major, A♭ in F minor).
- **Tempo** from an onset-envelope autocorrelation, refined over many beats, with a half-time check (kick and snare mark the beat). After stem separation it comes from the drums stem.
- **Bars and parts**: beat 1 is found from where chords change and where the kick and bass hit. The song is split into 4-bar phrases; phrases with the same chords share a letter (Intro, A, B, …, Outro). The parts show above the chord lane – click one to loop it.

### Chords
- A large **current / next chord** display, including how long until the next change at your current speed.
- **Piano or guitar diagrams**. Switch in the Chords panel or in Settings.
  - Guitar uses open shapes where they exist and E- or A-shape barre chords for everything else.
  - Root notes are highlighted.
- **Chords in this song**: a strip showing every chord the song uses, with its shape.
- A **progression row** that slides to keep the current chord centred. Click a chord to jump to it, or right-click it to loop it.
- **Paste a chord chart** (Song › Paste Chord Chart…, ⇧⌘K): paste the chords from a tab site as they are – chord lines above lyrics, [Verse] / [Chorus] headers, "x4" repeats, capo, E♭ tuning, slash chords. SlowFlowX keeps the chart's chords and finds **when** each one is played (an HMM over the chart that can repeat parts and finds the transposition itself). Parts written without chords repeat the earlier part, and the chart's section names label the song parts.
- **Unsure chords** – where another chord fits the audio almost as well – are drawn dashed with a "?".
- **Correct chords by hand**: double-click a chord in the chord lane to change root and quality, split it at the playhead or join it with the next. Your edits are kept when the song is analysed again.
- **Shapes in other tunings**: in E♭ or D tuning (detected from the rhythm guitar, or from your chart's capo / tuning) the guitar diagrams show the shape you finger, e.g. G♯m · *Am shape*.

### Stem separation
- **Split any song into stems**: vocals, drums, bass, guitar, piano and other.
  - **Demucs (AI, recommended)**: Meta AI Research's open-source separator runs locally and uses the GPU (MPS) on Apple Silicon. You can choose between a 6-stem, a 4-stem or a fine-tuned 4-stem model in Settings › Stems.
  - **One-click install and repair**: if Demucs is missing, **Install Demucs** in the Stems bar (or Settings › Tools) runs Homebrew → uv → Demucs on Python 3.12 with torch 2.8 for you and shows the log. SlowFlowX also self-tests Demucs (it imports everything a separation needs), so a broken install shows **Repair Demucs** instead of failing silently.
  - **Built-in (quick)**: no extra software is needed, but it is only a rough split, because vocals, kick, snare and bass usually all sit in the stereo centre. Stems made this way are marked "Quick stems", with a one-click **Redo with Demucs**. It separates the stereo centre and makes a three-way split of steady tones, drum hits and the remainder (vibrato vocals), using a **Metal median-filter kernel**. You get 4 stems.
- **Stem mixer** under the waveform: mute, solo or set the volume of each stem while playing. All six Demucs stems always fit: on narrow windows the channels switch to icon-only pills (hover for the name).
  - All stems stay sample-locked, and speed, transpose and loops still apply.
  - Right-click a stem for **Solo only** or **Everything except** (a karaoke or play-along backing track).
- **Transcriptions from stems only**: each part is transcribed from its isolated stem (vocal melody → vocals, bass → bass, lead and rhythm → guitar), never from the full mix; if there are no stems yet they are separated first. On-device lyric transcription uses the vocals stem.

### Tab & notes (riffs and melodies)
- **Melody transcription**: pick the **vocal melody**, a **lead guitar riff**, the **rhythm guitar** or the **bass line**, and SlowFlowX transcribes it from its isolated stem.
  - **Neural, polyphonic note detection**: notes come from Spotify's open-source **Basic Pitch** model, run natively with **Core ML** (Neural Engine / GPU on Apple Silicon). No Python and no download is needed: the model ships inside the app. It hears **chords, power chords and double stops**, not just a single line, and gets attacks and note lengths right on fast riffs.
  - **Part clean-up**: overtone "ghost" notes riding on a stronger note are removed. Voice and bass are reduced to one line, lead to at most two notes at a time, and rhythm guitar keeps full chords.
  - **Stray-note filter (all parts)**: short, weak notes far outside the range the part is playing at that moment (overtones and bleed from other instruments) are removed. Strong notes always stay, so real jumps and accents are kept.
  - **Rhythm guitar shows what is really played**: the actual chord voicings and riffs, instead of generic shapes from the chord analysis.
  - **Lead and rhythm are told apart**: Demucs gives one guitar stem for all guitars, so SlowFlowX looks where each guitar sits in the stereo field – rhythm left and lead right, or a double-tracked rhythm spread wide with the lead in the middle (read from L−R, where the centre cancels). The single-note guitar becomes the lead, the chordal one the rhythm. The tab shows where the part was found ("guitar stem, right").
- **Guitar / bass tab in a printed-sheet layout**:
  - Several bars per line, depending on window width, with lines stacked. The current bar is highlighted and the page turns as the song plays.
  - Notes sit on a 16th-note grid with **rhythm notation** underneath (stems, flags, dots, beams per beat). Chord names, bar numbers and beat ticks are shown.
  - **Playable fingering, for guitar and bass**: every tab column is fingered as one shape, exactly as it's displayed.
    - **Shapes**: one note per string, lower notes on lower strings, at most four fingers (a barre counts as one), no muted strings inside a shape.
    - **Hand span**: 4 frets on guitar; on bass 3 frets in the low positions (1-2-4 fingering) and 4 higher up. A one-fret stretch is allowed only from the 5th fret up.
    - **Moving the hand**: the hand stays in one position and only moves when it must, and big shifts need time. Chord shapes may slide, and rests and open strings free the hand. Riffs and chords prefer the lower neck and open strings; **solos sit in the key's pentatonic box** (A minor or C major: 5th fret).
    - **Octave marks**: a note that can't be reached in time, or lies outside the instrument's range, is moved an octave and marked 8va/8vb.
  - **Tunings**: Standard, E♭, Drop D, D, Drop C♯, Drop C, C, Drop B, B, Drop A, 7-string (B, Drop A) and 8-string for guitar; Standard, E♭, Drop D, D, Drop C and 5-string for bass. The tuning is **suggested from the part's lowest notes** and can be changed from the toolbar; the tab is re-fingered instantly.
  - Click anywhere in the tab to jump there. **Double-click a note** to play it on another string or delete it. Notes the transcription heard only faintly are drawn dashed.
- **Tempo and bars** (one tempo per song, shared by all parts):
  - Detected with an onset-envelope autocorrelation that weighs several metrical levels. After stem separation it is **re-detected from the drums stem**, together with the bar position. The waveform, chord sheet and tab all count bars from the same beat 1.
  - A **beat light** (four dots, bright on beat 1) shows at a glance whether the tempo and bar lines are right.
  - **Tempo menu**: ½× / ⅔× / 1.5× / 2× related tempos, ±1 BPM, and **Detect from Drums Stem**.
  - **Tap tempo**: tap along on the beat while the song plays (this works at slowed-down speeds too); the first tap is beat 1. **Beat Here** puts beat 1 of the bar at the playhead.
  - A tempo you set yourself is never overwritten automatically.
- **Piano roll** with a keyboard whose keys light up as each note plays, plus note names on the bars.
- A **current / next notes** display, with the current lyric line underneath.
- Drag to scrub and click to jump. Speed, looping and transpose all apply (transposing re-fingers the tab).
- **Hear Tab**: plays the transcription with a built-in synth (plucked strings for guitar and bass, a soft tone for vocals), in sync with the song. It follows speed, loop and transpose. Mute or solo stems to compare it with the real part and hear where the tab is wrong.
- **Export for Guitar Pro / MuseScore / TuxGuitar** as MusicXML: a TAB staff with the tuning and every note's string and fret, rhythm on the 16th grid, tied across bar lines, plus the tempo. In Guitar Pro, use File › Import › MusicXML.
- **Export MIDI** (open it in GarageBand, Logic or MuseScore to see sheet music; notes are on the 16th grid and the first beat is aligned to the bar), or **copy / save a plain-text tab** with a rhythm line.
- Transcription is automatic and approximate. It works best when the part stands out in the mix.

### Lyrics
- **Synced lyrics** from [LRCLIB](https://lrclib.net), with the chords shown above each line. The current line is highlighted and auto-scrolls; click a line to jump to it.
- **Unsynced lyrics still follow the song**: when LRCLIB only has plain text, line times are estimated from where the vocals are (from the vocals stem when separated, skipping instrumental sections). The badge then reads "Timing estimated".
- **Manual search** by artist and title, for when the automatic match misses.
- **On-device transcription** with Apple's speech recogniser, as a fallback. It is approximate on music.

### Practice
- **Slow down without changing pitch**: 25 – 150 % speed via `AVAudioUnitTimePitch`, with 50/75/100 % presets.
- **Transpose** ±12 semitones. The chords, key and diagrams follow.
- **Zoomable waveform** drawn with Metal:
  - Scroll or swipe to move through the song. Zoom with ⌘-scroll, a pinch, or the +/− buttons.
  - **Drag to select a section**. It becomes the A–B practice loop. Dragging past the edge scrolls the view.
  - A full-song **overview** above the waveform shows where you are and can be dragged.
  - A time ruler, and a chord lane that zooms with the waveform.
  - The view follows the playhead while playing.
- **A–B looping**, plus "Play Section" and "Zoom to Section".
- **Speed trainer**: start slow and raise the speed a step every N passes of the loop, up to a target (for example 60% → 100% in 5% steps, two passes each). Without a loop it trains on the whole song.
- A **live spectrum analyser** (Metal) fed from an audio-engine tap.

### Export
- **Export WAV** of the whole song or the selected section, with the audio you choose:
  - the **original mix**,
  - **selected stems mixed into one WAV**, optionally at your mixer volumes (e.g. a backing track without vocals),
  - or **one WAV per stem** written into a folder.
  - If the song has no stems yet, you can start separation right from the export dialog. The stems show up there when it finishes.
- Optionally with your current speed and transpose applied (pitch preserved). Useful as a practice track for your phone.
- 16- or 24-bit. Rendering runs offline, faster than real time.

### Look & feel
- **No-scroll layout**: no toolbar strip; header, waveform, stem mixer and the Chords & Lyrics or Tab & Notes panel always fit the window (the waveform gives up height on small windows), and the transport bar stays pinned to the bottom.
- Native SwiftUI with **7 themes**: Midnight, Aurora, Ember, Ocean, Graphite, Paper (light) and Sakura (light).
- A custom app icon.

## Requirements

- macOS 14 Sonoma or later (Apple Silicon or Intel)
- Xcode 15+ **or** the Command Line Tools (Swift 5.9+)
- `yt-dlp`, plus `ffmpeg` (recommended):

```bash
brew install yt-dlp ffmpeg
```

- Optional, for high-quality stem separation: [Demucs](https://github.com/facebookresearch/demucs)

```bash
brew install uv
uv tool install --force --python 3.12 demucs --with "torch==2.8.*" --with "torchaudio==2.8.*" --with numpy --with soundfile
```

  Use Python 3.12, because some dependencies have no builds for the newest Python yet. Pin torch and torchaudio to 2.8, because torchaudio 2.9+ saves audio through TorchCodec, which breaks Demucs' output. Add `numpy` and `soundfile` explicitly: Demucs needs both but doesn't declare them. With pipx instead: `pipx install --python python3.12 demucs && pipx inject demucs "torch==2.8.*" "torchaudio==2.8.*" numpy soundfile`.

## Build & run

The build script produces **two separate apps**, one for Apple Silicon and one for Intel Macs, each with a ready-to-share zip:

```bash
git clone https://github.com/lydianb79/SlowFlowX.git
cd SlowFlowX
./Scripts/build_app.sh                         # release build of both architectures
open build/arm64/SlowFlowX.app                 # Apple Silicon (M1/M2/M3/M4…)
open build/x86_64/SlowFlowX.app                # Intel Macs
```

| Output | For |
|---|---|
| `build/arm64/SlowFlowX.app`, `build/SlowFlowX-1.0-arm64.zip` | Apple Silicon Macs |
| `build/x86_64/SlowFlowX.app`, `build/SlowFlowX-1.0-x86_64.zip` | Intel Macs |

More options:

```bash
./Scripts/build_app.sh release arm64           # only one architecture (arm64 | x86_64 | all)
./Scripts/build_app.sh debug                   # debug builds
./Scripts/build_app.sh release all --install   # also copy the app for this Mac to /Applications
```

The script quits a running SlowFlowX first, so `open` always launches the fresh build. Each binary is checked with `lipo` to confirm it is built for the right architecture.

### Releases (GitHub Actions)

`.github/workflows/release.yml` builds both apps on a macOS runner:

- **Publish a release** on GitHub, or with `gh release create v1.1`. The workflow builds both apps and attaches the zips to that release.
- **Push a version tag**, for example `git tag v1.1 && git push origin v1.1`. Same result, and the release is created if it doesn't exist yet.
- **Run it manually** (Actions › Build & Release › Run workflow), optionally with a tag. Without a tag, the zips are only kept as workflow artifacts.

Bump `CFBundleShortVersionString` in `Resources/Info.plist` before tagging so the zip names carry the new version.

Notes:
- Both apps are signed ad-hoc. On another Mac, right-click the app and choose **Open** the first time, or clear the quarantine flag with `xattr -dr com.apple.quarantine SlowFlowX.app`.
- Stem separation with Demucs uses the GPU (MPS) on Apple Silicon. On Intel it runs on the CPU, which is noticeably slower.

### Evaluation

`Tools/eval/Run Eval.command` (double-click) builds the app and measures it on a synthetic test set with exact answers – chords, key, tempo, beats, bar 1, parts, chart alignment, notes per part, lead/rhythm split, tuning guess and tab fingering:

```bash
python3 Tools/eval/make_corpus.py TestData/synthetic        # 12 songs, numpy only (TestData/ is not committed)
./build/arm64/SlowFlowX.app/Contents/MacOS/SlowFlowX --eval "$PWD/TestData/synthetic" --label mine
```

Reports land next to the test songs; dated copies of past runs are in `docs/eval/`.

To work in Xcode, open `Package.swift` and run the **SlowFlowX** scheme. Use the `.app` from the build script for speech transcription, because that feature needs the permission string in `Info.plist`.

The Metal shaders are compiled at runtime from `MetalShaders.swift`. You don't need the separate Metal toolchain or a `.metallib` build step.

## Keyboard & mouse

| Action | Shortcut |
|---|---|
| Play / pause | Space, or ⌘P |
| Back / forward 5 s | ← / →, or ⌘← / ⌘→ |
| Slower / faster / normal speed | ⌘[ / ⌘] / ⌘0 |
| Transpose down / up | ⌥⌘↓ / ⌥⌘↑ |
| Loop start / end / clear | ⇧⌘A / ⇧⌘B / ⇧⌘L |
| Export WAV | ⌘E |
| Chords & Lyrics / Tab & Notes view | ⌘1 / ⌘2 |
| Move through the waveform | scroll or swipe |
| Zoom the waveform | ⌘-scroll or pinch |
| Select a section to practise | drag on the waveform |
| Jump to a position | click the waveform, a chord or a lyric line |

## Project layout

```
Sources/SlowFlowX/
  App/        SlowFlowXApp (scene, menus, key monitor), AppModel (state & workflows)
  Audio/      PlaybackEngine (multi-stem AVAudioEngine + TimePitch), SpectrumTap (live FFT), TranscriptionSynth (Hear Tab),
              AudioExporter (offline WAV render of the mix or any stems)
  Analysis/   AudioLoader (decode/resample, stereo), ChordAnalyzer (STFT → chroma → beat Viterbi, key, tempo),
              ChartAligner (pasted chart → audio), SongStructure (bar 1, parts),
              BasicPitch (Core ML note model + note decoding, part clean-up),
              MelodyAnalyzer (part transcription), GuitarSplitter (lead / rhythm from the stereo guitar stem),
              OnsetDetector (attacks, beat position), LyricsTiming (timing for unsynced lyrics)
  Eval/       Evaluator (`--eval`: measures the analysis on a test set)
  Models/     Song/chord/lyrics models, ChordChart (chart parsing), ChordEditing,
              Melody (notes, tunings, tab fingering, MIDI & text-tab export), MusicXMLExport (Guitar Pro / MuseScore)
  Metal/      MetalShaders (MSL source), MetalContext (pipelines + GPU compute),
              MetalViews (waveform & spectrum renderers, mouse/trackpad handling)
  Services/   YouTubeDownloader (yt-dlp), LyricsService (LRCLIB + Speech), ProcessRunner,
              StemSeparator (Demucs runner + built-in Metal-accelerated separator)
  Theme/      Theme definitions + ThemeStore
  Views/      Sidebar, import bar, workspace & waveform, chords panel, chord diagrams,
              lyrics, melody tab & piano roll, transport, export sheet, settings
Resources/    Info.plist, AppIcon.icns, AppIcon.iconset, AppIcon-1024.png
Scripts/      build_app.sh
Tools/eval/   make_corpus.py (synthetic test songs), Run Eval.command
docs/         screenshot.png, eval/ (evaluation reports)
.github/      workflows/release.yml (builds and releases both architectures)
```

Your library (audio, stems and analysis) is stored in `~/Library/Application Support/SlowFlowX/`.

## Troubleshooting

- **Downloads fail**: YouTube has probably changed something. Run `brew upgrade yt-dlp`.
- **"yt-dlp was not found"**: install it with Homebrew, then click *Re-check* on the start screen or in Settings › Tools.
- **No lyrics found**: use the 🔍 button in the Lyrics panel to search by exact artist and title, or transcribe from the audio.
- **Bars or note lengths look shifted**: watch the beat light. If it runs at half or double speed, pick the related tempo in the tempo menu, or use **Detect from Drums Stem** or **Tap**. If the beat is right but beat 1 is wrong, pause on a downbeat and press **Beat Here**. Parts transcribed with an older version show an **Update Transcription** button.
- **The app still looks like the old version after building**: the script quits a running SlowFlowX, but if you launched a copy from /Applications, quit it (⌘Q) and open the one in `build/<arch>/`.
- **"No module named 'numpy'"** (or 'soundfile'): reinstall with the command above, which adds both.
- **Demucs won't install** (Rust / PyO3 / "Python version is newer than … supported"): install with Python 3.12 as shown under Requirements.
- **Demucs installed but separation fails**: use **Repair Demucs** (Stems bar or Settings › Tools).
- **Demucs fails or is slow**: make sure `demucs` runs in Terminal (`demucs --help`). A TorchCodec error means torchaudio is too new, so reinstall with the 2.8 pins. The first run downloads the model. If the GPU fails, SlowFlowX retries on the CPU, which is slower. The built-in separator always works.
- **Messy tab / notes**: use Demucs for the stems (the quick built-in split is rough). Parts transcribed by an older version show **Update Transcription**. If the shapes look odd, check the **tuning** menu: down-tuned songs look wrong in standard tuning. Lead and rhythm are only told apart when they sit in different places in the stereo field; a mono guitar stem is transcribed as one part. Double-click wrong notes to fix or delete them. Slowing down doesn't affect the transcription, but it makes checking by ear much easier.
- **Wrong chords**: automatic recognition is an estimate. Separate the stems (chords then come from the instruments with the bass root), look at the chords marked "?", double-click to correct them – or paste a chord chart from a tab site and let SlowFlowX place it on the audio.

## Credits

- Audio download: [yt-dlp](https://github.com/yt-dlp/yt-dlp) and [FFmpeg](https://ffmpeg.org)
- Synced lyrics: [LRCLIB](https://lrclib.net)
- Note transcription: [Basic Pitch](https://github.com/spotify/basic-pitch) by Spotify (Apache-2.0; model in `Resources/BasicPitch` with its LICENSE and NOTICE)
- AI stem separation: [Demucs](https://github.com/facebookresearch/demucs) (Meta AI Research)
- Time-stretching, speech recognition and DSP: Apple AVFoundation, Speech and Accelerate

## Notice

Only download content that you have the right to use, and respect YouTube's Terms of Service. Lyrics are fetched at runtime from third-party services and are not part of this repository.
