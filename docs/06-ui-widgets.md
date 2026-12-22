# 06 — UI system

The frame looks like 2000s pro audio hardware rendered by a computer
that cares about pixels: packed, nothing wasted, never crowded. Chamfered
faceplates, 1px bevels, dot-matrix readouts, one warm accent. It should
feel like an expensive console and behave like a 2026 app.

This doc is the whole UI contract: pixel grid, type, materials, displays,
the control catalogue, sizing, interaction, and the `Ui` core that makes
it cheap to write and cheap to draw. docs/12 covers per-view pointer and
keyboard behaviour; docs/15 covers how machine panels are declared.

## North star

**Look:** 2000s instruments and consoles. Reason 2–4, Pro-53, early Logic,
a Mackie strip, a Juno faceplate, Winamp's display. Hardware is flat
bevelled metal with a naive, sharp skeuomorphism: material you feel more
than see. The logo (flat chamfered slab, brushed finish) sets the tone.

**Behaviour:** none of the era's pain.

- No blocking modal dialogs. Pickers, prompts, file ops are inline,
  non-modal, or context menus.
- Every value is direct-manipulation: drag, fine-drag, type, reset.
- Hover, focus, armed and active state are always visible.
- Keyboard-driven, undoable, no submodes you can't escape.

When a decision is ambiguous, pick the option that serves both: looks
like hardware, acts like a modern instrument. Nothing should surprise a
user who has used any DAW in the last ten years.

## Pixel grid

The UI is laid out in **logical pixels, as `i32`**. There are no
fractional rects anywhere in UI code.

- **Grid:** positions and sizes are multiples of 4. Standard row is 20;
  compact row is 16. A 1px line or bevel is the only thing off the 4-grid.
- **1 logical px = 1 macOS point.** Base sizes are chosen so 1× reads at
  the size of native macOS UI (body text ≈ 13pt); retina doubles it.
- **Scale** maps logical to device pixels, chosen once per frame:
  - **Integer (1×, 2×, 3×).** The default and the reference look. Every
    logical pixel becomes an s×s block: bevels, glyphs, sprites, all
    nearest-neighbour exact. Retina runs at 2×.
  - **Fractional (e.g. 1.5×).** Supported for accessibility and odd
    displays. Rect *edges* are rounded to device pixels (so adjacent
    rects never gap or overlap), bevels are `max(1, round(s))` device px,
    text uses the vector face (see Type), and control sprites are
    regenerated at the device size (see Controls: they are procedural,
    so this is free).
- The window uses `FLAG_WINDOW_HIGHDPI`; the renderer owns the logical →
  device transform. UI code never sees device pixels.

Why this matters: the current code scales by 1.15 with `f32` rects and
rounds in ~170 places, so 1px edges land on half pixels. Integer logical
coordinates plus one transform make pixel-perfect the default instead of
a discipline.

## Type

Two modes, one layout.

- **Pixel mode (integer scales): Tamzen.** Loaded from BDF files in
  `vendor/tamzen/` by a small parser at startup (BDF is plain text; no
  build step). Strikes:
  - **Body:** Tamzen 8×16, regular and bold (9px caps, ≈ macOS 13pt):
    names, menus, titles, body text. Sits in a 20px row.
  - **Legend:** Tamzen 6×12, uppercase, regular and bold (5×7 caps, the
    small-caps effect): faceplate labels, strip titles, readouts, units.
    Its caps are also the display dot-matrix face.
  At 2× and 3× the 1× strike is pixel-multiplied, not swapped for a
  bigger strike, so the UI looks identical at every integer scale.
- **Smooth mode (fractional scales): a vector face** (SF Pro / SF Mono from
  the system, Helvetica/Menlo fallback) rasterized **at the exact device
  pixel size** with point sampling. Never rasterize at 2× and filter down:
  that is what makes the current text blurry.
- **Mono / numeric:** Tamzen is monospaced, so readouts use it as is; SF
  Mono in smooth mode. Numeric readouts use tabular digits so values
  don't jitter while dragging.
- **Baselines:** text is placed by the font's ascent, never by
  eyeballing. In a row, every run shares one baseline: a value and its
  unit ("124.0 BPM") sit on the same line even when the unit is the
  legend face.
- **Coverage:** ASCII + Latin-1 + the punctuation and ⌘⇧⌥⌃ set already
  used for menus, plus • ← → synthesized like the key symbols. Missing
  glyphs fall back to the vector face.
