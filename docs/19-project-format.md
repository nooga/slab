# 19 — Project and preset format

How a `.slab` project and a `.preset` file are laid out, and how the host
interprets each field when it loads them. Code: `src/document.zig`
(project save/load, also the undo snapshot format), `src/presets.zig`,
`src/describe.zig`. Every machine's params: [20-machine-reference.md](20-machine-reference.md).
How to write music with it: [21-production-guide.md](21-production-guide.md)
and `tools/slabkit`.

## Command line

| Command | Does |
|---|---|
| `slab Song.slab` | open a project (a package or a bare file) |
| `slab song.slab --render out.wav` | export headless (no window, no device) to 24-bit stereo 48 kHz WAV and print peak/RMS. Renders from beat 0 to the last playing clip's end plus a 3 s tail that rings out. `.aif` writes AIFF, `.flac` FLAC, `.m4a` AAC (`--kbps`, `--alac` for Apple Lossless), `.mp3` MP3 (`--kbps`); `--bits 16\|24\|32f`, `--no-dither`, `--tail <s>\|auto`, `--normalize <LUFS>\|peak:<dBTP>`, `--rate 44100\|48000\|88200\|96000`, `--range <beat>:<beat>`, `--sections` (a file per section, named `<out> 01 intro.wav`…), `--loop-wrap`, `--mono`, `--flac-level 0-8`, tags `--title`/`--artist`/`--album`/`--year`; prints integrated loudness, LRA and true peak too (docs/27 §Command line). |
| `slab song.slab --stems dir/` | a stem per playing track into `dir/` (`<project>-<nn>-<track>`), from the same render as `--render` when both are given. `--stem-kind tracks\|buses\|all`, `--tap fx\|fader`. |
| `slab --describe out.json` | dump every builtin machine's params, switch options and drum note labels from the live manifests |

The render runs the same engine as playback, including the master
soft-clip, so what it writes is what you'd hear.

Each track supports at most 128 insert effects. Existing project syntax is
unchanged; a file exceeding this limit fails loading with `TooManyEffects`
instead of silently truncating its chain. Runtime replacement retirement
lists are bounded; `PublicationFull` defers/rejects an edit without changing
the active audio version.

## Preset

A machine's presets come from three places ([25-storage.md](25-storage.md)
§Save to Library), each a folder of `<name>.preset` files, with
`<bank>/<name>.preset` for a bank (the panel shows banks as submenus):

| Where | Shown as | Written by |
|---|---|---|
| `machines/<id>/presets/` (the factory) | `name`, `bank/name` | the repo and its tools; read-only in the app |
| `<project>.slab/presets/<id>/` | `Project/name` | Save preset… in a saved project |
| `~/Music/Slab/Presets/<id>/` | `User/name` | Save to Library…, and Save preset… before the project is saved |

Only Project and User presets rename. A preset saved to the project names
the package's files relative to it. One saved to the library takes
copies of the files only the project has: into the home folder's
`Wavetables/` or `Samples/`.

```json
{"slab": "preset", "schema": 1, "machine": "juno2", "note": "Bittersweet minor loop pad",
 "params": {"jn-cutoff": 950, "jn-res": 0.1, "jn-pwmod": 1}}
```

- `params` maps param id → value. Values are **real units** (Hz,
  seconds, dB, semitones, a 0–1 level), never 0–1 knob positions, so
  retuning a knob's range doesn't move saved sounds.
- Switches store the **option index** (0-based), not the option's
  value. `jn-pwmod: 1` is `LFO` in `MAN/LFO/ENV`.
- Values are clamped into the param's range on apply. Unknown ids are
  ignored. Applying a preset resets unspecified controls to their defaults.
  In projects, racks and presets, missing `jn-model`, `chorus-lpf`,
  `cr-vco`, `cr-ladder`, `jp-model`, `cb-board` and `p5-ftype` select the original sound (index 0).
  Set `cb-board` to 1 for C-Beam M BOARD.
  Profit-5 adds REV 3 at index 3 after P5, OB and OB BP.
  Write `jn-model` as 2 or `jp-model` as 1 for IR3109,
  `chorus-lpf` as 1 for calibrated TONE, and both Passenger switches
  as 1 for ANALOG and SWEET. Slab and slabkit write these
  choices explicitly for fresh instances.
