# 31 — Editing: one way to work across the editors

The arrangement, the piano roll, the audio editor and the automation
lanes were built one at a time and each grew its own wheel, minimap,
box select, ruler, edge grabs and menus. This doc makes them one
instrument: the same gesture means the same thing everywhere, the code
behind it exists once, and three new abilities are built on top: time
selection, better note editing, and editing several clips at once.

Status: phases 1–4 built (2026-10-05) on `feat/editing`: one view,
wheel, minimap, ruler, box select, edges, snap, focus, command table and
menu order across the editors; time selection in the arrangement and the
piano roll, join, insert and delete time, ⌥-drag duplicate, ⌘-drag to
draw a clip; hearing notes as they are pressed and dragged, playing or
not, a playable keyboard column, keys and notes lit while they sound.
editing several note clips at once: tabs, ghosts, one song-time axis.
docs/12 states those rules. Native pinch navigation is available. docs/12 stays the interaction contract; as each phase lands,
its rules move there and this doc keeps the plan and the reasons.

## What musicians expect (and other DAWs do)

- **One grammar.** In Live, Bitwig, Logic and Reaper the arrangement and
  the editors share scroll, zoom, select, move, resize and duplicate.
  Learning one teaches the others.
- **Pinch to zoom, scroll to pan.** Shift
  turns a mouse wheel horizontal, as macOS does everywhere. The trackpad
  pinch is built: `native_app.m` sums the OS magnify events, the app hands
  the total to `timeline.pinch` each frame and `View.pinchZoom` zooms time
  around the pointer (⌥-pinch sizes piano-roll rows) in the arrangement
  and both clip editors. A box drag held at an edge of the lanes or grid
  scrolls them (`Box.edgePull`), faster the further out.
- **Overlaps are marked, not hidden.** Clips may overlap on a track (they
  layer), but only the top one shows, so it carries a hatched strip over
  the stretch it covers. ⌘T (`arrange.trimOverlaps`) resolves them on the
  tracks holding selected clips, else the selected track: the clip later
  in the track's list (the one placed or moved last, drawn on top) keeps
  its stretch, the others are cut around it or removed.
- **Time selection, not just objects.** Live's arrangement and editors
  select a stretch of time across tracks; ⌘D duplicates it (gaps too),
  ⌘L loops it, ⌘E splits at its edges, Insert/Delete Time works on it.
  Bitwig's time selection and Logic's marquee do the same.
- **Both ends of a note are handles.** Live, Bitwig, Logic: drag either
  end, ⌥-drag duplicates, notes sound when touched and when dragged to a
  new pitch; the keyboard column plays and lights up.
- **Multi-clip editing.** Live 11's MIDI editor shows several clips at
  once, the others dimmed, loop bars for each; Bitwig's layered editing
  does the same. That is where cross-clip tools (fit the bass to the
  chords) start.

## Where we are (2026-10-05)

An inventory of the code (not the docs) found, among others:

- **Wheel:** ⇧-wheel zooms time; ⌥-wheel zooms piano-roll rows, does
  nothing in the arrangement, and pans in the audio editor; a vertical
  wheel pans *time* in the audio editor and *tracks/pitch* elsewhere.
- **Minimap:** three implementations; the audio editor's has no wheel,
  no grab and drops the drag when the pointer leaves the strip.
- **Box select:** three implementations; the arrangement clears on
  release, the piano roll on press; overlap is strict in one, inclusive
  in the other; the lanes have no threshold; the audio editor has none.
- **Edges:** clips 5 px, notes 4 px inside the rect (a tiny note is all
  edge), audio handles ±4 px; left edges only on audio clips; resizing
  changes every selected note but only the dragged clip.
- **Rulers:** the arrangement scrubs and loops; the editors' rulers are
  pictures; the audio editor's ignores the meter.
- **Keys:** focus moves only on a pane press that no Ui widget took, so
  clicking a track header leaves the piano roll focused and Delete
  deletes notes; the audio editor shares the piano roll's focus, so Q,
  H, S, the arrows act on notes it doesn't have; panes check ⌘ as
  Super only while main also takes Ctrl; ⌥-nudge re-snaps to the grid
  and so does nothing.