- **Text that doesn't fit** is clipped to its box, never drawn past it,
  and never shrunk. `Ui.marquee` slides it back and forth in whole
  pixels (18 px/s, a 1.2 s pause at each end) to show the rest: labels
  such as track names only while hovered, displays (a mixer strip's
  insert list) whenever they're truncated.

## Materials

The frame is lit by one light source, **top-left**. Bevels, gradients and
engraving all agree with it.

### Surfaces

| Layer | What | Treatment |
|---|---|---|
| **Chassis** | window background (only ever visible where nothing is laid out yet) | darkest grey, noise |
| **Faceplate** | pane headers, machine strips, transport, track headers | raised 1px bevel, noise, faint vertical gradient, optional chamfer |
| **Well** | displays, text fields, meter slots, slider slots | sunken 1px bevel, near-black, **flat** |
| **Working surface** | arrangement grid, piano roll, waveforms | flat, dark, no material |
| **Control** | knobs, caps, levers | drawn hardware (see Controls) |

Rule: **material belongs to hardware, data sits on flat dark glass.**
Anything that shows the user's work (clips, notes, curves, meters) is
flat. That contrast is what reads as "expensive console".

### Packing

Panels are bolted edge to edge like console modules. **No gaps, no
margins, no padding between panels:** plates tile their region exactly
and the chassis never shows between them. Adjacent plates share a single
1px seam: every tiling plate draws its dark edge on its right and bottom
only (`Outline.seam`); a free-standing object (a cap, a menu) draws all
four (`Outline.all`). Content starts right inside the bevel; breathing
room comes from the controls' own fixed cells, never from padding.
Leftover space in a row is filled with a blank plate, not left as
chassis.

**Toolbars** (the window header, the transport, pane title bars) are rows
of flush tiles: every button, segmented group and display in a bar is a
full-height section of it, sharing the bar's seams (`flush` on buttons
and displays, `segmentedFlush`). Nothing floats inside a bar with a
margin around it; the rest of the bar is a blank plate tile.

### Bevels

Exactly 1 logical pixel. Raised: highlight top/left, shadow bottom/right.
Sunken inverts. A faceplate edge against the chassis gets a 1px dark
outline outside the bevel. No drop shadows, no rounded corners.

### Chamfer

