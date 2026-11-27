# Changelog

What changed in each Slab release, newest first. Each release's notes on
GitHub are its section here (`tools/release.sh` copies them), so add to
**Unreleased** as you go: what a user can now do or will notice, not how.

## Unreleased

- **MIDI sources play their own tracks.** Right-click a track's R and set
  MIDI in to a connected device: its notes play the track whether or not
  it is selected, and REC records them into its own clip. Several sources
  play several tracks at once, so a program that publishes a source per
  part (undertone's `-midi-split`) plays a whole arrangement live.
  Sources no track listens to play the selected track, as before. When a
  device goes away only its notes let go, and the sustain pedal and
  all-notes-off now act on their own channel.

## 0.0.27 — 2026-12-27

- Try the experimental Linux ARM64, Linux x86-64 and Windows x86-64
  desktops. Each archive includes the factory sounds and two demo songs.
  Open a project, try live playback or render a WAV from the command line.
  Both x86-64 builds require SSE4.1, AVX and FMA3.
- On Windows, use native file dialogs and set `SLAB_NULL_AUDIO=1` for
  silent editing on machines without a sound device.

- Play four velocity layers of recorded snare taps with Night Brushes
  in Session Kit. Each layer cycles through three takes.
- Try Pryzmat on Ju-Know, Horyzont on Juniper-8, Zenit on C-Beam and
  Turbina on SM-24 for glassy pulses, wide strings, an expressive lead
  and filtered wind.

- Session Kit pairs a Wilkinson ride for funk or a DRSKit ride for jazz
  with a Muldjord crash and the original hi-hats. Play 53 for the bell.
  These cymbals require attribution under CC BY 4.0 (see NOTICE). Choose
  the new `vcsl` preset for the all-CC0 recordings.

## 0.0.26 — 2026-12-24

- Open two new Fretwire demos in songs, Loose Change (funk) and Riptide Motel (surf rock).

- Explore seven Fretwire Guitar presets with humanized pick contact, fretting and strum timing.

- Bring out the fundamental of ringing Fretwire chords with FUND, as in the Pocket preset. HUMANIZE now varies how each string stops.

- Play dead strokes and ringing chords on one Fretwire Guitar patch with DEAD VEL.

- Automate Fretwire Guitar’s WHAMMY bar across a chord, even as the strings ring out after release.

- Shape Fretwire Guitar notes with palm muting, pick direction and feedback on the GUITAR page.

- Fretwire Guitar’s HUMANIZE now shapes the pick release, harmonic decay
  and delayed finger vibrato on high fretted electric notes.

- Convo now plays the wet signal on time at zero predelay. Projects
  with this setting lose the unintended 19,456-sample delay.

- Ampstack adds STACK for asymmetric high-gain guitar and PORT for bass
  with a dedicated 4x10 response. Existing voice selections are unchanged.

- Drag Ampstack’s mic across the cone or back from the grille. The rig
  display shows the selected speakers, drive and tone response. Existing
  projects open at the original close distance.

- Open TUNE on a monophonic audio clip to edit detected notes on piano
  keys. Drag notes in pitch, Shift-drag for gain, or choose TIME to move
  a note boundary. Switch ROLL off to inspect the pitch trace.

- Choose CHORD → COMP to harmonize against the other piano-roll tabs.
  Audition eight alternatives, choose a register and draw the voicing
  into the active clip.
- Switch piano-roll layers with the clip tabs. Draw notes and start box
  selections directly over ghost notes without switching clips.
- Set note chance in the piano roll, link chord tones, preview adjustable
  timing and velocity humanization, and edit clip automation over the grid.
- Draw scale-aware chords, mirror selected notes in time or pitch and
  humanize velocity alone. Choose smooth, page or off for playhead follow.
  Pan during playback to pause following and press RESUME to return.
- Tame sharp consonants with De-Esser, a stereo insert with two factory
  presets and a DIFF mode to audition what it removes.
- Balance sung notes with LEVEL in the audio clip editor. Set the amount
  and maximum dB change independently of TUNE.

- Pinch to zoom and scroll to pan in Sampler, the arrangement, clip editors
  and timeline minimaps. Option-pinch changes piano-roll row height. The
  piano roll zooms in eight times further. Sampler also has − and + buttons.

- Sampler’s new MAP view shows incoming hits and lets you move samples,
  edit key and velocity ranges, and set root notes. Shift-drag to move a
  stack of layers. Projects and presets keep your edits. On WAVE, drag
  the blue loop grip to set the crossfade in milliseconds.
  ROLL switches between automatic detection, piano keys and named lanes.
  Weresax now opens with piano keys by default.

- New demo song **Knuckle Run Quartet** pairs the Knuckle Bass solo with
  Fretwire Guitar, Rhodes and Session Kit. Open `songs/knuckle_run_quartet.slab`
  to explore the arrangement and mix.

- Fretwire Guitar gains pick flex, humanize, adjustable upstrokes and
  downstrokes, a high-G ukulele body and six electric and acoustic presets.
  Bends now stay on the original guitar string as pitch rises. Turn up
  PLANES for two coupled directions of string vibration on held notes.

- Fretwire Bass is now Knuckle Bass. Existing songs still load.
  Velocity can switch fingerstyle to thumb slap or pop. Pops now rattle against four modeled frets.
  HUMANIZE adds small variations in touch, finger noise and a hint of
  vibrato on held notes. Choose FRETLESS for continuous slides without
  fret clicks. Try Pocket Switch and Velvet Line.

- Fixed playback interruptions when one busy track made Slab restart
  the audio device despite plenty of time left in the audio buffer.

- Hammerwork Grand blends velocity-layered Kawai attacks and damper
  recordings with its physical strings and soundboard. The pedal now
  excites shared sympathetic strings. Six new hybrid presets join the
  updated default. Pure Strings and older projects keep the original model.
  Sustained chords use less CPU without shortening the ringing strings.

- Sampler adds waveform zoom, zero-crossing snap, end trim, loop crossfades
  and up to 32 keyboard slices. AUTO shows the file’s active loop.
- Unfairlight can reverse, flip, swap or repeat segments of voice RAM.
  Both samplers show playback cursors and include eight new After Hours
  presets each. Existing patches default to full length, one slice,
  zero crossfade and unmodified segment order.

- Session Kit (formerly Skinwork Kit) uses recorded hits with velocity layers,
  alternating takes and a wires-on/off snare blend. Existing projects
  keep their note maps and controls but will sound different. Simultaneous
  strikes now keep inactive sample readers inside the sample pool.

- Rhodes E-Piano adds STAGE touch and eight Stage presets. Hard strikes
  settle faster into the sustained tone. ORIG keeps the existing response.

- Squelch 33 starts on a diode ladder with eight Warehouse presets.
  HOT and WET keep their saved mode numbers and original sound.

- FM-7.11 gains Nightshift, 20 velocity-sensitive factory voices covering
  slap bass, tine pianos, bells, mallets, brass, harmonica, organ and pads.

- FM-7.11 no longer clicks on the first note of each voice in DX7 and
  DX7 II mode. Modern is unchanged.

- Verb opens on a dense Hall. Room and Hall gain smoothly wandering delays,
  Bloom shapes the onset in all three spaces, and Afterglow adds 12 presets.
  Existing projects retain their original reverb.

- Mog Passenger gains 16 factory presets in Wildwood. Try Walnut for stereo bass.

- SM-24 gains 16 factory presets in Basalt. Try Deep Fault for K35 sweeps.

- Ju-Know gains 16 factory presets in Sodium. Try Bottle Green for resonant plucks.

- C-Beam 80 starts in M BOARD mode with independent oscillator starts,
  per-board envelope timing and revised resonant filters. Older projects
  retain CLASSIC. The 16 Nocturne patches include pressure-sensitive
  brass, strings, keys and metallic textures.

- Juniper-8 starts in IR3109 mode. Try both filter slopes and the 18
  new Aurora presets. Restored the second oscillator on 13 factory
  patches and adjusted Lo Brass and Lo Strings against recordings.
  Older projects and user presets keep their Classic sound.

- Profit-5 gains Halation, a bank of 40 REV 3 presets including eight
  basses, eight plucks and five dark textures. Each includes a playing tip.

- Profit-5 starts on REV 3, with fuller low notes, a more open top end,
  independent oscillator starts and a four-pole filter that sustains
  deep resonance. REV 3 also smooths hard sync, rounds off stacked
  waveforms and adds more bite to audio-rate Poly-Mod. AGE varies
  envelope timing across voices. Try the new Slow Sync Sweep factory
  preset on a held chord. Saved patches keep their existing filter.

- Fresh Mog Passenger instances start with ANALOG oscillators and the
  SWEET ladder. Older patches keep their original circuit choices.

- Prism adds two-band stereo width, a bass mono filter, optional phase
  dispersion and slow panning, a live vectorscope and mono/side monitoring.
  Try the four presets or open the nine-track Halation demo.

- The unison panel shows each voice's pitch and pan. Pick a stack size
  to resize the voice pool and use a wider stereo distribution. Existing
  stacks retain their original sound, including the former WALL option.

- Mog Passenger adds SPREAD for stereo oscillators within a single voice.
  It defaults to zero so existing patches keep their sound.

- Mog Passenger adds three bass presets. Try Highwater for sweeping
  legato lines, Undercurrent for sustained low notes and Piston for
  short, separated notes.

- Mog Passenger adds Swell, a soft bass with legato glide. The Bloom
  instrument rack layers a centered Passenger bass with two detuned
  voices that open slowly on either side.

## 0.0.25 — 2026-12-18

- DS-404 adds kick impact, click length and pitch curve, snare shell
  level, crack and pitch bend, hat noise, and tom bend time and click.
  Try the four new kits, Studio Cut Rack for a gated backbeat, or
  Short Fuse Arc for a layered snare on D2.
- Racks show lane zones, gain, pan, mute and solo together. Open MACROS
  to see named knobs and edit their destinations and ranges. Slabkit
  now enforces the same eight-lane limit as Slab.
- Mog Passenger adds 12 presets, including Amber Thread’s three voices
  and Soft Current’s lighter bass. The panel groups each envelope with
  its graph and shows oscillator ranges and waveforms by name.
- Passenger adds ANALOG oscillator shapes, a SWEET ladder for low drive,
  BODY saturation and velocity-sensitive filter contours. Existing
  patches retain their original sound.
- SM-24 Mono now offers K35, OTA and ACID on the panel, VCO1 noise and
  eight new patches, including slow resonant bass sweeps. Existing mode
  indices retain their original sound.
- New Ju-Know instances and 21 factory patches use the IR3109 filter.
  FILTER groups CUTOFF and RES with a MODE menu. CLASSIC and A are now
  called SOFT and OPEN. Shape the attack with COLOR. Four new
  patches cover bass, plucks, brass and pads.
- New Chorus instances use a calibrated TONE cutoff. Older projects keep
  their original Ju-Know filter and Chorus response.


- Juniper-8 shows inverted and key-following envelopes. C-Beam 80 shows
  both channels’ filter and amp envelopes. FM-7.11 highlights the current
  stage and shows the four rate/level pairs for each operator and pitch.
- DS-404 shows six live envelopes, including separate open and closed hats.
- Concoction has a narrower panel, aligned oscillator controls, a pitch
  envelope display and separate labels for built-in modulation routes.
  Pressure and Slide are now draggable sources.

- Concoction now follows tempo for all LFO divisions. Existing patches
  using 1/16, 1/32, 1/16D, 1/8T or 1/16T previously used RATE in Hz.
  Select HZ to keep that timing. FREE mode now aligns 1/8 to the beat too.

- SM-24, Ju-Know, Profit-5, Mog Passenger and Concoction show live
  envelope stages and levels. Filter and amp curves have separate
  displays. SM-24 also shows filter delay and amp hold.

- Skinwork Kit aligns six drum channels under a live twelve-piece MIDI map.

- Verb shows four beats of input and stereo reverb alongside a selectable
  decay estimate. Tape shows bandwidth, head bump and hiss as you edit.
- Compressor meters now sit above the curves. Bus labels timing and filter
  units. Multi shows crossover frequencies and meters upward compression
  in blue.

- Rotary Speaker, Phaser and Tape Echo show rotor motion, stereo sweep
  and tape position during playback. Modal Bank shows tuning and mode
  spacing. Sideband shows both channels in Hz. Eleven effects now take
  less horizontal space in the bay.

- The arpeggiator shows recent notes, explains the play order and marks
  the current step on numbered pads with a symbol key.
- More compact Chorus, Delay and Verb panels show the BBD sweep, stereo
  echo timings and estimated decay times by frequency band.
- **Repeat Fibonacci /8 here** cycles through 2, 3, 5, 8 and 13 eighth
  notes from the chosen bar until the next meter change. The transport
  now displays the meter at the playhead.

- The instrument note LED now flashes on tracks 17–32 too.
- Large note arrangements use less UI time during playback by reusing unchanged note data.
- Smoother arrangement and mixer redraws during playback, especially in dense projects with many clips.
- **No stuck notes when a MIDI source goes away.** Unplugging a device,
  or quitting a program that sends MIDI, lets go of the notes it held,
  even with other devices still connected.
- **No stuck keys when tracks move.** A key held while a track is moved,
  deleted, grouped, duplicated or inserted (a bounce) above it now lets go
  when released, instead of sounding until panic.
- **Long-held keys keep their tail.** Stopped, a key held past 30 s on a
  track that feeds a bus or send now rings out after release instead of
  being cut.
- Slab and slabkit now support 64 tracks per project, including buses.

## 0.0.24 — 2026-11-16

- **Rhodes E-Piano barks.** The pickup is refitted to a sampled 1977
  Mark I: hard notes swing past the pickup and growl, most in the bass,
  soft ones stay round, the bell ping is as faint as the real one, and
  notes ring as long as the instrument's. All four presets are redone.
  DRIVE and BELL mean something different now, so saved Rhodes parts sound
  different.
- **Fretwire slaps.** BUZZ is now the frets themselves: a string that
  swings far enough hits the last fret and rattles. A new SLAP knob is a
  thumb that drives the string onto the fret, and the `slap` preset plays
  the low strings thumbed and E2 and up popped from one track; `thumb` and
  `pop` are each alone. Projects and presets with BUZZ above 0 sound
  different (it used to be a soft limiter); BUZZ 0 is unchanged.
- **Fretwire's fingered bass rings like the recording.** The `default`,
  `p-bass`, `fingers-bridge` and `pick` presets (and the DECAY, HF DEC and
  KNEE defaults) are refitted to a sampled roundwound bass: the low
  mids sustain longer and the top dies sooner. Saved projects keep their
  own knob values; ones that load these presets by name sound different.
- **Skinwork Kit**: the cymbals and hats are rebuilt as three ringing
  plates with real nonlinear coupling and no noise. They are bright from
  the hit, hard hits bloom, a second hit adds to a cymbal that is still
  ringing, and a closed hat chokes an open one. Kick, snare and tom
  overtones now die faster than the fundamental. Projects that use the kit
  will sound different, and each piece's level has been retrimmed.
- **Magnet Zither**, a new instrument: ten strings in one of seven tunings,
  plucked from the keys, and two spinning magnet discs that make them drone
  with no note held. Sweep a disc's SPIN to walk through the tuning's
  partials. **Magnet Zither FX** is the same strings as an insert that
  answers the notes in whatever you feed it.
- **Tape Echo**, a new effect: a tape loop past four playback heads. Short
  loops are a multi-head echo, SWELL smears the heads into a wash, long
  loops are sound on sound, and FREEZE holds the tape. Changing SPEED bends
  the pitch while the motor catches up, with wow, flutter, hiss and pops to
  taste.
- **Tonewheel Organ**, a new instrument: 91 wheels that never stop, nine
  drawbars you can automate, percussion, scanner vibrato and chorus, key
  click that follows how hard you play, leakage and a preamp drive.
- **Rotary Speaker**, a new effect: a treble horn and a bass drum turning
  in front of two microphones. Switch SPEED between STOP, SLOW and FAST
  and the horn follows in a second while the drum takes four or five.
- **Tune no longer roughens a voice.** A tuned voice kept a gritty,
  bad-microphone edge in its upper harmonics; it now sounds as clean as
  the take (harmonics-to-noise at or above the source's on speech, from
  up to 2.6 dB below). Analysing a take for Tune takes about a third
  longer the first time.
- **Tune moves a voice's formants.** The tune row's new **FORM** control
  (±12 semitones) shifts a tuned clip's resonances without changing its
  pitch: up for a thinner, synthetic voice, down for a darker one.
  slabkit: `audio(…, tune=…, formant=3)`.
- Add an experimental sound-matching dataset generator with paired Slab
  projects, correction labels, generation timing and disk-space guards,
  plus local correction-model training, controlled ablations, auraloss-guided
  parameter refinement and a local web app for fast blind listening labels.

## 0.0.23 — 2026-11-04

- **Notes don't get stuck.** A note no longer hangs when you edit a clip
  while it plays (deleting, adding, moving, retuning or shortening notes
  under the playhead), when the arpeggiator is switched on or off, added or
  removed mid-note, when a key is held through a stop, when the editor
  moves to another track while a key sounds, or in a rack lane playing
  two keys. A seek or a loop ends the arpeggiator's notes too.
- **Stopped, a note rings out.** A note played with the transport stopped
  sounds until its tail has died away, instead of cutting off three
  seconds after the key went up, and a track that sends to a bus (a send
  reverb, a group) is heard through it. Something that never dies away
  (a drone) fades out after 30 seconds and doesn't come back on the next
  play.

## 0.0.22 — 2026-11-02

- **CONVO, a convolution reverb.** Play a track through a recorded or made
  space: an impulse response, any WAV. It ships with a synthetic stereo
  hall and a bowed cymbal that every note swells through, and takes
  PREDELAY, LO CUT, HI CUT, WIDTH, LEVEL and MIX. Effect machines can ask
  for an impulse response of their own (docs/49).

- **Unison can be a wall.** The UNI panel has a WALL switch. On, a stack
  gets louder as voices are added (about +6 dB at 5) instead of staying at
  one voice's level, and its voices spread across the stereo field in
  pitch order, so the channels beat apart and the stack sounds wider.
  Off by default; existing projects sound the same.
- **Menus scroll.** A menu or submenu taller than the window (a bank of
  128 presets) scrolls with the wheel, the arrow keys and PgUp/PgDn, with ▴ and ▾
  marking more rows; the rows per menu went from 72 to 256.
- **Ambika.** A new instrument after Mutable Instruments' six-voice polysynth,
  ported from its firmware: two digital oscillators with 38 shapes (the CZ
  family, FM, vowel, 16 wavetables), a mixer with sync, ring, xor, fold and
  bit cross-modulation, a sub-oscillator or transient, noise, fuzz and a
  sample-rate crusher, then a four-pole filter, three envelopes, four LFOs
  and the 14-slot modulation matrix with four modifiers. Values are the
  hardware's. It ships with ten presets of ours and the 358 programs of the
  unit's golden card. The SVF board's band- and high-pass and tempo-synced
  LFOs are not in yet (docs/48).

## 0.0.21 — 2026-11-02

- **MP3 export.** The Export sheet's FORMAT has MP3 at 128, 192, 256 or 320
  kb/s (44.1 or 48 kHz), with title, artist, album, year and BPM tags, for
  the mix and for stems. From the command line, `--render out.mp3 --kbps 192`.
  It's built in: nothing to install.
- **Exports, bounces and freezes no longer freeze the window.** Starting one
  while Slab is still analyzing audio used to block everything until the
  analysis finished; now the window keeps drawing ("Analyzing sources…") and
  the export starts by itself. A render that stops advancing is reported in
  the status line and in `slab.log`, and quitting no longer waits forever for
  it: the project is saved for recovery and Slab exits after five seconds. A
  failed export setup can no longer leave the Export sheet busy for good.
  `slab.log` now also records the GPU, the display's scale, and a note when
  the window stops drawing, for reports of freezes and misdrawn screens.

## 0.0.20 — 2026-11-02

- **Updates from GitHub.** Slab checks for a newer release when it starts and
  turns the SLAB logo into an UPDATE offer. In Slab.app, UPDATE downloads the
  release, checks it and swaps it in on a restart; Homebrew installs get EXIT &
  UPGRADE, which quits, runs `brew upgrade` and reopens Slab. SKIP passes on a
  version, a switch turns the check off, and About has an UPDATES button to
  check now. (Updates are offered from 0.0.20 on: earlier versions can't check.)

## 0.0.19 — 2026-11-01

- **Drum lanes you can read.** On a kit the piano roll's key column widens to
  fit the lane names, and the key button cycles ALL KEYS, KIT KEYS and CLIP
  KEYS, which shows only the lanes the clip has notes on, top aligned. Kits
  open on KIT KEYS.
- **Clips show their notes at a readable size.** A clip on a track draws its
  notes over its own pitch range instead of a fixed one, so low notes no
  longer squash into a line.

- **Metronome.** CLICK on the transport bar clicks on every beat while
  playing, with a slider for its level. It follows the meter, including odd
  and changing ones: the downbeat and each group start are accented. It is
  heard live only: never in bounces or renders, and not through master effects.

- **A tidier transport bar.** AUTO moved into the input menu (the caret beside
  REC, which lights red while automation recording is armed). KEYS and LEARN
  are single buttons that open into their controls only when on. On a narrow
  window the bar gives up the stats, then the master meter's width, the song
  length and those buttons, in that order, instead of cutting off its right end.

## 0.0.18 — 2026-11-01

- **Song length and a time readout.** The transport bar shows the song's
  length in minutes and seconds next to the position (tempo changes and
  ramps counted, up to the END marker or else the last clip). Click the
  position to switch it between bar.beat.sub and minutes:seconds.
- **Overlapping clips are marked, and ⌘T trims them.** Where a clip lies
  over another on a track, a hatched strip along its foot shows the stretch
  it covers. ⌘T (or "Trim overlaps" in the clip menu) cuts the clips on the
  tracks you have selected so none overlap: the one on top keeps its
  stretch, and a clip lying wholly under another goes.
- **Velocity stems of a chord are separate.** In the piano roll's velocity
  lane the notes of a chord used to sit on one line, and only the topmost
  could be grabbed (anywhere along its whole length). Now they fan out side
  by side where there is room, and where there is not, the lowest draws in
  front; a click picks the stem whose cap is nearest the pointer, and only
  the stem itself is a target.
- **Box select scrolls.** Drag a box on the tracks or in the piano roll to
  the edge of the view and it scrolls along (faster the
  further out), so you can select past what is on screen.
- **Pinch to zoom.** On a trackpad, pinching zooms time around the pointer
  in the arrangement, the piano roll and the audio editor; ⌥-pinch sizes
  the piano roll's rows.
## 0.0.17 — 2026-11-01

- **Your work survives a crash.** Slab saves a recovery copy of the project
  every 30 seconds while it has unsaved changes, the untitled project
  included, and restores it at the next start (docs/46).
- **Logs and crash reports.** Slab keeps `~/Library/Logs/Slab/slab.log` and
  writes a `crash-*.txt` with a backtrace when it crashes; send that folder
  with a bug report (docs/46).
- **Undo and redo are fast.** They used to rebuild every machine in the
  project and could stall for seconds; now only the tracks an edit touched
  are rebuilt, and your track and clip selection stays.
- **Moving several clips keeps their layout.** A selection dragged to other
  tracks shifts as a whole (it stops at the first or last track instead of
  squashing), and a ghost of each clip shows where it will land. Box-selecting
  on the tracks also selects the automation points inside the box, and
  selected points move together with clips or with each other, across lanes.
- **The machine menu is A to Z with marks.** "+" and the replace menu list
  every machine alphabetically, racks included, with a mark for instruments,
  effects and presets (and the arpeggiator).
## 0.0.16 — 2026-10-31

- **An arpeggiator, in a new note slot.** Every instrument track can take
  a note machine ahead of its instrument: "+" in the machine bay, then
  ARPEGGIATOR. Nine modes, rates from 1/4 to 1/32 with dotted and triplet
  values, 1 to 4 octaves, gate, swing, humanize, accent, latch and a
  16-step rest/note/accent/tie pattern. It arpeggiates clips, KEYS and a
  MIDI keyboard, locked to the song's beat, and is saved in the project
  (docs/45).
- **MIDI keyboards and pads.** Plug in a MIDI device and it plays the
  selected track at its own velocity, and REC records it into a clip,
  with or without KEYS on. LEARN on the transport bar binds a knob to the
  control you last touched, a pad to PLAY/STOP, STOP, REC, LOOP, track
  or knob-page steps, or a knob to one of the eight knob slots, which
  drive the selected instrument's controls a page at a time. An Akai MPK
  mini 3 works out of the box (docs/44).
- **A loudness stage for the master.** The FX Rack has a new `master-loud`
  preset: glue compression, a diode clip that rounds off the peaks, and a
  limiter, behind four macros. LOUD drives the clip and the limiter
  together, so the mix gets denser instead of just hotter: on neon_tide it
  takes -13 LUFS to -11 at the default, -9 at 0.8 and -8 at full, with the
  peak-to-average gap falling from 15 dB to 11. GLUE, CLIP and CEIL
  trim it. Put it last on the master.
- **The machine menu shows every machine again.** The "+" and replace
  menus stopped at 40 rows, so FX Rack, Rack and the newest effects (the
  harsh pack) were cut off the end. The cap is 72, and "+" on the master
  lists effects only. Dropping an effect or rack preset from the browser
  onto the machine bay while the master is selected now lands on the
  master chain, not the first track. In the mixer, dropping a preset on a
  strip (a track, a bus or the master) loads it there.

## 0.0.15 — 2026-10-22

- **The SM-24 Mono has a patch panel.** Its new PATCH page holds four
  cords. Drag a jack from the dock onto a ringed knob (LPF CUT, HPF CUT,
  PW, VCO2 PITCH, LVL, MG FREQ), or pick SRC and DEST on a cord row. The
  jacks are FENV, AENV and AENV inverted, MG, MG PUL, S&H, NOISE, KBD, VEL,
  PRESS, VCO1, VCO2 and VCA OUT. The cords run at audio rate, so VCO2 can
  FM the cutoff and the output can feed back into the filter. A patch
  with no cords sounds exactly as before. Five new patches show it off
  (`patch-*`), with the demo `songs/ms20_patch_bay.py`.

- **Squelch 33, an acid bassline synth.** A new mono machine built on the
  HOT/WET filter the SM-24 Mono used to have: one SAW or SQR oscillator,
  CUT, RES, ENV MOD, DECAY, ACCENT and SLIDE. Loud notes (the `!` in a
  slabkit seq) are accented: louder, brighter, and a run of them climbs
  higher with RES up. Overlapping notes slide. Presets: `classic-squelch`,
  `square-bounce`, `wet-scream`, `round-line`; demo `songs/squelch_acid.py`.

- **SM-24 Mono sounds like an MS-20.** Its LPF MODE gains **K35** and
  **OTA**, the early and late MS-20 filters. Bass stays full at any PEAK,
  the peak sits on CUT, and both the HPF and LPF resonate up to
  self-oscillation. K35 is the default: grittier and lopsided when driven.
  OTA is cleaner and sings. HOT and WET are still there for the acid
  sound. New presets: `k35-scream`, `k35-round-bass`, `ota-singing-lead`.
  A new SM-24 starts from a re-voiced init patch; saved songs and presets
  keep their mode and sound as before.

- **A harsh effects pack** (docs/43).
  - **Octaver** gives one and two octaves down the way analog divider
    pedals do, with a GLITCH knob to make it chatter, plus an
    Octavia-style octave-up fuzz.
  - **Wobble** is a filter or wah swept by a synced LFO, a 16-step
    sequence, the playing's envelope (auto-wah) or a pedal, and doubles
    as a tremolo or gate.
  - **Folder** is an anti-aliased wavefolder.
  - **Grinder** stacks ten distortion curves up to four deep, from a
    rounded overdrive to a dead zone, with sizzle, bass-driven flux and
    phase distortion.
- **Harsh rigs.** Twelve FX Racks under `harsh/`, among them Wobble
  Oktaver, the distortion-chorus-distortion Sandwich, Octavia Portal,
  Kodiak (big, gnarly bass), Cross Bass (Justice-style) and Four Slot.
  `songs/kodiak_club.py` is a demo built from them.
- **OTT and Supercharge.** Multi's RATIO now reaches 100 and its UP 4:1,
  with an OTT preset; Char has a Supercharge preset.
- **Chorus can choke.** FEEDBACK, WET HP and INVERT go past the Juno:
  inverted at half mix, it hollows out a distorted bass for a second
  distortion to bring back. Existing chorus settings sound the same.

- **Building from source needs Zig 0.17.** 0.16 no longer builds Slab,
  and 0.17 no longer fails on the build script (#3).

- **Rigs.** Rack and FX Rack sit under a RACKS heading in the machine
  picker, with factory rigs in their preset menus: Fretwire Clean Rig and
  Crunch Rig, Bass DI + Amp, and Parallel Squash (an FX Rack). A rig
  opens folded to its named macro knobs; the fold button shows the lanes.
  The old split and layer racks are rewritten as lanes.
- **Group into a rack.** Shift-click devices in the bay to select a run,
  then ⌘G moves them into a new Rack (or FX Rack) with their settings and
  automation; ⌘⇧G on a one-lane rack takes them back out. ⌘G still groups
  tracks when no devices are selected.
- **Rack panel.** KEY, VEL and CHAIN tabs edit each lane's zones as bars,
  inserts reorder by dragging their title strip, MAP outlines every
  control it can map, and turning a mapped control by hand moves its
  macro.
- **Automate inside a rack.** Controls of the machines in a rack's lanes
  now get automation lanes, named with the machine (`AMP2 GAIN`), and
  they keep working when lanes or inserts move. Files write them as
  paths such as `fx1/2.1:amp-gain` (docs/22).
- **slabkit builds racks.** `rack()`, `.lane()`, `.macro()` and `.map()`
  make racks in Python, `song.track("Bass", "rack", "bass-di-amp")` loads
  a rig, and `slab --describe` lists Rack and FX Rack with their macros.
  `songs/rack_rigs.py` is a demo.

- **Rack macros.** Racks and FX Racks get eight macro knobs (`rk-m1`…`rk-m8`)
  and a CHAIN control that automate like any knob. MAP, then click a
  control inside the open lane (or a lane's LV or PN), puts it on the
  picked macro; each mapping has a MIN and MAX in the control's own units
  and an optional formula such as `x^2` or `x * (1 - m4)`. A macro can
  drive a rack nested inside. Mapped controls light their automation LED
  and follow the macro smoothly, and macros save with the rack's presets.
- **Headless renders play Racks.** `slab --render` and `--stems` rendered
  a track with a Rack on it as silence; they now load it as the app does.

- **Rack lanes take effects, and there's an FX Rack.** Each lane of a Rack
  now holds a chain: its instrument and up to 16 inserts, shown beside the
  lane list the way the bay shows a track's, each with its own preset
  menu, bypass, replace and remove, and + to add one. The new FX Rack goes in an effect slot and runs its
  lanes in parallel on the track's signal; an empty lane is the dry path.
  Lanes get SOLO, racks fit inside racks three deep, and a lane with a
  latent insert no longer smears against the others: the rack lines them
  up and reports the latency. Old racks open and sound as before
  (docs/42).

- **Hammerwork Grand, a physically modeled piano.** Felt hammers strike up
  to three detuned strings per key, which ring into a soundboard through
  a moving bridge. Velocity changes the tone the way a real hammer does,
  bass and treble keep their own inharmonicity and decay, and the
  unisons give the piano's two-stage decay. PEDAL lifts the dampers on
  held notes too. Six presets. See docs/41.

- **Skinwork Kit, a physically modeled drum kit.** Kick, snare with
  rattling wires, side stick, three toms, closed, pedal and open hats,
  crash, ride and ride bell on the GM drum map. Toms and kick drop in
  pitch when hit hard, cymbals bloom into a wash, and a closed hat chokes
  an open one. Five presets. See docs/41.

- **Fretwire gets pickups, wiring and bodies.** The bass and guitar have
  a second page. Choose the neck pickup, the bridge pickup, both, or both
  out of phase. Pick single coil, P-90, humbucker or split coil, and set
  how close the magnets sit. Real tone and volume pots roll the tone into
  the mids and clean up an amp's drive. The strings now share a body,
  SOLID, SEMI, HOLLOW or ACOUSTIC, that colors their decay and can be
  miked (AIR). There is also an under-saddle piezo, and open strings that
  ring in sympathy. New presets include twin-humbucker, p90-crunch,
  semi-hollow, out-of-phase and acoustic guitars, and jazz-both, p-bass,
  hollow and acoustic basses. Saved bass and guitar parts now sound
  slightly different on the default solid body's dead spots; set COUPLE
  to 0 for the old sound. See docs/41.

- **Separate STOP and PLAY.** Pressing STOP again while stopped returns
  to the loop's start, or to the song's start with the loop off.

- **Musical typing.** Turn on KEYS in the transport bar to play the
  selected track from the computer keyboard. PIANO is one chromatic row.
  GRID is four rows in fourths like a Push, in key when a scale is set.
  CHORD plays in-key chords on the bottom row under a melody on the rows
  above it. With KEYS on, REC records what you play into the open clip
  or a new one, layering pass after pass on a loop (docs/40).

- **Octaves and scale in the piano roll.** A pressed key lights the same
  note faintly in every octave on the keys and the grid. In DRAW mode a
  ghost shows the note a click would add, with outlines in its other
  octaves. A picked scale now marks its keys with a stripe (solid on the
  root), greys the keys outside it, and tints its rows in the track's
  color.

- **New Project no longer crashes while a reverb rings.** Starting a new
  project, or opening one, while the old project's master effects were
  still sounding could crash Slab.

- **Juniper-8, a Roland Jupiter-8.** Eight voices of two VCOs with
  exponential cross mod, VCO-2 synced to VCO-1, and PWM on both pulses. A
  6 dB HPF feeds the IR3109 filter, with 24 dB and its thinner 12 dB tap.
  Two envelopes with key follow and an inverting ENV-1, and one LFO
  shared by every voice, with delay. It ships with all 64 of Roland's
  factory patches, read off the original patch sheets. See docs/39.

- **C-Beam 80 ships every CS-80 factory preset.** All 22 of Yamaha's
  presets as their Channel I + II pairings (STRING 3/4, CLAVICHORD, ORGAN,
  GUITAR and FUNKY 1-4 are new), and the Owner's Manual's ten programming
  examples, clarinet to timpani, under `manual/`. The presets it shipped
  with read the charts about 13 % low; they now match them.

- **Verb's rooms and halls can turn dense right away.** A new DENSITY
  switch sets VELVET, which scatters every echo inside the reverb's loop
  [a velvet feedback matrix, Schlecht and Habets 2020]. A hall with no
  input diffusion becomes a smooth wash about three times sooner (64 ms
  instead of 190), with no flutter and DECAY still accurate. New presets
  `velvet-hall` and `velvet-room`. CLASSIC, the default, sounds exactly
  as before.

## 0.0.14 — 2026-10-15

Thanks to Lost Robot, the author of septabee, for pointing out the
audio-thread inefficiencies that this release fixes.

- **C-Beam 80, a Yamaha CS-80.** Eight notes of two complete voices each.
  Each voice has a linear-in-Hz VCO, an HPF and an LPF that don't
  self-oscillate, and the IL/AL filter envelope behind CS-80 brass. Velocity
  is a fading initial-touch accent. Per-note pressure opens the filter,
  raises the level and brings in vibrato on the pressed notes only. The
  sub oscillator, ring modulator, BBD chorus/tremolo, keyboard scaling,
  constant-rate portamento and sustain are global, as on the original.
  It ships with Yamaha's factory pairings from the Owner's Manual charts
  and four sounds of ours. See docs/38.

- **Choose the audio buffer size.** The audio menu next to record lists
  64 to 1024 frames with their latency; 64 is 1.3 ms. The choice is
  remembered.

- **Notes played at idle sound at once.** A key pressed after the app
  had been quiet could wait up to 50 ms before reaching the engine.

- **Recorded takes land in time.** Placement now uses the latency the
  audio device reports each way, plus how long the input actually
  waited, instead of a two-buffer guess. With AirPods as the output,
  takes used to land about 150 ms late.

- **Record from any input, mono or stereo.** Right-click a track's R to
  pick its input: In 1, In 2, … or a stereo pair. Before, every input
  of an interface was mixed into one, 6 dB down and with the other
  inputs' noise. The choice is saved with the project.

- **Recording holds up when things go wrong.** Audio the disk couldn't
  keep up with becomes silence instead of shifting the rest of the take
  earlier; seeking or stopping ends the take where it still lines up; a
  loop pauses for the take. Unplugging a device, a sample-rate change
  from another app, or the system audio service restarting now reopens
  the device instead of leaving it silent.

- **The Sampler no longer aliases when you play high.** Clean playback
  now band-limits the sample to the speed it is read at, using octave
  copies made when the sample loads, so playing a sample an octave or
  more above its root, or a 96 kHz file, no longer folds whistles and
  grit back into the mix.

- **No more Sampler clicks on retrigger, choke or voice steal.** Its
  envelope now picks up from wherever it is, a choked hi-hat fades
  instead of cutting, and a note that takes over a sounding voice fades
  the old one out.

- **The Limiter no longer clips transients.** It now holds the gain
  reduction a peak needs across the whole lookahead and ramps into it, so
  a drum hit or a single-sample spike over the ceiling is turned down
  smoothly instead of being clipped. Latency is unchanged.

- **Machines use about 20% less CPU.** The fy compiler computes repeated
  expressions once, addresses state fields directly and writes them as
  soon as they are final. Output is bit-identical.

- **The Extract pack finds uv when Slab is opened from Finder.** Its
  download said uv was missing unless Slab was started from a terminal; it
  now looks in Homebrew's, `~/.local/bin` and `~/.cargo/bin` too.
- **Starting a pack download can no longer crash Slab.** Clicking Download
  or Import sometimes quit the app as the import began.

- **Stop lets tails ring.** Stopping releases the notes and lets reverbs
  and delays ring out instead of cutting everything with a click; press
  play again and the tails carry on.

- **No clicks from edits while playing.** Mute, solo, track enable and
  insert bypass fade over a few milliseconds. Adding, removing,
  reordering or replacing instruments and inserts fades the old chain
  out and the new one in, and a new instrument picks up held notes.
  Bypassing a lookahead or oversampled effect keeps its latency, so the
  rest of the mix no longer jumps in time; any latency change crossfades.
  Audio clips fade at cut edges and around seeks and loop wraps.

- **5 ms less latency.** Audio reaches the output one block sooner on
  every path.

- **About 6% less CPU** for the same audio: peak scans run on vectors and
  are shared between inserts, compensation delays copy in bulk, and
  machines no longer copy their control tables every block.

- **A blown-up machine can no longer reach your speakers.** A track whose
  signal turns NaN or infinite (an unstable filter, a division by zero)
  is silenced for that block and its machines reset, so the fault cannot
  spread into buses, sends or the master. The output stage never passes
  a non-finite sample, in any clip mode; the hard clip used to turn one
  into full-scale DC. Exports write silence there too.

- **No more stuck notes from mute, solo or odd notes.** A track that is
  unmuted, un-soloed or re-enabled starts clean and picks up the notes
  sounding at that moment. Notes past a trimmed clip end, zero-length
  notes and notes shorter than a sample no longer hang.

- **Smooth faders.** Dragging a track or master fader ramps per sample
  instead of stepping each block.

- **Tempo-synced effects on the master follow the song.** A synced
  phaser on the master used to restart every block (a buzz); auditioning
  while stopped now runs synced LFOs too.

- **Audio devices recover.** If the input stalls or is unplugged while a
  track is armed, playback keeps running with silent input instead of
  freezing. A device that fails to open is retried about once a second.

- **Adding tracks no longer races playback.** Slicing to a sampler,
  extracting notes, chords or drums, placing stems and placing bounces
  insert tracks with the device stopped, as adding and moving tracks
  already did.

- **Parallel rendering follows the output device.** When macOS switches
  the default output (headphones, AirPods), playback renders serially
  until the render workers have joined the new device's workgroup. After
  a bounce, freeze or export they re-request realtime scheduling. Arming
  a track during a freeze or export no longer restarts the device.
  If workers keep the audio thread waiting for two blocks in a row,
  playback renders serially until they have been re-admitted.

- **Fewer first-use stalls.** Clip stretchers and the duplex capture
  buffer are allocated and touched before audio uses them.

## 0.0.13 — 2026-10-13

- **Limiter changes keep parallel paths aligned.** Snapped lookahead changes
  update compensation before their first block, and the limiter uses its
  reported whole-sample delay consistently at ring boundaries. Machine
  displays read completed DSP snapshots; recording stop retains the final
  in-flight capture block, and preview replacement keeps ownership when
  its retirement queue is full.

- **Playback keeps running through machine and asset edits.** Instruments,
  insert chains, rack parts, samples and wavetables are prepared off audio
  and adopted at block boundaries; the callback no longer waits for UI or
  compiler locks. Snapshot storage cannot be overwritten while audio uses
  it. Parallel workers sleep when idle, and live playback uses serial
  rendering when realtime worker admission is unavailable.

- **Raw DSP avoids lazy interpreter thread-local initialization.** Audio
  worker slots pass explicitly, and loop enable/bounds publish together.

Known limits: large SMEAR windows can exceed small live-block budgets;
continuously changing lookahead still uses chunk-granular compensation.
Parallel playback still waits for admitted realtime workers. This release
removes control-thread waits, without claiming a universal deadline guarantee.
Insert chains support up to 128 effects. Limiter delay near whole-sample
boundaries can differ by one sample from previous rounding. See
[the realtime safety audit](https://github.com/nooga/slab/blob/v0.0.13/docs/37-realtime-safety.md)
for details and tests.


## 0.0.12 — 2026-10-12

Machines from your own folder, four new effects, and Slab on raylib 6.

- **Slab looks right with raylib 6.** Built against raylib 6.0 (what
  `brew install raylib` gives now), the interface drew at half size in the
  window's corner on a Retina display, and the window could open mostly
  off-screen. It now fills the window, and the window opens inside the
  display, shrunk to fit a 13-inch laptop. Dragging the window between
  displays keeps the scale right.
- **Machines from your own folder.** Slab loads machines from
  `~/Music/Slab/Machines/<id>/<id>.fy` as well as its own, with their
  presets and assets beside them. A machine there can include Slab's
  shipped kernels, and the folder can be a link to a machine kept in its
  own repository. slabkit and `slab --describe` see them too.

- **Native stereo Phaser** (`phaser2`), inspired by Moog MF-103 and MXR
  Phase 90 controls: four/six/twelve stages, signed resonance, manual or
  tempo-locked sweep, stereo LFO offsets, main/aux response and nine factory
  presets. Beat-synced machine preparation now follows the actual clock
  within automation/smoothing sub-blocks. See docs/36 for an audition demo.

- **Three audio manipulation effects.** Buffer Loom (`buffer2`) captures
  live stereo audio for granular scatter, reverse grains, frozen textures
  and clocked repeat. Modal Bank (`resonator2`) tunes eight damped resonances
  to harmonic, metallic or pipe-like series. Sideband (`shift2`) shifts
  frequencies up/down in Hz or applies ring modulation, with stereo offsets
  and controlled feedback. Each has five factory presets and normal insert,
  send and automation support. See docs/35 for controls and an audition demo.

## 0.0.11 — 2026-10-11

Strings you can play. Slab gains a modeled electric bass and guitar that
bend, slide, hammer on and pull off like the real thing, an amp and
cabinet to plug them into, a shelf of orchestral and band samples that
ship in the box, and a ballad to hear it all on.

### Fretwire: modeled bass and guitar

- **Fretwire, a modeled electric bass.** A new instrument that plays a
  bass string rather than a recording of one: each note's pluck, decay,
  pitch glide and tone depend on how hard you play, where the string is
  plucked and heard, and which string and fret the note falls on.
  Presets for fingers, the bridge pickup, pick, slap, pop, flatwounds and
  palm muting. Its tone is a direct recording's; put an amp after it.
- **Fretwire Guitar.** The same waveguide string strung as a six-string
  electric guitar, fitted to a sampled guitar, with presets for the neck
  and bridge pickups, fingerstyle, funk, jazz, palm muting and slide.
- **Bend and slide.** A note's pitch curve bends the string smoothly, or
  with MOTION on SLIDE moves it fret by fret with the rasp of a finger on
  the windings. AUTO tells them apart: a curve that goes further than a
  string can bend becomes a slide.
- **Hammer-ons and pull-offs.** A note that overlaps the one before it
  (up to a fourth away, in a single-note line) plays on the same ringing
  string: the finger hammers on or pulls off instead of plucking again.
  Chords and strums are left alone.
- **Finger vibrato.** A note's slide expression is its vibrato depth:
  draw it rising under a held bend and the string sings, pushed sharp and
  back like a guitarist's finger. VIBRATO RATE and DEPTH on the panel.
- **Ampstack, an amp and cabinet for bass and guitar.** Four amp voices
  (a tube bass head, a clean American combo, British crunch and high
  gain), each with its own three-knob tone stack that interacts like the
  real circuit, a power amp that sags, five speaker cabinets with a mic
  position, and a DI blend for bass. Presets for bass and guitar.

### Sounds and songs

- **More instruments ship with Slab:** violin, viola and cello sections,
  contrabass pizzicato, trumpet and trombone (from VSCO 2 CE), two
  fingered electric basses, a clean electric guitar and an alto sax
  (from Karoryfer), all CC0 and ready in the sampler without a download.
  The full Karoryfer and VSCO libraries are new packs in the Library.
- **Long Light**, a new demo song: a slow rock ballad whose guitar solo
  bends, slides, hammers on and shakes its notes, after David Gilmour.
- **Strummed guitar in slabkit.** `clip.strums(prog, "D.DU.UDU")` plays a
  progression as a guitarist would: real chord shapes (open chords, barre
  shapes up the neck), down strums low to high and up strums over the top
  strings, the pick's timing across them, softer strings as it goes, and
  dead strums. `clip.strum` is one strum.

### Audio files

- **FLAC files import as audio clips**: Import audio… and the sampler's
  file picker accept .flac, and the browser lists FLAC samples in your
  Samples folder, a project's audio and library packs.
- **AIFF files load.** The import picker offered .aif but couldn't read
  it. AIFF and AIFF-C (16/24/32-bit, little-endian `sowt`, float) now
  import as audio clips, load in the sampler and keymaps with their loop
  and root note, and show in the browser.

### Docs

- A composing walkthrough (docs/33) takes you from a musical brief to an
  editable sketch with GEQ, a shared delay and a mix and stem export; the
  production guide is updated for sends, clip automation and GEQ.

## 0.0.10 — 2026-10-06

The editors become one instrument: the arrangement, the piano roll and
the audio editor scroll, zoom, select and resize the same way, a
stretch of time can be selected and repeated, notes sound as you touch
them, and several clips can be edited together. Plus a synthwave
factory bank and a new demo song to hear it with.

### Editing feels the same everywhere

- **One way to scroll and zoom** in the arrangement, the piano roll and
  the audio editor: the wheel or a swipe scrolls, **⌘-wheel zooms
  time** around the pointer, ⌥-wheel zooms the piano roll's rows, ⇧-wheel
  scrolls time with a mouse. (⇧-wheel used to zoom.)
- **Minimaps** work the same in every editor; drag the window's edges to
  zoom.
- **Rulers**: click or drag any ruler to scrub, the clip editors' too;
  **⇧-drag across a ruler to set the loop**. The audio editor's ruler
  now shows the song's bars and meter.
- **Both ends of every clip and note resize**, and a resize changes the
  whole selection. Dragging a note clip's left edge keeps its notes where
  they sound. Edge grab zones scale with the object, so short notes can
  still be moved.
- **Box select** works the same everywhere: a press on empty space
  clears the selection (⇧ adds), the box selects what it touches.
- **Notes**: double-click empty grid to add a note, double-click a note
  to delete it, ⌘-drag to draw without the DRAW latch; a drawn note
  comes out selected; ⇧- or ⌘-click toggles a note or a clip.
- **Escape** during a drag puts everything back.
- **Keys**: **Z** zooms to the selection, **⌘D** duplicates (D still
  does), **⌘L** loops the selected clips, **⌘E** splits them at the
  playhead; ⌥-arrow nudges by 1/64 on any grid; a pasted selection lands where
  you last clicked on empty space. Keys follow the pane you last clicked
  in, track headers and editor buttons included, and the audio editor no
  longer takes note keys.
- **Time selection**: drag across empty lanes to select a stretch of
  time on the tracks you cross. **⌘D** repeats it right after itself
  (press again to keep going), **⌫** empties it, **⌘C / ⌘V** copy it and
  lay it down where you click, **⌘L** loops it, **⌘E** cuts the clips at
  its edges. **⌘I Insert time** and **⌘⇧⌫ Delete time** open or close
  that much time across the whole song, tempo, meter and sections
  included. In the piano roll, ⌘D on a box selection repeats the whole
  stretch, gaps and all.
- **⌘J joins** the selected note clips on a track into one.
- **⌥-drag** a clip or a note to copy it; **⌘-drag** on an empty lane
  draws a clip as long as you drag.
- **Hear notes as you edit**: pressing a note holds it until you let go,
  dragging it to a new pitch plays the new pitch, a selected chord sounds
  as a chord, and it works while the song plays too. **HEAR** in the
  piano roll's head turns it off.
- **Play the piano roll's keyboard**: press a key to hear it, drag along
  the keys to glide; ⇧-click a key selects every note of that pitch.
  Keys light up while they sound, and so do the notes under the
  playhead.
- **Edit several clips together**: select a few note clips and the
  piano roll shows them all on the song's timeline: a tab for each, the
  others' notes as faint ghosts in their tracks' colors. Click a tab or a
  ghost note to edit that clip; the view stays where it is.
- **Menus** list their items in the same order in every editor, and an
  unwarped audio clip's editor has a right-click menu too.

### Factory sounds

- **Afterimage Express factory demo:** a complete 118 BPM synthwave
  instrumental with extended chords, driving arps, shared effects and
  section automation. Open it from the factory DEMOS collection. Its
  eleven instruments use the Afterimage bank; all notes and processing
  remain editable, with no extra samples or packs to download.
- **Afterimage factory bank:** eleven instrument presets for outrun and
  synthwave: four drum kits focused on kick, snare, hats and toms, a bass,
  plucked arp, FM glass, wide pad, brass, mono lead and noise sweep. Find
  `afterimage` in each instrument's preset menu. These are dry instrument
  sounds; the song's insert chains and shared effects are separate.

## 0.0.9 — 2026-10-05

Audio into music: hum a line and get notes, put a voice in key, hear a
clip's chords and drums back as Slab instruments, and take a whole song
apart into stems with a neural network running on your Mac.

### Audio into music

- **Audio to notes**: right-click an audio clip and its sung, hummed,
  whistled or played line comes out as notes on a new Cream track under
  it, with a lead sound, or a bass when the line sits under C3. The notes
  land on the song's beats, follow the clip's warp, and are corrected
  for a take that isn't tuned to A440. The clip is muted.
- **Hum to notes**: right-click a track's arm button to switch it from
  **R** to **N**, and a take recorded there turns into notes as soon as
  you stop.
- **Tune**: put a voice in key. Press **TUNE** in the audio clip editor,
  or choose *Tune* from a clip's right-click menu. The key comes from
  the take itself; change it, pick a scale, set **SPEED** (0 for the
  hard effect, slower for gentle correction) and **HUMAN** (keep the
  singer's vibrato). The waveform shows the sung and the tuned pitch.
  The voice keeps its own character because its formants stay put. It
  works on warped and unwarped clips, and in slabkit as
  `audio(…, tune="A", scale="minor")`.
- **Chords to notes**: right-click an audio clip to hear its chords
  back on a pad. Chords, sevenths and the key are found beat by beat,
  even from a full band with drums, and land as a pattern on a new Juno
  track. The clip is named after them ("C Am F G7"), and its Tune key
  is set to the song's.
- **Drums to a kit**: right-click a drum loop, take or stem and it
  becomes a sampler kit and a pattern. Its hits are sorted into kick,
  snare, hats, toms and percussion on General MIDI keys, and the cleanest
  hit of each becomes its pad. Each hit is judged by what it adds over
  what was already sounding, so bleed under it doesn't fool it. On a
  whole song, Explode runs it on the separated drums: about 87% of hits
  were named right on rendered songs.
- **Split into stems**: take a song apart into drums, bass, other and
  vocals, each on its own track under the clip and playing in its place.
  It uses HTDemucs, a neural network, running on your Mac through
  CoreML: a three-minute song takes about 15 s. It needs the **Extract**
  pack (Browser, Packs), which downloads and sets up the model once
  (about 1 GB of tools and 200 MB of model; it needs `uv`, `brew
  install uv`).
- **Explode…**: one sheet for all of it. Pick stems, drums, bass,
  chords and melody, and a song comes back as stems, a drum kit with its
  pattern, the bassline and melody as notes, and the chords on a pad.
- **Extract** and **Tempo from clip** submenus: an audio clip's
  right-click gathers Audio to notes, Chords to notes, Drums to a kit,
  Slice to a sampler track, Split into stems and Explode under
  *Extract*.
- **Song tempo to clip** and **Section tempo to clip** set the whole
  song, or the clip's section, to the tempo the clip was played in. The
  tempo comes from a warped clip's markers, or is detected from an
  unwarped clip's hits. *Song follows the clip's changes* joins them
  under *Tempo from clip*.

### Fixes

- **Hits under a loud bass** are found on the hit, not up to 16 ms
  off. That makes warp markers, BEATS slices and grooves from such
  takes sit tighter.
- **Slice to sampler on a track at its own tempo ratio** (3:2 and the
  like): the new pattern is as long as the clip, and the slices cover all
  of it, the last one included.
- **Song follows clip on a track at its own tempo ratio**: the tempo
  changes cover the whole clip, and the song's own tempo comes back where
  the clip ends.

## 0.0.8 — 2026-10-05

### Warp: audio on the beat

- **Warp an audio clip** (right-click → *Warp*, or WARP in the audio clip
  editor): it locks to the beat and follows the tempo, tempo changes and
  ramps included. Short loops (30 s or less) arrive warped when imported,
  at the tempo Slab hears in them, so they play in the song's tempo right
  away.
- **⌘-drag a clip's edge to stretch it**; a plain drag still trims.
- **Five ways to stretch** (MODE in the audio clip editor):
  - **TAPE**: like a tape, speed and pitch move together.
  - **BEATS**, for drums and loops: cut at the hits, each played at its
    own speed from where it lands, so hits stay sharp at any tempo.
    PRESERVE cuts at the hits or every 1/16, 1/8, 1/4; GAP fills a
    stretched slice with silence or its looped tail; DECAY shortens each
    slice.
  - **MIX**, for anything (full mixes, pads, chords): a phase vocoder that
    keeps the pitch, resets on hits and holds the stereo image.
  - **VOICE**, for vocals, bass and leads: matched grains, no phasing;
    GRAIN sets their length.
  - **SMEAR**: Paulstretch-style extreme stretching into texture; SIZE
    sets how much.
  Warping picks BEATS for short loops full of hits and MIX for the rest.
- **TRANSPOSE and FINE** in every mode but TAPE: pitch apart from time.

### Editing warped audio

- **Hits**: Slab finds them in every audio file, shown as ticks in the
  audio clip editor.
- **Warp markers**: drag a marker and the audio around it stretches;
  ⌘-drag slides the audio under it; drag a hit straight onto the beat.
  Double-click the strip to add one; right-click for *Warp straight from
  here* and more.
- **SEG BPM** in the editor: drag it, double-click to detect the tempo;
  *Tempo ×2 / ÷2* from the right-click menu.
- **Quantize hits to grid**: a live take's hits pulled onto the grid.
- **Follow its beats**: a take that drifts gets a marker on every bar, so
  it stays on the grid.

### Audio and the song's time

- **Warped audio plays the groove**: swing a drum loop with the song's or
  the track's groove, like the notes.
- **Extract groove** from an audio clip's hits: a drummer's feel for your
  MIDI tracks.
- **Song follows this clip**: the song's tempo map from a warped take, so
  a performance played without a click sets the tempo for everything.
- **Slice to a sampler track**: a loop cut at its hits onto sampler pads
  from C1 up, with a pattern playing them where they played; rearrange
  the break as notes.

### Audio clips

- Stereo clips draw both channels, left over right.
- Clips play through a band-limited resampler: cleaner rate changes, no
  aliasing when sped up.
- Unwarped clips no longer drag past the end of their audio, and the
  waveform no longer stretches across silence.

### slabkit

- `track.audio(..., warp=bpm)` or `fit_beats=`, with `mode="tape"`,
  `"beats"` (`preserve=`, `gap=`, `decay=`), `"mix"`, `"voice"`
  (`grain=`) or `"smear"` (`size=`), and `transpose=`, `fine=`.

## 0.0.7 — 2026-10-05

### Time: tempo, sections, groove

- **Tempo changes.** Right-click the ruler: *Tempo change here*, *Ramp to
  next tempo*, *Remove tempo change*; drag a change's value on the ruler.
  Steps and linear ramps, exact to the sample; editing the tempo while
  playing keeps the playhead on its beat. The BPM field sets the tempo
  where the playhead is.
- **Sections and locators.** A lane above the ruler: sections (INTRO,
  VERSE, …) back to back, locators (named flags) and the song's END.
  Double-click to add a section, drag to move, right-click for the rest;
  ⌘← / ⌘→ jump between them. A section's dialog sets its name, color,
  tempo, meter and groove, written into the maps at its start. Sections
  sit on bars; with ⌥, anywhere on the grid (a pickup).
- **Arranging by section.** *Duplicate section*, *Move section
  earlier/later*, *Delete section and its content*: clips, automation,
  tempo and meter changes and locators move with it, cut cleanly at its
  edges.
- **Groove.** Swing and feel applied as notes play, never written into
  them: MPC swings, triplets, samba, laid back, loose, and grooves that
  follow the meter's groups (aksak). The song's groove (ruler menu), a
  section's, or a track's own with AMOUNT and SHIFT (piano roll header).
  *Extract groove* from a clip, *Commit groove* into the notes. Replaces
  the piano roll's SWING.
- **Polymeter and polytempo.** A track can have its own meter and a tempo
  ratio (3:2, 4:3, 5:4, …) from its right-click menu; its clips run in
  its own beats.

### Bounce, freeze, export

- **Bounce** a selection of clips to a new track, after the instrument,
  the effects, the fader or with its sends; the originals mute and can be
  thawed back, and a bounce shows STALE when what it was made from
  changed.
- **Freeze** a track (right-click its name): its audio plays instead of
  its machines to save CPU; *Unfreeze*, *Freeze again*, *Flatten to
  audio*. FROZEN / STALE on its header.
- **The Export sheet** (⌘R): presets (MASTER, STREAMING, CD, STEMS FOR
  MIXING, SECTIONS, LOOP, PREVIEW, BROADCAST, ARCHIVE, and your own),
  tabs for tracks, format, level and files. Stems from one render, chosen
  per track; WAV, AIFF, FLAC (Slab's own encoder), ALAC, AAC; 44.1–96
  kHz; mono or stereo; dither; normalize to a loudness or peak with a
  report card; name templates with folders; title/artist/album/year tags
  in every format; a file per section; WAV cue points from sections and
  locators, and loop tempo for apps that sync loops.
- **Clip mute.**
- Command line: `--stems`, `--sections`, `--normalize`, `--rate`,
  `--mono`, `--flac-level`, tags and more (`docs/19`).

### slabkit

- `song.tempo()`, `section(groove=)`, `Song(groove=)`, `track.groove()`,
  `track.time()`; songs write their sections and END.

## 0.0.6 — 2026-10-04

- An About card, the version on the splash, a loading card while a
  project opens.
- A README for everyone; #slab on The Fixpoint Discord.

## 0.0.5 — 2026-10-04

- Factory sounds of Slab's own: FM-86 keys, e-pianos, leads and basses,
  43 Unfairlight voices, and the VCSL basics for the sampler (FLAC).
- The sampler loads FLAC.
- Four demo songs as projects, on Slab's own presets.
- Licensing: GPL-3.0-or-later with the Slab Machine Exception; factory
  content CC0. fy, the machine language, ships in the source tree.
- Earlier releases (0.0.1–0.0.4) were withdrawn.