- **Menus:** each pane hand-builds its own; Paste lands at the playhead
  from the key and at the click from the menu; the menu's Delete and
  the key's Delete delete different things.
- **Audition:** fires when a box select starts, never while dragging to
  a new pitch, never from the keyboard, only while stopped, 200 ms.
- **Code:** view state, beat↔x, wheel, minimap, scrollbar, ruler ticks,
  grid lines, playhead and box select are copied three or four times.

## The grammar

What every timeline (arrangement, piano roll, audio editor, automation
lanes, note expression) does with the same input. "Object" is a clip, a
note, a point, a warp marker.

### View

| input | does |
|---|---|
| wheel / two-finger swipe | scroll both axes (an editor with no vertical axis scrolls time with either) |
| ⇧-wheel | scroll time (a mouse wheel's horizontal) |
| pinch | zoom time around the pointer |
| ⌥-pinch | zoom height around the pointer: piano-roll rows (track height later) |
| minimap | pinch to zoom around a beat, scroll to pan |
| drag the minimap's window | pan; press outside it jumps there and keeps dragging |
| drag the minimap window's edges | zoom by setting the visible range |
| `Z` | zoom to the selection (or the whole clip/song when nothing is) |

Over track headers the wheel scrolls tracks and ⌘-wheel goes to the
knob under the pointer, as docs/06 says controls take the wheel only
with ⌘.

### Pointer

| input | on an object | on empty space |
|---|---|---|
| click | select it (only it) | clear the selection, set the edit cursor |
| ⇧-click, ⌘-click | add to / remove from the selection | — |
| drag (past 3 px) | move the selection, snapped by delta | box select (phase 2: time selection) |
| ⇧-drag | — | box adds to the selection |
| ⌥-drag | duplicate the selection and move the copy | — |
| drag an edge | resize the selection from that end | — |
| ⌘-drag an edge | audio: stretch; notes: scale the selection in time | — |
| ⌘-drag | — | draw: a note (piano roll), a clip (arrangement), points (lanes) |
| double-click | notes, points, markers: delete; clips: rename | create one: note, clip, point, warp marker |
| right-click | select it if it isn't, then the menu | the menu, with the edit cursor here |
| Escape | cancel the drag (everything back), else clear the selection | |
| ⌥ held | bypass snap, for every gesture and the nudge keys | |

- **Edge zones** are the same everywhere: each end is
  `min(6, w/4)` px inside the object plus 2 px outside it, so the
  middle half is always the body and a tiny object can still be
  grabbed and moved; the cursor shows ↔ over an edge.
- **Every object has two ends**, notes and note clips included.
- **Snap:** moving and resizing existing things snaps the *delta* (off-
  grid stays off-grid); creating snaps *absolutely*. ⌥ frees both.
- **SELECT** drags a box. Hold ⌘ to draw a note. **DRAW** starts with
  the pencil active. Existing notes move and resize the same way in each tool.
- **CHORD** on pitched lanes previews the voicing under the pointer. Drag
  to hear it with HEAR on and set its duration. Release to select all the
  inserted notes. AUTO stacks alternate degrees of the current scale, or
  a major triad with scale off. Fixed shapes snap only the root. Tones
  above the top row are omitted.
- **COMP** in the CHORD picker suggests accompaniment. Select the guide
  clips and a destination clip together, then click the destination tab.
  Toggle +/− on each other tab to include or ignore it without hiding
  its notes. Exclude percussion and any layers unrelated to the harmony.
  These choices last while those clips remain in the editor.
- Hover over empty space in the active layer. COMP uses the written notes
  sounding at the snapped beat in the included clips, including muted
  guides. Zero-chance notes are ignored. The lowest pitch suggests a bass.
  COMP ranks chord shapes by how well they include the guide tones, match
  the chosen scale and support that bass. With no guide tones it uses AUTO.
- The pointer sets the middle of the register. Nearby inversions favor
  small moves from the most recent chord in the active clip. A ninth chord
  may leave the bass note to the guide. The label describes the suggested
  harmony including the bass. Suggestions are best fits and can omit
  conflicting notes. They never alter the guides.
- With HEAR on, pause over a suggestion to audition it briefly. Press
  backslash to cycle forward and Shift-backslash to cycle backward while
  hovering. The numbered button beside COMP also advances. Click to write
  one grid step or drag to set the length. The voicing is held from the
  first press, even if the drag crosses a chord change.
- Click **SMOOTH** to cycle through OFF, PAGE and SMOOTH. PAGE holds
  the view until the playhead crosses an edge. Pan or zoom horizontally
  during playback to pause following until RESUME or transport stop.
- Mirror time reflects each selected note's full interval inside the
  selection. Mirror pitch exchanges the highest and lowest pitches and
  reflects the others around their midpoint. Durations and expression
  stay with each note. All three new commands are in the context menu.

### Keys

One command table (below) holds every edit command with its key. The
focused pane decides what it acts on; a command a pane can't do is
greyed in its menu and its key does nothing there.

| key | does |
|---|---|
| ⌘C ⌘X ⌘V | copy, cut, paste at the edit cursor (last click), else the playhead |
| ⌘D | duplicate the time selection, else the selection, after itself |
| ⌫ | delete the selection; with a lane or expression point selected, that |
| ⌘A, Esc | select all, clear |
| ← → | nudge by the grid; ⇧ by a beat; ⌥ off the grid (1/64) |
| ↑ ↓ | notes: a semitone, ⇧ an octave; clips: to the next track |
| ⌘L | loop the selection |
| ⌘E | split at the time selection's edges, else the selected clips at the playhead |
| ⌘J | join the selected note clips on each track |
| ⌘I, ⌘⇧⌫ | insert time, delete time (the time selection's, song-wide) |
| ↩ | rename |
| 0 | mute the selection |
| ⇧H | humanize velocity alone using the current VEL amount |
| ⇧T / ⇧P | mirror selected notes in time / pitch |
| Q H S | quantize, humanize, snap to scale (notes; audio: quantize hits) |
| E | expression mode (notes) |
| Z | zoom to the selection |
| Tab | show/hide the clip editor |

**Focus** follows the last pointer press anywhere in a pane, its head
and track headers included; the audio editor is its own pane.

### Menus

Every object menu is built from the command table in the same order,
so the same item sits in the same place in every editor:

1. **Edit:** Cut, Copy, Paste, Duplicate, Delete
2. **The object's own:** for clips Split, Join, Reverse, Warp, Tune,
   Mute, Extract ▸, Tempo from clip ▸, Bounce; for notes Octave ↑↓,
   Quantize, Humanize, Snap to scale, Groove; for audio Detect tempo,
   Quantize hits, markers
3. **Selection:** Select all, Clear selection, Zoom to selection
4. **Loop:** Loop selection, Loop clip/arrangement, Clear loop
5. **Name:** Rename, Save to Library

Shortcut hints come from the same table.

### Rulers

Every ruler is the same widget: meter-aware ticks from the meter map,
click or drag to scrub (a clip editor's ruler scrubs the song inside
that clip), loop edges drag where the loop is visible, drag across the
ruler with ⇧ to set the loop.

## The shared code

Phase 1 replaces the copies with modules every timeline uses:

- **`ui/timeline.zig` — the view.** `View { px_per_beat, scroll_x,
  scroll_y, row_h, min/max zoom, follow, last_scroll }` with
  `beatToX`, `xToBeat`, `wheel(m, zone, axes)`, `zoomAround`,
  `clamp(content)`, `zoomTo(range)`; the one minimap
  (`overview(ui, r, view, content_beats, drawContent)`, its window,
  grab, jump, wheel and edge-zoom); the vertical scrollbar; ruler ticks
  and grid lines from the meter map; the playhead line.
- **`ui/gesture.zig` — the pointer grammar.** `Mods` (⌘ = Super or
  Ctrl, ⇧, ⌥, read once per frame); `edgeHit(rect, x)` with the zones
  above; a `Press` that classifies a press (body, left edge, right
  edge, empty) and starts a drag after the 3 px threshold; `Box`, the
  one box select (clear on press unless ⇧, inclusive overlap, 3 px
  threshold, drawn the same everywhere).
- **`ui/commands.zig` — the command table.** One entry per command:
  `{ id, label, key, mods, panes, section }`. The key dispatch in main,
  the menus and their shortcut hints all read it; `menu.EditCommand`
  becomes its id enum.

## Time selection (phase 2, built)

A selection is a stretch of time across a run of tracks, plus the clips
it touches, the way Live's is (`arrangement.Range`: beats [a, b) and
the tracks' places lo..hi, buses skipped).

- Dragging empty lanes draws it, its edges on the grid (⌥: off it);
  the clips it touches are selected with it (⇧ adds them to the
  selection). A click clears it; so does clicking a clip, Escape or
  Clear selection. It shows as a light wash over its tracks' stretch
  and a bar along the ruler's top.
- **⌘D** copies what plays in it right after it, over whatever was
  there, and the selection moves onto the copy, so ⌘D again goes on.
- **⌫** empties it (clips cut at its edges, nothing moves); **⌘X**
  copies and empties.
- **⌘C** copies it; **⌘V** lays that stretch over the same length from
  the edit cursor (the selection's start, else the last click) on the
  tracks from that one down, replacing what was there.
- **⌘L** loops it; **⌘E** cuts its tracks' clips at both edges; **Z**
  zooms to it.
- **⌘I Insert time** opens its length of nothing at its start across
  the whole song; **⌘⇧⌫ Delete time** removes it from the whole song
  and closes the gap. Both move clips, track automation, tempo and
  meter changes (whole bars from a downbeat), sections, locators and END,
  through `arrange.zig`'s section machinery.
- **⌘J Join** makes the selected note clips on each track one clip, from
  the first's start to the last's end, notes and clip lanes where they
  played. Audio clips are joined by bouncing.
- In the piano roll the box's stretch of time is the selection: ⌘D
  duplicates the selected notes by its length (the bar, not just the
  notes), ⌘L loops it, Z zooms to it.
- Later: the audio editor's range (split, consolidate, a sampler pad).

Pointer additions with it: **⌥-drag** leaves copies where the clips or
notes were and moves the originals (the grid stays on; ⌥ pressed after
the drag starts frees it), Escape takes the copies back; **⌘-drag** on
an empty lane draws a clip (a click makes one bar).

## Note editing (phase 3, built)

- Click **VEL** to switch the stems to **%**. Drag to set chance for
  one note or the selection. Shift-drag for single steps. The small
  line at the bottom of a note shows a chance below 100%. Hover the
  note or stem for its exact value. **LK** links the draws of selected
  notes with matching start times. Give a chord one percentage and
  turn LK on to have it play or skip as a unit.
- **HUMAN** previews selected notes as white outlines, with a white
  marker in the velocity lane. TIME sets the maximum shift either side
  of the original attack in percent of one snap step (a quarter beat
  when snap is off). VEL sets the maximum change in MIDI velocity.
  Drag either value vertically or double-click to reset. CHORDS keeps
  simultaneous attacks together. RESEED changes the preview. CANCEL
  discards it. APPLY writes the changes in one edit. The preview is
  visual and playback uses the original notes until Apply.
- **H** uses the current amounts (initially 25% and 14). **Shift-H**
  leaves timing untouched. Both take a fresh draw on repeated use.
- **ENV** chooses a clip automation lane. **OVR** puts it on the note
  grid for editing. Press OVR again to return to the strip.


- **Left edge** (built in phase 1): drag moves the start, keeps the end;
  on every selected note.
- **⌥-drag duplicates.** ⌘-drag on an edge scales the selection in time
  around its other end.
- **Hearing notes:**
  - pressing a note holds it (the selection's pitches, up to eight, so
    a chord sounds as one), moving it to a new pitch moves the sound,
    drawing a note holds its pitch; a box select plays nothing;
  - held for as long as the button is, through the track's instrument
    and inserts, while the transport runs too (the held notes go in with
    the track's own events); stopped, the track plays alone until it has
    been quiet (under −100 dBFS) for 2 s after the last release, as a
    stop rings out (30 s at most, then it fades and starts clean). When
    the track feeds a bus (an output or a send), or a key let go on
    another track must reach it, the whole graph rings instead, so send
    reverbs are heard and the other track's note ends;
  - the **HEAR** latch in the editor head turns it off for notes (the
    keyboard always plays).
  - Main sends the difference between what the editor wants held and
    what is (`Engine.holdNote`, a ring the audio thread drains each
    block), so the editor only states a set of pitches. A request the
    ring can't take is sent again the next frame, so no release is lost.
- **The keyboard column:**
  - click plays the key while held, drag plays a glissando;
  - ⇧-click selects every note of that pitch;
  - keys that sound right now light up in the track color, from a
    128-bit set per track the audio thread updates from the note events
    it plays (`Track.sounding`, two atomics, no allocation);
  - the same set lights the notes under the playhead.
  - on a kit (a machine with named lanes) the column widens to fit the
    longest lane name, and the key's name sits beside it;
  - the head's key button cycles **ALL KEYS** (every semitone), **KIT KEYS**
    (the kit's mapped keys, plus any key the clip has notes on) and **CLIP
    KEYS** (only the keys this clip has notes on; an empty clip shows the
    kit's). A kit starts on KIT KEYS; a piano has no lanes to fold. Folded lanes run top down. In CLIP KEYS a lane that loses its
    last note disappears, and a new lane is added from KIT KEYS; a drag keeps
    its lanes until it lets go.
- New notes come out selected, so a drawn note can be nudged at once
  (built in phase 1).
- **Clips on a track** draw their notes as ticks over the clip's own pitch
  range (at least an octave, centered), so a bass line and a lead each fill
  their clip; the way Ableton, Logic and Bitwig fit a clip's thumbnail to
  its notes.

## Multi-clip editing (phase 4, built)

- With several note clips selected (⇧/⌘-click, a box, a time
  selection), the piano roll shows them all: a **tab** per clip under
  the head (track color, name; the edited one lit), the others' notes as
  **ghosts** in their tracks' colors, dimmed, where they play against the
  edited clip.
- The axis is the song's: the edited clip's beats, spanning from the
  first shown clip's start to the last's end, so the view, the minimap
  and the follow cover them all; outside the edited clip the grid is
  dimmed, not hidden, its start and end red lines. Each clip's stretch
  shows as a bar along the ruler's top.
- Only the tabs switch the edited clip, keeping the same song time.
  Ghost notes are visual guides. Draw notes or chords and start box
  selections directly over them. Selecting, ⌘A, box select and every
  command act in the edited clip only.
- Tracks with their own tempo (docs/28 §Polytempo) count in their own
  beats and are edited alone.
- Later: audio clips shown with the notes (a dimmed waveform band to
  write against), and the cross-clip tools built on this: take the
  chords from one clip and arpeggiate them into another, fit a bassline
  to chords, harmonize a melody, copy a groove across.

## Phasing

1. **One grammar** (built). `timeline.zig`, `gesture.zig`,
   `commands.zig`; the arrangement, piano roll and audio editor on them,
   the lanes on the same box and modifier rules; the wheel, minimap,
   ruler (scrub, ⇧-drag loop, meter ticks), box select, both edges of
   every clip and note over the whole selection, double-click create
   and delete, ⌘-drag draw in the piano roll, snap and ⌥ (nudge
   included), Escape restoring a drag, focus on any press, the edit
   cursor for pastes, Z, ⌘L, ⌘E, the menus' order, and a menu for
   unwarped audio. docs/12 rewritten to match. Left for later: ⌥-wheel
   track height, the audio editor's handles on the shared edge zones.
2. **Time selection** (built): the arrangement's range and its commands,
   Insert and Delete time, ⌘J, ⌥-drag duplicate, ⌘-drag to draw a clip,
   the piano roll's range. The audio editor's range is later.
3. **Note editing** (built): held notes while pressing and dragging,
   playing or not, the HEAR latch, the keyboard column, lit keys and
   notes.
4. **Multi-clip editing** (built): tabs, ghosts, the song-time axis,
   focus by tab only. Audio clips among them are later.
5. Pinch zoom uses a native gesture hook.

The accessibility tree (docs/32) leans on phase 1: one command table
and one gesture layer give every element a known set of actions.