- `unison` (top level, same form as `instrument.unison`) is the stack
  the sound needs. A preset without one plays one voice a note.
- `slab` and `schema` tag the format (docs/25 §Formats). `machine` and
  `note` are metadata; the loader ignores them.
- The panel shows the current preset's name, with a `*` once any
  control the preset sets has moved off its value (moving it back
  clears it). A project's `"preset"` marks which preset its settings
  came from, and the comparison is against that preset's file, so a
  preset tweaked before the save loads as `name*`.

A track's `instrument.params` and an effect's `params` in a project use
exactly the same map.

A **Rack** or **FX Rack** preset (`machines/rack/presets/`,
`machines/fxrack/presets/`) holds the rack's state beside the header:
lanes, each a chain of machines in their own saved form, then macros
and mappings ([42-racks.md](42-racks.md) §Files):

```json
{"slab": "preset", "schema": 1, "machine": "rack", "note": "…",
 "rack": 2, "kind": "instrument",
 "lanes": [{"name": "BASS", "lo": 0, "hi": 127, "vlo": 1, "vhi": 127,
            "clo": 0, "chi": 127, "transpose": 0, "level": 0, "pan": 0, "poly": 0,
            "instrument": {"machine": "bass", "preset": "p-bass"},
            "effects": [{"machine": "amp2", "preset": "bass-vintage-15"}]}],
 "macros": [{"name": "GROWL", "value": 0.4}, …],
 "chain": 0,
 "maps": [{"macro": 1, "lane": 1, "insert": 1, "control": "amp-gain", "min": 0.15, "max": 0.85}],
 "collapsed": true}
```

- A note goes to every lane whose key range (`lo`–`hi`), velocity
  range (`vlo`–`vhi`, 1–127) and CHAIN zone (`clo`–`chi`, against
  `rk-chain`) hold it, `transpose` semitones away, so splits and layers
  are ranges that don't or do overlap. An FX Rack's lanes all get the
  input and have no `instrument`.
- `poly` caps a lane's notes at once (0 = the machine's own voices): at
  the cap its oldest note is released first.
- `level` is dB (−60..+12), `pan` −1..1 (a balance).
- A lane machine is what a track's instrument or effect would hold:
  `params`, `assets`, `zones`, `state`. With `preset` and no `params`
  it loads that preset. Machines the registry lacks are dropped; racks
  nest three deep.
- The first form, `{"parts": [{"machine": …, "lo": …, "params": …}]}`,
  still loads, each part a lane with no inserts.

## Project

A project is a package, a `Song.slab/` folder: its document is
`project.json`, beside the files it carries (`tables/`, `samples/`,
`audio/`; [25-storage.md](25-storage.md) §The project package). A bare
`.slab` file holding the same JSON still opens. The command line takes
either.

The document is JSON. Top level:

```json
{
  "slab": "project",
  "schema": 1,
  "transport": {"bpm": 106.0, "loop": {"on": false, "start": 0.0, "end": 296.0}},
  "meter": [{"bar": 0, "num": 4, "den": 4}],
  "tracks": [ … ],
  "master": {"volume": 1.0, "pan": 0.0, "subsonic": false, "effects": [ … ]}
}
```