The one signature shape, taken from the logo: a 45° corner cut of 2 or 4
logical px. Used on faceplate corners (machine panels, the transport
block, pane headers' outer corners). Never on controls, wells or data.
A chamfer is drawn as stepped pixels, so it stays pixel-exact.

### Noise

A single precomputed tile (128×128, seeded, generated at startup)
multiplied into chassis and faceplates.

- Drawn 1:1 and anchored to the screen pixel grid: never scaled, never
  filtered, doesn't scroll with content.
- Amplitude ±2–3 levels (of 255). If you can see it, it's too strong.
- It doubles as dither for gradients, so they never band.

### Gradients

Vertical only, faceplates only, at most 6 levels of brightness over the
full height of the surface, lighter at the top. Implemented as per-vertex
color on the faceplate quad; no textures.

### Engraving

Faceplate legends get a 1px dark offset (down) under light text, as if
printed into the plate. Legends only: never data, menus or displays.

### Strengths are tokens

Noise amplitude, gradient delta, engrave alpha and chamfer size are named
theme tokens. The gallery has a "materials off" switch. Target: nobody
notices materials are on; everybody notices when they're off.

## Palette

Tokens, not literals. Starting values (from the current theme):

| Token | Value | Use |
|---|---|---|
**Graphite:** neutral greys with a faint blue cast and clean steps
between layers (chassis < pane < face), so packed panels read apart
without gaps; accents are saturated but few. Values live in
`ui/style.zig`:

| Token | Value | Use |
|---|---|---|
| `chassis` | `#111215` | window background |
| `face` | `#33363c` | faceplate fill |
| `face_hi` | `#4e525a` | bevel highlight |
| `face_lo` | `#23252a` | bevel shadow |
| `edge` | `#08090b` | seams and outlines |
| `pane` | `#1a1c20` | working-surface background |
| `pane_alt` | `#1f2126` | selected lane, note grid |
| `well` | `#0a0b0d` | display / field background |
| `grid_sub` / `grid_beat` / `grid_bar` | `#22252a` / `#2a2d33` / `#3a3e46` | time grid |
| `key_white` / `key_black` | `#c9ccd1` / `#15161a` | piano keys |
| `text` | `#eceef0` | primary text |
| `text_dim` | `#a7abb2` | secondary text, legends |
| `text_mute` | `#6f747c` | disabled, hints |
| `accent` | `#ffb23e` | amber: selection, playhead, focus, "active" |
| `play` | `#3ddc84` | transport play |
| `rec` | `#ff4d4d` | record, arm, clip warnings |
| `mod` | `#6b8cff` | modulation, CV |
| `auto` | `#d65cff` | automation: the automated-control LED (docs/22) |
| `vfd` | `#ff9a2e` | display segments (amber-orange VFD) |
| `vfd_hi` | `#ffd49a` | a readout being dragged |

- **Accent amber means "active" and nothing else.** Selection, playhead,
  focus ring, lit latch LEDs. Displays glow `vfd`, a deeper orange that
  only ever appears behind glass, so the two never read alike. Track colors never use amber/yellow hues;
  project colors outside the track set are snapped to the nearest one.
- **Track colors** are the fixed set `style.track`: rose, lime, green,
  teal, sky, indigo, violet, pink, red, plum, steel, slate. Saturated but
  controlled; none of them amber or yellow. Each comes light (40% toward
  white), as is, and deep (40% toward black), `style.track_shades`; a
  track takes any of them from the color picker its color strip opens.
- Machines may override `vfd` and LED colors for their own panel.
  That is their personality inside the frame's rules.

## Displays

Readouts simulate OLED/VFD glass: Winamp from another dimension. Displays
are the only things that emit light.

- **Well:** sunken bevel into `well` (near-black, very slightly tinted).
- **Face:** Tamzen 6×12, whose caps are exactly 5×7 (the classic LCD
  cell), laid out on a fixed 6-px cell grid. At device scale 2 and up a
  1-device-px mesh in the well color on every logical pixel boundary
  turns the solid glyphs into dots: the matrix comes from the grid, not a
  filter.
- **Ghost cells:** every cell's unlit 5×7 box shows at ~5% of `vfd`.
- **Glow:** each display glyph has a pre-dilated halo variant in the atlas,
  drawn under it at low alpha. Edges stay sharp; nothing blurs at runtime.
- **Afterglow:** scopes and meters decay over a few frames instead of
  clearing. Scopes keep their last few traces (a bounded per-id history)
  and redraw them with falling alpha; meters keep a decaying peak in
  per-id widget memory. Both only request frames while something moves.
  No render textures.
- **No** CRT scanlines, curvature or flicker: wrong era.

Where displays go: transport (position, BPM, meter), machine title strips,
panel displays (envelope, LFO, scope), meters. Not in menus, the
arrangement or the piano roll: those are working surfaces.

**Title-strip display:** each machine's title strip carries a small
display. It shows the preset name; while a control is touched it shows
`PARAM value unit` ("CUTOFF 1.25 kHz"), then returns to the preset after
~1s. This is the value channel: machine panels print no per-control
readouts (a value is not a label), as on hardware.

## Control catalogue

One family per call, variants as options. Every control:

- comes in **fixed sizes** (S / M / L; a panel uses one tier, see Sizing),
- shows **idle, hot, active, focused, disabled** and, where it has a
  modulatable value, **modulated** (a thin `mod`-colored arc/bar showing
  where modulation currently pushes it) and, where it can be automated,
  **automated**: it draws its effective (automated) value and lights a
  square 4 `auto` LED at the right end of its legend; hollow when
  overridden by hand (docs/22 §Automated controls),
- follows the **interaction contract** below,
- is hardware: lit top-left, parked on a faceplate. Only LEDs and
  displays glow.

### Knobs

Sizes **L 40 / M 32 / S 24** (square cell, legend above, optional readout
below).

| Variant | Behaviour |
|---|---|
| `plain` | value arc from min |
| `bipolar` | arc from centre, detent at 0 |
| `stepped` | detents; printed legends around the knob (rotary selector) |
| `encoder` | endless, no stops; LED ring shows value |

### Sliders and faders

A fixed-size cap sprite on a sunken slot with printed ticks. The **travel
length** varies (multiples of 4); the cap doesn't.

| Variant | Use |
|---|---|
| `fader` | long-throw channel fader (mixer strips) |
| `slider` | panel slider (Juno/SH-101 envelope banks) |
| `mini` | dense rows |

Vertical or horizontal; any of them can be `bipolar` (centre detent).

### Switches and buttons

| Variant | Behaviour |
|---|---|
| `toggle` | bat-handle lever, 2 or 3 positions (panels: 2) |
| `slide` | slide switch, 2 or 3 positions, very compact |
| `latch` | square cap, stays down; LED above or lit cap |
| `momentary` | same cap, no latch |
| `segmented` | row of joined caps, exactly one down (range, mode) |

A bypass latch's LED is never dark: green while the device runs, red
while bypassed (`led_off`). The touch display names what a latch does,
not its cap text: `BYPASS OFF`, `POWER ON`, `KEY KICK`.

### Selectors

| Variant | Behaviour |
|---|---|
| `rotary` | the `stepped` knob |
| `list` | vertical option column (octave, waveform); click or drag through |
| `display` | value on a small display with a ▾ in the glass; click it for the option grid, drag vertically or ⌘-scroll to step |
| `dropdown` | opens a menu (menus are their own system) |

The display select has no caps: the glass is the control. Its options
open under it as an **option grid**, printed on the same glass (one
column up to 10 options, then more columns): hover lights a cell, release
or ↩ picks it, the arrows move, esc or a press outside closes, and the
current value carries a lit marker. Numeric readouts that step (tempo,
the rack's fields) put a ▴ over a ▾ inside their glass's right edge
(`glassSteps`) instead of a separate stepper tile; dragging the readout
still sets it.

### LEDs

Shapes: **round** 3 / 5 / 7, **square** 4 / 6, **bar** (rect, any length on
the grid), **triangle** (direction). Mono or bicolor. States: off (ghost),
dim, on; **blink is driven by the host clock** so every blinking LED is in
phase. Composites:

- **ladder** — plain segmented bargraph (levels that aren't audio),
- **ring** — around an encoder,
- **step row** — sequencer steps.

### Meters

Audio level uses the pro bargraph (`meter`, `meterStereo`), not a ladder:

- **dB scale, not linear:** -60…0 dBFS, piecewise so the top gets the
  resolution (0 → 100%, -6 → 78%, -12 → 61%, -18 → 48%, -48 → 10%).
- **Zones:** green below -12, yellow -12…-3, red above -3. Unlit
  segments show their zone color as dark ghost glass; segments are 2px
  with 1px gaps (1px + 1 on bars under 6px wide).
- **Peak over RMS:** the RMS body is full brightness, the peak above it a
  step dimmer, so loudness and transients read at once.
- **Ballistics:** display falls at 26 dB/s; a peak-hold segment holds
  1.2 s then falls at 18 dB/s; a clip LED latches on any sample ≥ 0 dBFS
  until clicked. State lives in widget memory keyed by the meter's id.
- **Graduated when there's room:** tick + dB label at 0, 3, 6, 12, 18,
  24, 36, 48. A stereo pair shares one centre scale between the bars
  (SSL-style); a mono meter puts it beside the bar. Narrow meters (track
  headers) drop the scale and keep the clip LED.

### Later

Pads, jacks/patch points, XY pads. Not in the first catalogue.

### How controls are made

Every control is **drawn procedurally in Zig** (`ui/sprites.zig`); no
image assets, changing the look is a code change.

- **Static parts are atlas sprites** built at startup: knob caps, fader
  caps, lever positions, LED bodies/lenses/halos, display-glyph halos,
  the noise tile.
- **Dynamic parts are exact pixel runs** emitted per frame from tables
  built at startup: a knob's value arc and modulation ring are its ring
  pixels sorted by sweep position (lit = a contiguous range), the pointer
  is every pixel within half a pixel of its segment. Any angle, no
  filmstrips, pixel-exact at every size.
- Sprites are authored at 1× and pixel-multiplied by the integer scale.
  Fractional scales regenerate them at the device size (not built yet:
  Phase 1 ships integer scales).

Machine manifests (docs/15) use the same catalogue: a control names its
widget (`as-fader`, `as-radio`, …) or takes the default for its kind, and
the panel draws it at the panel's tier. Panels use the **panel forms**:
legend-topped cells sized by the tier — `faderCell`/`faderKind`, `latch`
(legend over an LED cap), `radio` (legend over joined LED caps),
`displayField` (legend over a display select), plus
`toggleCell`, `slideCell` and `listCell`, which size themselves from their
marks and options. Authors never draw controls.

## Interaction contract

The same everywhere, so nothing surprises.

- **Drag** vertically to set (horizontal for horizontal sliders). Drag is
  relative (per-frame delta), so switching modifiers mid-drag never jumps.
- **Shift** while dragging = fine (10×).
- **Double-click** = reset to default.
- **Type:** a focused control or a click on its readout accepts a typed
  value (with units: `1.2k`, `-6db`); Enter commits, Esc cancels.
- **Arrow keys** step a focused control; Shift+arrow is fine.
- **Wheel belongs to the viewport.** Controls take the wheel only with ⌘
  held. Panels never capture scroll.
- **Undo** covers every value change; one drag = one undo step.
- **Hover** shows the value in the title-strip display and a tooltip after
  the delay (docs/12 §Tooltips).
- **Focus:** value controls (knobs, sliders, selectors) take focus on
  click so the arrow keys step them afterwards; buttons and caps
  never take focus on click (Enter must not re-fire the last
  clicked button). The 1px `accent` focus ring only shows once the
  keyboard is in use (focus-visible): any pointer press hides it again.
- The cursor changes on hover for every draggable thing (resize for
  splitters, vertical arrows for value drags).

## Sizing

Controls have fixed sizes; containers adapt, controls don't stretch.

- A panel (docs/15) is laid out for a **tier** (L/M/S). Its **natural
  size** at that tier is computed from its declaration: strips size to
  their controls, not to leftover space.
- The container picks the **largest tier at which every control fits**,
  and applies it to the whole panel. All knobs on a panel match.
- Below the smallest tier the panel **stops shrinking**: the container
  scrolls (the machine bay scrolls horizontally) or clips. A 2px knob is
  not a knob.
- The machine bay snaps its height to tier boundaries while the splitter
  is dragged, and packs several machines side by side when they fit.
- Empty panes collapse. An empty clip editor does not keep 160px of
  "no clip selected".

### Splitters

`ctl.split(ui, r, key, &size, opts)` divides a region at a draggable
seam and returns the two rects; the caller owns the size (logical px, so
it persists with the project or window state).

- **The seam is the splitter.** No divider bar: the first pane's own 1px
  seam, with a ±3px grab zone. Hover and drag show the resize cursor and
  light the seam amber (drawn on the overlay list, above the panes).
- **Grab zones win.** Splitters use hover priority 1, so a control drawn
  later under the grab zone doesn't steal it.
- **Moves in whole logical pixels**; minimums keep both panes usable.
- **Tier snapping:** panes with fixed-size content (the machine bay) pass
  their natural-size tiers and jump between them as the seam passes each
  midpoint. Continuous panes (arrangement, piano roll) track the pointer.
- **Double-click** folds a pane to its title strip and back (the size is
  remembered).

## The `Ui` core

Widgets are functions; state lives in one context. Nothing outside the
renderer calls raylib.

```zig
pub const Ui = struct {
    in: Input,            // snapshot: mouse, wheel, keys, mods, text, time
    scale: Scale,         // integer or fractional; logical → device
    hot: Id, active: Id, focus: Id,
    ids: IdStack,         // bounded scope stack
    dl: *DrawList,
    // overlays (seam highlights) queue into a second list drawn last
};

// ui/controls.zig — each takes its cell rect; fixed-size controls centre
// themselves in it. `knobCell(size)` etc. give the natural cell size.
pub fn knob(ui: *Ui, r: Rect, key: anytype, v: *f32, o: KnobOpts) bool;   // changed
pub fn slider(ui: *Ui, r: Rect, key: anytype, v: *f32, o: SliderOpts) bool;
pub fn toggle(ui: *Ui, r: Rect, key: anytype, v: *u8, o: ToggleOpts) bool;
pub fn slide(ui: *Ui, r: Rect, key: anytype, v: *u8, o: SlideOpts) bool;
pub fn button(ui: *Ui, r: Rect, key: anytype, on: ?*bool, o: ButtonOpts) bool; // clicked
pub fn segmented(ui: *Ui, r: Rect, key: anytype, v: *u8, labels: []const []const u8) bool;
pub fn list(ui: *Ui, r: Rect, key: anytype, v: *u8, options: []const []const u8, label: []const u8) bool;
pub fn displaySelect(ui: *Ui, r: Rect, key: anytype, v: *u8, options: []const []const u8) bool;
pub fn led(ui: *Ui, x: i32, y: i32, shape: LedShape, s: LedState, col: Color) void;
pub fn ladder(ui: *Ui, r: Rect, key: anytype, level: f32, o: LadderOpts) void;
pub fn display(ui: *Ui, r: Rect, text: []const u8, o: DisplayOpts) void;
pub fn scope(ui: *Ui, r: Rect, key: anytype, pts: []const f32, col: Color) void;
// planned: field (text entry, typed values)

// ui/menu.zig — one open menu at a time, explicit u64 key.
pub fn openBelow(key: u64, r: Rect) void;              // drop-down under a tile
pub fn openContext(ui: *Ui, key: u64, r: Rect) bool;   // right-click in r
pub fn command(key: u64, items: []const Item) EditCommand; // root, per frame
pub fn pick(key: u64, items: []const Item) ?u32;
pub fn subOpen(key: u64, level: usize) ?u32;           // expanded row's id
pub fn subPick(key: u64, level: usize, items: []const Item) ?u32;
pub fn tip(ui: *Ui, r: Rect, text: []const u8) void;
```

- **Rects are `i32`**, logical. `Rect` has RectCut-style helpers
  (`cutTop(h)`, `cutLeft(w)`, `grid(cols, rows)`, `inset(n)`) for pane
  layout. Panels use the tiered natural-size layout from docs/15.
- **Ids are explicit.** `Id = hash(scope stack, key)` where `key` is a
  param id, a pointer, or an index. Scopes are pushed per pane, track,
  machine. Never derived from a rect: rect-hash ids break when layout
  moves mid-drag and collide on equal rects. Debug builds assert no
  duplicate id per frame.
- **Input is a snapshot** built once per frame. Widgets read `ui.in`, never
  raylib. The `active` id owns the pointer from press to release, even
  when the pointer leaves its rect.
- **Draw list** of seven primitives: `rect`, `vgrad`, `sprite` (atlas
  region; also fractional rects for device-pixel detail), `tile` (noise,
  screen-anchored), `line` (curves), `clip_push` / `clip_pop`. Bevels,
  plates, chamfers and text are helpers on `Ui` that emit these. One
  renderer (`ui/draw.zig`) flushes it; a `texture` primitive arrives with
  the push-pixels escape hatch.
- **One atlas:** fonts, halos, the noise tile and every control sprite
  share one texture, and raylib's shapes texture points at the atlas's
  white texel, so fills batch with sprites.
- **Clipping:** each push intersects its parent in logical pixels. At
  integer zoom the renderer crops fills, screen-anchored tiles and
  unscaled glyphs before submission. This keeps them in the same batch
  across clip boundaries. An edge that needs hardware clipping (such as
  a partially visible gradient) starts a scissor for that clip. Popping
  it leaves the parent on the logical stack. At fractional zoom the
  renderer uses hardware clipping to preserve device-pixel rounding.
- **Redraw on demand.** The frame is rebuilt when there's input, when the
  transport plays, or when something calls `ui.animate()` (afterglow,
  blinking, tooltips pending). Otherwise the loop waits for events
  (raylib `EnableEventWaiting`). A laptop DAW shouldn't redraw an idle
  screen at 120 fps.
- **Budget:** the whole UI builds and draws in < 1 ms per frame at 1×
  with a full machine bay.

## Menus and tooltips

- **Menus** are floating faceplates: 1px hard edge, 18px rows in the body
  face, shortcut hints right-aligned in the legend face (⌘ ⇧ ⌥ ⌫ ↩ ↑ ↓
  are pixel glyphs synthesized into Tamzen), ▸ on submenu rows,
  engraved separators. The selected row is an amber bar with chassis
  text. Submenus open beside their row and flip left at the screen edge.
- An open menu is **modal**: panes and Ui widgets see no pointer or keys
  until it closes. Hover selects and expands; release picks; a press
  outside closes. The opening press never picks (the menu arms on its
  release) unless the pointer dragged away (press-drag-release).
- **Keyboard:** ↑/↓ move, → or ↩ opens a submenu, ← backs out, ↩ picks,
  Esc closes.
- Callers tick the open menu every frame; items (labels included) are
  copied, and the menu draws after every pane, before `Ui.render`.
- **Tooltips** appear when the pointer rests over a rect for 0.45s:
  legend text on a `face_hi` tag with a hard edge, below-right of the
  pointer. No key: resting is the trigger. A press hides the tip until
  the pointer moves; menus, modals and drags hide it.

## Text fields

`ui/text_field.zig`: `TextBuf` is the bounded editing model (cursor,
selection, word moves, printable ASCII) and `field(ui, r, key, &buf, o)`
the widget: a flat well with the text, an amber selection and a blinking
amber caret (restarting on every edit). It edits while focused: click to
place the caret, drag to select, double-click selects all; ←/→ (⌥ or ⌘
by word, ⇧ extends), Home/End, ⌫/Del, ⌘A/C/X/V; Enter commits, Esc
cancels. Editing keys auto-repeat. The body face at ≥ 18px, the legend
face below (clip name bands). Inline renames open focused with the name
selected and commit on a press elsewhere.

## Preset browser

A machine's preset menu opens with **Browse…**: the browser takes the
device's panel area until closed (src/ui/preset_browser.zig). A search
field on top (every typed word must appear in the preset's name, any
case), banks down the left (the name's first folder, plus ALL), the
matches in a well on the right with `bank / sub / name` paths and a
count. Up/Down (and Page keys) move and load, a click loads, a
double-click or Enter loads and closes, Esc or × closes. The selection
is amber; the loaded preset reads in `vfd`. It only asks the machine for
preset names by index, so it serves every machine, a rack included.

## Dialogs

`ui/dialog.zig`: `begin(ui, screen, key, title, w, h)` dims the screen and
draws a centred chamfered faceplate with an engraved bold title and an
engraved rule; it returns the body, the button row, and whether Enter or
Esc was pressed. Bodies are packed rows (`row(ui, &body, "LABEL", h)`:
engraved legend, then catalogue controls: latches, sliders, dot-matrix
displays). `buttons(ui, r, labels, default)` is a right-aligned row of
76px caps; the default (Enter's action) is lit green. `Frame.title` is
the title bar right of the title, for a dialog's own controls (the
Export sheet's preset). Longer dialogs are **sections**, not walls of
caps: `section` heads one with an engraved legend and a rule,
`rowW` is a row with a wider label column, and `hint` puts a dim line
of explanation under a control. Choices of more than three options
are display selects (dropdowns), not rows of latches; a select can show
what a DEFAULT entry stands for, dimmed (`SelectOpts.shown`, `dim`) and
can be `disabled`. A dialog with more than one page uses **tabs**
(`ctl.tabs`): flush tiles across the dialog under its title, the chosen
one the plate below it with an amber top edge, ⌘1… to pick; whatever
belongs to every page sits beside them. A list of on/off rows uses
`ctl.ledToggle`, a round LED that is its own switch. Dialogs are modal:
the host calls `Ui.suppressInput()` while one is open, and `begin` hands
the input back to the dialog's widgets (`Ui.unsuppressInput`) unless a
menu opened from the dialog owns it.

## Splash

The 2000s way: a 720x426 card centred in the main window, `splash.png`
above a packed status strip (wordmark, dot-matrix status naming the
machine being compiled, the version as "BETA 0.0.5", LED progress), a hard 1px frame, no shadow. It is
redrawn on the empty chassis between machine compiles; once the workbench
is up the card stays over the live UI for 1.2s and then vanishes, at once
on any click or key. It never takes the input. Opening a project later
brings the card back the same way: the open runs between frames, and the
card names each track as it is built.

## About

The splash card again, with the credits over the photo: a dark glass
panel down its left side lists the author, thanks, the third-party work
built in (with its license) and the sounds, and the strip carries the
version, LICENSES (the app's license files in Finder) and CLOSE. It
opens from the transport bar's logo and from Slab > About Slab, which
replaces AppKit's panel. Modal like a dialog; a click outside the card,
Esc or Enter closes it.

## Escape hatch: push pixels

A machine that needs its own visual (spectrum, waveshaper curve) asks the
host for a client rect with a raw pixel buffer (`[*]u32` RGBA, `w`, `h`,
`stride`). The host owns the backing render texture, clears it before
the callback and uploads it after; it enters the draw list as a `texture`
primitive. The machine never allocates or frees it. See docs/15 §Escape
hatch for the fy-side API.

## The gallery

`slab --gallery` opens one screen with every material, palette token,
type strike, display, and every control family × size × state, with a
materials-off switch and a scale selector. The look is tuned there first;
panes adopt it after.

## Working surfaces

The arrangement and piano roll (`ui/surfaces.zig`) are flat glass framed
by hardware. The user's material is the most saturated thing on screen;
the grid is quiet.

- **Time grid:** 1px lines in three steps, `grid_sub` < `grid_beat` <
  `grid_bar`; subdivisions only when ≥ 6px apart; alternate bars get a
  faint (+2%) wash so long rows stay readable.
- **Ruler:** a faceplate above the grid: engraved bar numbers, beat and
  bar ticks, the loop as an amber bracket along its bottom edge (the loop
  lives in the ruler; it isn't smeared across the lanes), and an amber
  ▼ marker for the playhead.
- **Playhead:** a 1px `accent` line through every lane.
- **Track header** (right of the lanes, one per lane): faceplate with a
  5px full-height color spine (a click opens the color picker), a 6px
  rail per enclosing group in its color, name (body font), R/M/S as lit latch caps
  (rec red, mute blue, solo yellow), a mini volume slider, and a ladder
  meter on the right edge. Standard lane: 40px (two 20px rows); each
  automation lane adds a 40px row under it with its own header
  (docs/22).
- **Clip:** 1px edge in the track color darkened, a 12px name band in
  full track color with dark legend text, a body tinted from the track
  color (72% toward `pane`) carrying a note or waveform preview in a
  lighter tint. Selected: 1px amber outline.
- **Automation:** breakpoint line in the track color, 3×3 hollow point
  handles (filled `accent` when selected), `hold` segments as steps,
  parameter name as a muted legend in the lane. Where a clip lane
  overrides, the track curve draws muted under the clip's (docs/22).
- **Piano roll:** key column faceplate (one row per semitone; white bed,
  black keys as 62%-wide bars, seams on E|F and B|C, octave labels on
  C), note grid with black-key rows darkened and octave lines on B|C,
  notes as flat blocks whose brightness follows velocity with a 1px top
  highlight, amber outline when selected. Velocity lane below: a 3px stem
  per note with a lit cap.
- **Pane titles** (clip editor, machine bay) are 20px faceplates with the
  same 3px color bar and the name in bold body type. The clip editor's
  head uses flush SELECT, DRAW and CHORD tools, follow mode, a title
  (engraved NOTES/AUDIO + clip name), expression, audition, key/scale,
  groove, collapse and close. Groove hides first when space runs short.

## App layout (current)

```
┌──────────────────────────────────────────────────────────────┐
│ TOP BAR  project · transport · BPM · position · meter · snap │
├───────────────────────────────────────────────┬──────────────┤
│ ARRANGEMENT  (ruler, loop, clip lanes)        │ TRACK HEADERS│
│                                               │ name R M S   │
│                                               │ pan · vol    │
│                                               ├──────────────┤
│                                               │ MASTER       │
├───────────────────────────────────────────────┴──────────────┤
│ CLIP EDITOR  piano roll + velocity / audio clip  (collapsible)│
├──────────────────────────────────────────────────────────────┤
│ MACHINE BAY  instrument + inserts of the selected track       │
└──────────────────────────────────────────────────────────────┘
```

- The top bar ends in the master section before the logo: KILL (stop
  and reset every machine: hung notes, tails), the master VOL fader, and
  the OUT meter (horizontal stereo bargraphs around a shared dB scale).
- The clip editor opens when a clip is selected and collapses when empty.
- The machine bay shows the selected track's chain; machines are added
  from its "+" menu. Each machine is a faceplate with a title strip
  (name, title display, preset, bypass) and its declared panel. The green LED beside
  the instrument name flashes on note-on events for the selected track.
  Effect cards end in an I/O column: IN and OUT stereo bargraphs around a shared
  dB scale, fed by block peaks the engine writes per effect
  (`Effect.io_peak`), so every effect meters without kernel support.
- Mixer view (Tab, planned): channel strips per track + master, built
  entirely from the catalogue (fader, bipolar knob for pan, latch buttons
  for S/M/R, ladder meter, sends).
- Piano roll and arrangement behaviour: docs/12.

## Pop the face

`⌥E` over a machine (or its title-strip menu) splits its frame: panel on
top, source below (`panel` and `dsp` words in tabs). Saving hot-patches;
the panel redraws and audio picks up the change next block (docs/09).
`⌘`-click a control to open the source at the word that declared it
(needs manifest source locations from fy).

## Migration from the current UI

1. **Core + gallery** alongside the existing UI (done).
2. **Panes one per commit:** top bar, track headers, machine bay and
   panels, arrangement, piano roll and audio editor, menus and tooltips,
   rename field and dialogs (done).
3. **Delete the legacy toolkit** (done): `widgets.zig`, `theme.zig` (and
   its `ui_scale`/`font_scale`), the raylib `fonts.zig`/`icons.zig`, rect-
   hash ids, and raylib drawing outside `ui/draw.zig`. The working-surface
   panes keep their float-rect interaction code on `ui/pane_input.zig`:
   the pointer from `Ui.raw_in`, one pane drag at a time, cursor requests
   forwarded to the Ui.
4. **Next:** move that interaction onto Ui behaviours and i32 rects,
   collapse empty panes, enable redraw-on-demand, verify pixel alignment
   with zoomed captures at 1× and 2×.