| Field | Meaning |
|---|---|
| `slab`, `schema` | the format's tag and version ([25-storage.md](25-storage.md) §Formats). A file tagged as another kind doesn't open; one without a tag is read as a project. |
| `transport.bpm` | the tempo the song starts at |
| `transport.tempo` | tempo changes after the start, `[{"beat": 64, "bpm": 140, "ramp": true}]`; `ramp` glides linearly to the next change (docs/28 §Tempo map); left out for a constant tempo |
| `transport.ramp` | the starting tempo glides to the first change |
| `transport.loop` | loop region in **beats**; `on` sets whether playback loops. The render ignores it. |
| `meter` | meter map: `{bar, num, den}` points. Optional `"fibonacci":true` repeats 2, 3, 5, 8, 13 over 8 from the given numerator until the next point. Older readers see a fixed signature there. The first point is forced to bar 0. Missing = 4/4. It changes the bar grid and what machines get as `bar`/`beat_in_bar`; note times are always in beats. |
| `sections` | the section lane, `[{"beat": 0, "name": "INTRO", "color": 4}]`, back to back; `color` indexes the twelve track hues (docs/28 §Locators and sections) |
| `locators` | named points, `[{"beat": 32, "name": "VOCAL IN"}]` |
| `end` | the END marker in beats: the song's end and the export's PROJECT range |
| `groove` | the song's groove and the seed of its random timing, `{"song": "MPC 58 1/16", "seed": 1234}` (docs/28 §Groove); missing: straight |
| `grooves` | the project's own grooves (extracted from clips): `name`, `cycle` (beats; 0 follows the meter's groups), `sub`, `cells` of `steps` with per-step `shift`, `vel`, `rand` |
| `tracks` | at most 64, including buses; the master is separate (`src/routing.zig`) |
| `assets` | written on save: every file the project names, by its reference, with its `sha256`, the `origin` a collected copy came from, and an SFZ's or a folder's member `files` ([25-storage.md](25-storage.md) §The asset table). The loader doesn't need it. |
| `master` | the master bus: `volume` (linear gain, default 1.0), `pan` (a balance control, not a pan law), `subsonic` (`true` turns on the 30 Hz subsonic filter, default `false`), `effects` |
| `export` | the Export sheet's last settings ([27-bounce-export.md](27-bounce-export.md) §Export): `preset` (its name, or `CUSTOM`), what's written (`mix`, `mix_channels`, `stems`, `stem_signal` `instr`\|`fx`\|`fader`, `stem_channels` `stereo`\|`mono`\|`auto`), the range (`range`, `tail_auto`, `tail_sec`, `wrap`), the format (`container`, `bits`, `rate`, `flac_level`, `aac_kbps`, `dither`), the level (`normalize`, `lufs_target`, `peak_target`, `ceiling`, `stem_gain`), the names (`folder`, `mix_name`, `stem_name`, `exists`) and the tags (`title`, `artist`, `album`, `year`), and `reveal`. Indexes pick from the sheet's lists. Missing = the defaults (MASTER). |

### Track

```json
{
  "name": "BASS", "color": [64, 206, 174],
  "volume": 0.66, "pan": 0.0, "mute": false, "solo": false,
  "instrument": {"machine": "cream", "params": {"cr-cutoff": 900}},
  "effects": [{"machine": "comp2", "params": {"comp-thresh": -14}, "preset": "drum-bus", "bypass": false}],
  "clips": [ … ]
}
```

| Field | Meaning |
|---|---|
| `volume` | linear gain after the insert chain, 0 to 1.25 (default 0.8). 0.5 ≈ −6 dB. |
| `pan` | −1 to 1, equal-power: centre is −3 dB per side, hard left/right is unity on one side |
| `mute` / `solo` | any soloed track mutes all unsoloed ones |
| `input` | what a take on this track records: `"3"` input 3, mono; `"3-4"` inputs 3 and 4, stereo (1-based, a pair is adjacent). Missing = `"1"`. A device with fewer inputs records its last. |
| `midi_in` | the MIDI source, by device name, this track plays and records live, selected or not (docs/44 §Sources). A source not connected is kept and plays when it is. Missing = only while selected. |
| `instrument.machine` | machine **id**: the folder name under `machines/` (`juno2`, not "Ju-Know"). Display names change; ids don't. |
| `instrument.assets` | files the machine has loaded, by asset name, as references (§File references). The sampler has one, `{"smp": "lib:vcsl/Marimba/marimba.sfz"}`: a `.wav` or `.flac`, an `.sfz` or a folder of them. Missing: the machine keeps its bundled sample. A wavetable synth's tables are assets too (Concoction: `{"wt-a": "…"}`); a table edited in the wavetable editor (docs/15) is written on save to `tables/<track>-<asset>.wav` in the package, and the path names that file. |
| `instrument.zones` | the sampler's per-zone edits, by zone name (the sample's file stem): `{"clap": {"level": -6, "tune": 0, "decay": 0, "tone": 0, "cut": 0}}`. level in dB, tune in semitones, decay in seconds to −60 dB (0 = off), tone in octaves of filter offset, cut the choke: 0 the pack's (`group`/`off_by`), 1 none, n+1 choke group n (the zone joins it and is cut by it). Zones sharing a name (an SFZ label, a sample's layers and round robins) take the same edits. Only edited zones are written; names that don't match the loaded keymap are ignored. `"reverse": true` plays the sound backwards (a reversed copy of its samples, loop mirrored). A **copy** is a sound of its own, `"snare 2": {"copy": "snare", "key": 39, …}`: every zone of the named one-key sound on `key`, pitched as the original, with its own edits (sampler and Unfairlight kits). |
| `instrument.preset` / effect `preset` | the preset the settings started from, by its full name (`slab/glass-lead`), for the panel's label. `params` stay authoritative: loading marks the preset current without applying it. Missing or unknown = no label ("init"). |
| `instrument.unison` | host unison (docs/08 §Unison), when on or the pool is resized: `{"count": 4, "detune": 50, "spread": 0.7, "blend": 0.75, "voices": 8}`. count is voices per note (1–8), detune is cents from lowest to highest voice, spread and blend are 0–1, voices is a poly machine's pool (1–16). Missing fields take their defaults. |
| `instrument.state` | settings a machine keeps beyond flat params: a Rack's lanes, `{"rack": 2, "kind": "instrument", "lanes": [{…, "instrument": {"machine": id, "params": {…}}, "effects": […]}]}`, the same form as its presets, with its `macros`, `chain` and `maps` ([42-racks.md](42-racks.md) §Files). The first form, `{"parts": […]}`, still reads, as lanes without inserts. |
| `effects` | insert chain, run in order, stereo. `bypass: true` passes audio through untouched. `key` (an index into `tracks`) sidechains the effect's detector from that track's pre-fader signal ([23-routing.md](23-routing.md)). An effect also writes `assets` and `state` the way an instrument does, when its machine has them; files without them load as before. |
| `kind` | `"bus"` for a bus (a group or a return: no instrument, no clips; its input is what's routed to it). Missing = an audio track. |
| `folded` | On a bus: `true` hides a group's members in the arrangement and mixer. UI state only; missing = unfolded. |
| `output` | index into `tracks` of the bus the post-fader signal goes to. Missing = the master. |
| `sends` | `[{"to": 10, "level": 0.5, "pre": false}]`: copies into buses, `level` linear gain 0–2 (1 = 0 dB), `pre` true taps before the fader. |
| `automation` | track automation lanes, see below. Optional. |
| `show_automation` | `true` shows the lanes under the track in the arrangement. |
| `stem` | the track's stem in an export, when set by hand: `on` (missing: every track that plays writes one, buses don't), `signal` `instr`\|`fx`\|`fader` and `channels` `stereo`\|`mono`\|`auto` (missing: the export's default). |
| `groove` | how the track plays its notes (docs/28 §Groove): `name` (`""` follows the song and its sections, `"NONE"` straight, or a groove), `amount` 0–1, `shift_ms` −50..50; missing: follows the song at 100 % |
| `freeze` | frozen (docs/28 §Freeze): `{"type": "audio", "source": <file>, "hash": "<hex>"}`, the audio that plays instead of its instrument, audio clips and inserts, and the fingerprint it was rendered at; a missing file loads it unfrozen |
| `time` | its own meter and tempo ratio (docs/28 §Polymeter and polytempo): `meter` `[num, den]` (its bars), `ratio` `[p, q]` (its beats run p/q as fast from each clip's start; clip content is in them); missing: the song's |

Signal flow per track: instrument (a bus: its routed input) → audio
clips summed in → effects in order → volume → pan → its output (the
master or a bus) and its sends → master subsonic filter (when on) →
master effects → master volume and balance → **master soft-clip** →
output. Routing that isn't a bus, is
duplicated or closes a loop is dropped on load with a warning
([23-routing.md](23-routing.md) §Semantics).

The subsonic filter (`SUB 30` on the master strip; `src/engine.zig`,
`Subsonic`) is a 4th-order Butterworth highpass at 30 Hz, 24 dB/oct:
−3 dB at 30 Hz, −24 dB at 15 Hz, flat above ~100 Hz. It sits before the
master effects so their detectors never react to energy nobody hears.

The master soft-clip is linear up to ±0.95 (−0.45 dBFS) and bends
smoothly toward ±1.0 above that (`src/engine.zig`, `MasterClip`; the
mode, soft, hard or off, and the knee are engine fields). It is a safety
net: samples at or below the knee pass untouched. A limiter ceiling
below the knee avoids this final saturation, but a sample ceiling does
not guarantee the same true-peak ceiling; check the exported file. (Until
2026-09-30 the knee sat at 0.7, −3.1 dBFS, where the memoryless curve
compressed quiet tracks under any loud one.)

### Automation

A track's `automation` is a list of lanes ([22-automation.md](22-automation.md)):

```json
"automation": [
  {"target": "inst:jn-cutoff", "points": [[0, 200, "curve", -0.5], [16, 6000], [24, 800]]},
  {"target": "volume", "points": [[24, 0.7], [32, 0.0]]},
  {"target": "fx0:delay-mix", "points": [[0, 0, "hold"], [16, 0.5]]}
]
```

- `target`: `volume` (linear gain, 0–1.25), `pan` (−1..1),
  `inst:<param id>`, or `fx<N>:<param id>` with `N` the effect's
  0-based position in `effects`.
- A point is `[beat, value]` or `[beat, value, shape, tension]`. Beats
  are song beats. Values are real units like `params` (switches: the
  option index). `shape` is `linear` (default), `curve` or `hold`, and
  shapes the segment to the next point; `tension` (−1..1, default 0)
  bends a `curve`, + = most of the change early.
- Points at the same beat make an instant jump. Before the first point
  the lane holds the first value, after the last the last.
- Interpolation runs in knob space, so a `linear` segment on an
  exponential knob sweeps evenly in pitch, as a drag does.
- Switch and integer lanes step (`hold`) whatever shape is written.
- One lane per target; a later duplicate, an unknown target or param id,
  and an `fx` index past the chain are dropped. Values are clamped.

### Clips

A **note clip**:

```json
{"type": "note", "name": "chorus", "start": 96.0, "len": 32.0,
 "notes": [{"pitch": 38, "start": 0.0, "len": 0.375, "vel": 112}]}
```

- `start` and `len` are in beats on the song timeline.
- Note `start` is in beats **from the clip's start**, not the song's.
  A note plays at `clip.start + note.start`. Only notes inside
  `[0, len)` play.
- `pitch` is MIDI (C4 = 60) and `vel` is 1–127.
- `chance` is an optional integer from 0 to 100 (default 100). A fresh
  play or offline render starts on pass zero. Each transport loop wrap
  advances the pass. Each draw depends on pass, track index, played
  onset in beats and pitch. With `"chance_link": true` (default false),
  the draw omits pitch, so linked notes starting together share it.
  Different percentages still use their own thresholds. Editing chance
  on a sounding note leaves its scheduled release intact. In slabkit
  use `clip.note("D4", 0, chance=60, chance_link=True)`.
- `expr` (optional): per-note expression, one point list per
  dimension, at most 8 points each, beats from the note's start, point
  shapes as in automation. After the note ends each holds its last
  value.
  - `pitch`: semitones from `pitch` (±48): `{"pitch": [[0, 0], [1, 0],
    [3.5, -7, "curve", -0.4]]}`. Every pitched machine plays it.
  - `gain`: dB (−48..+12, rest 0); the sampler and Unfairlight play it.
  - `pressure`, `slide`: 0..1 (rest 0.5 and 0); carried to machines,
    none uses them yet.
- `automation` (optional): clip lanes, the same form as a track's but
  with beats from the clip's start. While the clip plays they override
  the track's lane for the same target; where clips overlap, the one
  that starts later wins. Points past the clip's end are kept but
  don't play.
- `"id"` (either kind): the clip's stable id; a bounce's recipe names its
  source clips by it. A clip without one gets a fresh one.
- `"recipe"` (a bounced audio clip): how it was made, docs/27
  §Provenance.
- `"muted": true` (either kind of clip): the clip stays on the
  timeline but doesn't play: no notes, no audio, no clip lanes. A
  render's range ignores muted clips. `0` toggles it on the selection.
- At most 64 clips and 2048 notes per track.
- Clips on one track may overlap, and both play.

An **audio clip**:

```json
{"type": "audio", "name": "vox", "start": 16.0, "len": 8.0, "source": "recordings/take1.wav",
 "gain": 1.0, "start_sec": 0.0, "dur_sec": 7.5, "fade_in": 0.01, "fade_out": 0.2}
```

An audio clip can include `"tune_edits":[[100,225,55,-8]]`. Each
entry is a source interval in 10 ms frames (start inclusive, end
exclusive), a MIDI target (1–127, or 0 for automatic Tune), and integer
gain in dB (−24 to +12). Intervals are sorted and disjoint. The example
sets G3 and −8 dB from 1.00 to 2.25 seconds into the recording.
Absent or empty means automatic behavior. Edits are saved even when
Tune is off. TIME uses ordinary warp markers. See [Audio piano
roll](30-extract.md#audio-piano-roll).

`source` is the WAV, as a reference (§File references). `start_sec` is where in the file playback begins, `dur_sec`
is how much plays, and the fades are in seconds. `"reversed": true`
plays that window from its end back to its start; the fades and the
gain stay in clip time (a fade-in still fades the clip's first
moments). A missing file keeps the clip, which then plays silent.

An optional `"vocal_level": {"amount": 50, "limit": 6}` enables vocal
leveling. Amount is 0–100 percent and limit is 0–12 dB in either direction.
Omission leaves the original dynamics intact. Slab rebuilds the gain curve
from the source on load. See [Vocal leveling](30-extract.md#vocal-leveling).

### File references

Every file a project, preset or rack names is a reference
([25-storage.md](25-storage.md) §Roots; `src/storage.zig`):

| Written | Means |
|---|---|
| `factory:machines/concoction/assets/kick.wav` | what slab ships: `$SLAB_FACTORY`, else the working directory (a dev build runs from the repo) |
| `lib:vcsl/Marimba/marimba.sfz` | a sample pack under `$SLAB_LIBRARY`, default `<home>/Library` |
| `user:Wavetables/growl.wav` | the home folder, `$SLAB_HOME`, default `~/Music/Slab` |
| `tables/bass-wt-a.wav` | relative to the project: inside the package, or a bare file's folder (`project:` says the same) |
| `/Volumes/x/kick.wav` | absolute: under none of the roots |

A project save writes each file under the root that holds it most
closely (the library before the home folder it sits in), and relative to
the project's folder for files inside it. Undo snapshots and presets
never use the project-relative form, so they don't depend on where the
project is.

## How the machines interpret notes

- **Poly machines** (`voices` > 1 in the dump: juno2, fm86, rhodes,
  sampler) take the oldest released voice for a new note, and steal the
  oldest held one when all voices are busy.
- **Mono machines** (ms20, cream) play one note. A note that starts
  while another is held is **legato**: it moves the pitch (gliding if
  the glide/portamento param is up) without retriggering the envelopes.
  Releasing it falls back to the newest still-held note. To retrigger,
  leave a gap. To slide, overlap the notes slightly. Chords on a mono
  machine play one note.
- **Drum machines** (`note_pitch` in the dump; drum2) map pitch to a
  voice. drum2 uses the pitch class, so any octave works: C kick,
  D snare, D# clap, F# closed hat, A tom, A# open hat (canonically
  36, 38, 39, 42, 45, 46). The open and closed hats share a voice, so
  one chokes the other. Velocity feeds the kit's ACCENT param.
- The **sampler** plays its keymap, `instrument.assets.smp`, or the
  bundled pluck without one. The keymap comes from one of three sources:
  - **a WAV:** one zone over the whole keyboard. Its root and loop come
    from the file's `smpl` chunk; without one, ROOT (`smp-root`, a MIDI
    note) sets the root.
  - **an SFZ file:** regions with `sample`, `key`/`lokey`/`hikey`,
    `pitch_keycenter`, `lovel`/`hivel`, `tune`, `transpose`, `volume`,
    `pan`, `loop_mode`, `loop_start`/`loop_end`, `group`/`off_by`,
    `seq_length`/`seq_position` (round robin, counted per key),
    `region_label`/`group_label` (the zone's name) and `<control>
    default_path`. `trigger=release` regions play at note-off, in the
    same voice as the note, from a second playhead beside the body's
    release: same key, velocity and round robin, pitched with the note,
    `rt_decay` dB quieter per second held, unfiltered. Other triggers
    and generators are skipped.
  - **a Fairlight `.VC` voice:** its 16,384-byte 8-bit RAM (at 0x1500)
    and its segment loop, as one zone of rate 0: the Unfairlight plays
    it at RATE, the sampler as 24 kHz. Its Page 7 (NAME.CO) isn't read
    here: tools/library/cmi.py folds it into the voice's preset.
  - **a folder:** if the file names contain notes (`Piano_C4.wav`,
    `A#3`, C4 = 60), each sample covers the keys half way to its
    neighbours, and several files at one root split the velocity range.
    If none do, the folder is a drum kit: one one-shot per key, placed
    by General MIDI keywords (kick 36, snare 38, clap 39, closed hat 42,
    open hat 46, …) and then on free keys from 36. The hats share a
    choke group.

  Up to 256 zones. Stereo files are folded to mono. One-shot zones
  ignore note-off. A kit's keys are named after its zones in the piano
  roll; a preset that carries `assets` can carry `zones` too.

  Sampler stores the optional roll display override under
  `instrument.zones["slab.sampler.piano-roll.gutter-mode"]` as `"piano"`
  or `"names"`. This key exceeds the 31-byte zone name limit. Missing or
  unknown values mean automatic selection. Single-key maps use named
  lanes unless their non-release samples are gated and the names identify
  at least three pitches matching the keys modulo octaves.

  Sampler stores optional range overrides per region under the sound
  name in `instrument.zones`. For example, `"map":[null,[48,60,64,127,55]]`
  keeps the first region of that name unchanged and remaps the second.
  Entries follow occurrence order within the name. The five integers are
  low key, high key, low velocity, high velocity and root, all inclusive
  MIDI values from 0 to 127. Root −1 follows the machine ROOT control.
  A missing map, null entry or invalid range uses the source mapping.
  Gain, tuning, decay, tone and choke still apply to the whole sound.

## Where loading fails silently

The loader is lenient on purpose (a livecoded machine that fails to
compile must not take the project down), so mistakes don't raise
errors:

| Mistake | Result |
|---|---|
| unknown machine id | the track loads with a silent instrument; an unknown effect is dropped |
| misspelled param id | ignored |
| value out of range | clamped |
| switch given its option *value* instead of its index | clamped to an index, so the wrong option plays |
| note outside the clip | never plays |
| more than 16 tracks | the load fails |

`tools/slabkit` checks all of these against `slab --describe` before
writing a file.

## Not in the format yet

Tempo changes, sends and returns, sidechain, and the meter
map's accent groups.
