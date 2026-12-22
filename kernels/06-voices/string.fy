( string.fy — plucked-string voice: a digital waveguide [Karplus-Strong as
  Jaffe and Smith extended it], tuned for electric bass.

  One delay loop per voice holds the traveling velocity wave.  Each sample:

    ring read at w - D [Lagrange, 4 taps]
      -> loss shelf [decay per partial]
      -> 16 dispersion allpasses [stiffness: upper partials run sharp]
      -> + excitation  -> the frets [a one-sided stop]  -> ring write at w

    loop signal - itself pickup-pos periods ago [pickup comb]
      -> pickup resonance [2-pole LP] -> out

  What makes it sound like a string rather than a pluck-and-fade toy.
  Each was fitted against a sampled roundwound bass [Karoryfer
  fashionbass, neck pickup, DI] with tools/fit/string_fit.py:

    * DECAY sets the T60 of the low partials, HF DEC the T60 of those
      above KNEE [a harmonic number].  See string-tune.
    * STIFF is the inharmonicity B at D1 [x 1e-4], key-tracked as
      1/sqrt f; the measured bass is about 3.6 at D1 and 2.2 at D3.  The
      tuning subtracts the loss shelf's and the allpasses' phase delay at
      f0, so notes measure within a few cents.
    * HAND picks the string a note is played on [st-fret], which moves the
      pluck and pickup points along the vibrating length.
    * The excitation is a smooth velocity pulse, the finger's push and
      release, minus itself one pluck delay later.  Measured finger plucks
      [neck pickup, DI] look like this: a smooth bump a few ms wide, and an
      attack spectrum near flat to the 12th harmonic with notches at
      multiples of 1/POS.  SOFT is the pulse width.  SHAPE crossfades to a
      smoothed velocity STEP instead [a rectangle as long as the pluck
      point's share of the period, the ideal plucked string, 1/n]: a
      pick's or a pop's harder, rounder push.
    * The pickup sees the wave at its own point: a second comb [PICKUP
      POS], which also removes the loop's DC.
    * THUMP: tension modulation.  The loop shortens with displacement
      squared [the velocity follower over f], so a hard pluck starts sharp
      and settles as it decays.  At 0.5 it matches the measured bass: a
      hard low D starts ~50 cents sharp, a D3 ~7.
    * BUZZ: the frets.  The string's displacement over the last fret
      cannot pass it; the wave that would carry it past is reflected, so
      a string that swings wide rattles, each period, until it has lost
      enough.  BUZZ is how close the frets sit.  SLAP is a thumb's weight
      behind the pulse: it drives the string onto the fret and is stopped
      there, which is the click.  A pluck [SHAPE 1] from the far side
      meets the frets half a period later: a pop.  With SLAP up, notes
      on the upper half of the strings are popped and the rest thumbed.

  A note-on mutes the old note's content: for one loop length the
  feedback is masked, so the ring refills with the new excitation, while
  the old read fades out on the output over 64 samples.

  Polyphony: the ring is a host buffer per voice [manifest `buffer`], so
  every voice owns its own string.  Voices ACCUMULATE into io.out-l. )

include "../00-primitives/ctx.fy"
include "../00-primitives/math.fy"
include "../00-primitives/rand.fy"
include "../04-filters/coeffs.fy"
include "../04-filters/tpt_svf.fy"

ustruct: StringState
  ( Guitar only: second transverse wave and its independent loss and
    dispersion memories. Both rings use the same length and write head. )
  f64 side-buf  f64 side-len  f64 side-lp
  f64 side-x 16  f64 side-y 16
  f64 planes  f64 delta  f64 cross  f64 angle
  f64 normal-loss  f64 roll  f64 loop-d  f64 drive  f64 side-nw  f64 side-pickup
  f64 buf       ( host ring base pointer )
  f64 buf-len   ( host ring cells )
  f64 w         ( write index )
  f64 dl        ( loop delay in samples, gliding to dl-tgt )
  f64 dl-tgt
  f64 hz
  f64 vel
  f64 age       ( samples since note-on )
  f64 et        ( samples since the excitation began: note-on or a legato note )
  f64 gate      ( 1 held, 0 released )
  f64 clear-n   ( feedback masked while age < clear-n )
  f64 g-hi      ( loss shelf: per-period gain above the knee )
  f64 g-dif     ( gain below the knee minus g-hi )
  f64 lift-lag  f64 lift-loss  f64 stop-at  ( release contact, in samples and rate scale )
  f64 g-rel     ( flat per-period gain once released )
  f64 la        ( loss shelf one-pole coefficient )
  f64 lp1
  f64 apc       ( dispersion allpass coefficient )
  f64 apx 16    ( dispersion allpass states )
  f64 apy 16
  f64 amp       ( excitation level from velocity )
  f64 inv-w     ( 1 / excitation width in samples )
  f64 return-g  f64 return-lp
  f64 treble  ( fretted electric register, latched before pitch expression )
  f64 edge  f64 edge-g  f64 edge-rate  ( electric pick contact )
  f64 wrist  f64 wrist-rate  ( variation in expression vibrato )
  f64 fret-offset  ( semitones, latched before pitch expression )
  f64 fund-end  f64 fund-rate  f64 fund-g  ( first-mode excitation, one round trip )
  f64 flex-a  f64 pick1  f64 pick2  ( compliant pick release )
  f64 pu-g      ( pulse level: narrow pulses carry less energy )
  f64 pd        ( pluck comb delay, samples )
  f64 pk        ( pickup comb delay, samples )
  f64 choke  ( stopped-string loss per second, latched at pick contact )
  f64 nz-env
  f64 nz-k
  f64 rng
  f64 tens      ( amplitude follower for THUMP )
  f64 th-k      ( THUMP: delay shortening per tens^2, this note )
  f64 s1  f64 s2  ( pickup resonance )
  f64 stopped-hz  ( unbent pitch sets the fret and string during bends )
  f64 p0        ( MIDI pitch at note-on: where bends and slides start )
  f64 slid      ( 1 once this note's pitch motion is a slide [AUTO latches] )
  f64 q         ( the slide's fret offset from p0, semitones )
  f64 sl-env    ( slide noise: fret crossings and finger speed )
  f64 sl-rng
  f64 sl-hp  f64 sl-lp
  f64 vib-t     ( finger vibrato depth asked for, 0..1 [expression slide] )
  f64 vib       ( the depth, smoothed )
  f64 vib-ph
  ( pickups and bridge [string_body.fy] )
  f64 si        ( string the note is on, 0 = lowest )
  f64 z         ( string impedance relative to the low string: ref-hz / open hz )
  f64 pn1 f64 pn2   ( neck pickup taps, samples )
  f64 pb1 f64 pb2   ( bridge pickup taps )
  f64 xn f64 xb     ( string displacement over each pickup, for HEIGHT )
  f64 nw        ( this sample's ring write, for the pickup stage )
  f64 wc        ( the index it was written at )
  f64 yb        ( the wave arriving at the bridge this sample )
  f64 fade      ( the old note's read, fading out )
  ( the frets [BUZZ] )
  f64 travel 4  ( independent displacement at four frets for pops )
  f64 yc        ( string displacement over the last fret, velocity-samples )
  f64 cd        ( that fret's comb delay, samples )
  f64 ch        ( the gap to it )
  f64 cl        ( displacement leak: the string's rest position is found again )
  f64 contact  f64 decay-hit  ( envelope of the last fret collision )
  f64 gesture  f64 board  ( note random stream and latched fretless mode )
  f64 trem-rate  f64 trem-phase  f64 trem-depth  ( held finger motion )
  f64 trem-target  f64 bend  ( cents, smoothed at audio rate )
  f64 rub  f64 lift  ( winding noise on contact and lift-off )
  f64 scrape                  ( independent random stream for the hand and frets )
  f64 knock  f64 k1  f64 k2   ( low string resonance and its integrators )
  f64 scoop     ( accent notch coefficient, tracked to the note )
  f64 split     ( velocity articulation enabled at note-on )
  f64 accent    ( thumb or pop selected for this note )
  f64 tg        ( thumb: the pulse's drive, x a finger's )
  f64 el        ( thumb: how far it carries the string before the fret stops it )
  f64 e1 f64 e2 ( thumb: how far the pulse and its echo have carried it )
  f64 pg        ( pluck: its level with frets in reach, x the free pluck's )
  f64 shp       ( this note's SHAPE: 1 when SLAP pops it )
;

ustruct: StringParams
  ( user-facing )
  f64 decay      ( s: T60 of the low partials at E1, key-tracked )
  f64 hf-decay   ( s: T60 of the partials above the knee at E1 )
  f64 knee       ( harmonic where the decay turns from DECAY to HF DEC )
  f64 stiff      ( inharmonicity B at D1, x 1e-4 )
  f64 release    ( s: T60 once the note is released [finger mute] )
  f64 pos        ( pluck point, fraction of the open string from the bridge )
  f64 soft       ( ms: excitation rise time at mid velocity )
  f64 shape      ( 0 pulse [finger] .. 1 step [pick, pop] )
  f64 noise      ( finger noise into the string )
  f64 pickup     ( pickup point, fraction of the open string from the bridge )
  f64 hand       ( fretting-hand position, fret 0..12: picks the string )
  f64 tone       ( Hz: pickup resonance )
  f64 res        ( pickup resonance peak 0..1 )
  f64 thump      ( tension modulation 0..1 )
  f64 buzz       ( fret buzz 0..1 )
  f64 level
  f64 motion     ( 0 AUTO, 1 BEND, 2 SLIDE: what a note's pitch curve does )
  f64 slide      ( 0..1 slide noise: the finger on the windings, fret ticks )
  f64 vib-rate   ( Hz: finger vibrato )
  f64 vib-depth  ( semitones at full depth: how far the finger bends the string )
  f64 sel        ( pickup selector: 0 NECK, 1 BOTH, 2 BRIDGE, 3 BOTH out of phase )
  f64 pickup-b   ( bridge pickup point, fraction of the open string from the bridge )
  f64 type-n     ( neck pickup: 0 SINGLE, 1 WIDE [P-90], 2 HUMBUCK, 3 SPLIT )
  f64 type-b     ( bridge pickup )
  f64 height     ( 0..1 how close the magnets sit: output and magnetic pull )
  f64 tpot       ( tone pot 0..1; 1 is open and unloaded )
  f64 vol        ( volume pot 0..1 )
  f64 body       ( body: index into this instrument's bodies )
  f64 couple     ( bridge coupling, x the body's own )
  f64 air        ( the body's radiated sound, mixed in )
  f64 piezo      ( an under-saddle piezo: the bridge force, mixed in )
  f64 symp       ( the open strings ringing in sympathy, 0..1 )
  f64 planes  ( guitar: secondary transverse motion, latched per pluck )
  f64 fund
  f64 palm  f64 stroke  f64 feedback  f64 whammy  f64 dead-vel  ( guitar articulation )
  f64 strum  ( guitar: signed ms between adjacent strings )
  f64 humanize  f64 fretless  f64 flex  ( fretless is bass only, flex guitar only )
  f64 slap-at    ( bass only: MIDI velocity threshold, zero keeps manual SLAP )
  f64 slap       ( 0..1 a thumb's weight behind the pulse: it drives the string onto the frets )
  ( the instrument, set by the machine [const-f64] )
  f64 ref-hz     ( the pitch HF DEC, SOFT and THUMP are stated at: the low string )
  f64 b-ref      ( the pitch STIFF's B is stated at )
  f64 hf-track   ( HF DEC scales as [ref-hz / f]^hf-track: 0.75 a bass, 0 a guitar )
  f64 out-g      ( output gain: LEVEL 0.55 sits with the other instruments )
  f64 o1 f64 o2 f64 o3 f64 o4 f64 o5 f64 o6   ( open strings, low to high, Hz; unused 1e9 )
  f64 n-str      ( strings on the instrument )
  f64 body-base  ( this instrument's first body in the body tables )
  f64 coil-k     ( pickup coil widths and spacing, x the guitar's: the scale's share )
  f64 l-coil     ( H: a single coil's inductance )
  f64 r-coil     ( ohm: its resistance )
  f64 c-tone     ( F: the tone capacitor )
  ( derived — string-block-prepare )
  f64 sr
  f64 inv-sr
  f64 pk-g
  f64 pk-d
  f64 tens-a
  f64 sl-hpa  f64 sl-lpa  f64 sl-dec
  f64 vib-inc  f64 vib-a
  f64 on1 f64 on2 f64 ob1 f64 ob2   ( tap offsets per pickup, fraction of the string )
  f64 split-n f64 split-b           ( 1 if that pickup is a split coil )
  f64 wn f64 wb       ( selector weights: each pickup's share of the output )
  f64 ht-k f64 ht-a   ( HEIGHT: magnetic pull per displacement, displacement leak )
  f64 l-eff           ( the selected coils' inductance, x a single coil's )
;


( The body every string shares [string_body.fy]: the bridge, the body's
  modes, the wiring and the open strings.  Voices add their bridge force
  and pickup signal; the body word [period 1] reads them, steps, and
  clears them. )
:: BM 48 ;       ( body modes: 8 measured-style low modes, 40 dense )
:: BMF 48.0 ;
:: SYM-N 6 ;     ( open strings ringing in sympathy, at most )
:: SYM-RL 4096 ; ( cells per open string's ring )
:: SYM-RLF 4096.0 ;
ustruct: FwBody
  f64 f      ( bridge force this step: voices and open strings add )
  f64 pu     ( pickup signal this step: voices and open strings add )
  f64 vb     ( bridge velocity the last step left )
  f64 vba    ( bridge velocity being summed )
  f64 rada   ( radiated sound being summed )
  f64 mute 8 ( a note is on that string: its open ring stops )
  f64 q 48  f64 v 48   ( body modes: displacement, velocity at the bridge )
  f64 mc 48  f64 msw 48  f64 mws 48  f64 mrho 48  f64 mb1 48  f64 mb2 48
  f64 mal 48 ( drive per unit force: 2 sigma x the mode's peak coupling )
  f64 mr 48  ( radiation weight )
  f64 ea1 f64 ea2 f64 ea3 f64 eb0 f64 eb1 f64 eb2 f64 eb3   ( wiring, tone pot down )
  f64 eg f64 ed   ( wiring, tone pot open: the pickup's resonance )
  f64 e1 f64 e2 f64 e3   ( wiring states )
  f64 s1 f64 s2
  f64 vl f64 va f64 vg   ( volume pot: cable lowpass state, coefficient, gain )
  f64 pz-lp f64 pz-a     ( piezo: DC block )
  f64 rf-lp f64 rf-a f64 rflat   ( the body's flat radiation above its modes )
  f64 rv     ( radiating velocity, the last step's )
  f64 air-g f64 pz-g f64 mag-g    ( output gains )
  f64 sw 8  f64 sd 8  f64 sg 8  f64 sla 8  f64 slp 8  f64 sz 8  f64 spn 8  f64 spb 8
  ( the open strings' rings follow the struct: SYM-N x SYM-RL cells,
    FW-RING-BYTES, at FwBody.size [a ustruct tops out at 64 KB] )
;
:: FW-RING-BYTES 196608 ;

( |x| <= 1: atan to ~1e-5 rad, enough for phase-delay tuning. )
dsp: st-atan-small | x -- y |
  x x f* | z |
  z -0.0117212 f* 0.05265332 f+ z f* -0.11643287 f+ z f* 0.19354346 f+
    z f* -0.33262347 f+ z f* 0.99997726 f+ x f*
;

dsp: st-atan | x -- y |
  x fabs 1.0 f> | big |
  big  1.0 x f/  x  select  st-atan-small | r |
  big
    x 0.0 f< -1.5707963267948966 1.5707963267948966 select r f-
    r
  select
;

( type -- offset : a coil type's taps either side of its centre, as a
  fraction of the guitar's open string: a wide P-90 bobbin's edges, a
  humbucker's two coils 18 mm apart; a single coil and a split coil are
  one point. )
dsp: st-coil-off | t -- o |
  t 0.5 f> t 1.5 f< and  0.018  t 1.5 f> t 2.5 f< and 0.014 0.0 select  select
;

( type -- l : a coil type's inductance, x a single coil's. )
dsp: st-coil-l | t -- l |
  t 0.5 f> t 1.5 f< and  1.8  t 1.5 f> t 2.5 f< and 1.8  t 2.5 f> 1.4 1.0 select  select  select
;

( HEIGHT: magnetic pull per unit displacement at full height )
:: HT-K 600.0 ;

dsp: st-prep-core | ctx:Ctx state params:StringParams |
  ctx.sr | sr |
  sr -> params.sr
  1.0 sr f/ -> params.inv-sr
  params.tone sr svf-g -> params.pk-g
  ( d 0.7 [flat] down to 0.12 [Q ~4] )
  0.7 params.res 0.64 f* f- -> params.pk-d
  ( THUMP follower: ~8 ms )
  sr 20.0 svf-dc-coeff -> params.tens-a
  ( slide noise: the windings' rasp, 700 Hz - 5 kHz, a 15 ms tick )
  sr 700.0 svf-dc-coeff -> params.sl-hpa
  sr 5000.0 svf-dc-coeff -> params.sl-lpa
  -1.0 0.015 sr f* f/ exp -> params.sl-dec
  params.vib-rate params.inv-sr f* -> params.vib-inc
  ( vibrato depth follows its curve over ~30 ms: the 32-sample steps vanish )
  sr 5.0 svf-dc-coeff -> params.vib-a
  ( the pickups: each type's tap offsets, inductance and output, then
    the selector.  Two coils in parallel split the signal by inductance:
    each is heard in the share of the other's. )
  params.type-n st-coil-off params.coil-k f* | on |
  on fneg -> params.on1  on -> params.on2
  params.type-b st-coil-off params.coil-k f* | ob |
  ob fneg -> params.ob1  ob -> params.ob2
  params.type-n 2.5 f> mask>f -> params.split-n
  params.type-b 2.5 f> mask>f -> params.split-b
  params.type-n st-coil-l | ln |  params.type-b st-coil-l | lb |
  1.0 params.height 0.5 f* f+ | hg |
  ln fsqrt hg f* | sn |  lb fsqrt hg f* | sb |
  ln lb f+ | lt |
  params.sel | sel |
  sel 0.5 f< | neck |  sel 1.5 f> sel 2.5 f< and | bridge |
  sel 2.5 f> 1.0 -1.0 select | ph |
  neck  sn  bridge 0.0  sn lb f* lt f/  select  select -> params.wn
  neck  0.0  bridge sb  sb ln f* lt f/ ph f*  select  select -> params.wb
  neck  ln  bridge lb  ln lb f* lt f/  select  select -> params.l-eff
  params.height HT-K f* params.inv-sr f* -> params.ht-k
  1.0  sr 5.0 svf-dc-coeff f- -> params.ht-a
;

( params hz hand -- ratio : how much shorter than open the vibrating
  string is.  The note goes on the highest open string [o1..o6] it sits at
  or above the hand's fret on; below them all, the lowest.  Pickup and
  pluck sit at fixed distances from the bridge, so their share of the
  vibrating length grows by this ratio up the neck: the 12th fret puts a
  neck pickup a third of the way along, and the tone changes string to
  string the way it does on the instrument. )
( Guitar tuning constants are rounded to hundredths of a Hz. Allow
  0.1 cent at string boundaries so open B and high E stay open. )
dsp: st-hand-ratio | params:StringParams hand -- ratio |
  hand 0.08333333333333333 f* exp2
  params.body-base 0.0 f= 0.99994224 1.0 select f*
;

dsp: st-fret | params:StringParams hz hand -- ratio |
  params hand st-hand-ratio | h |
  hz params.o1 f/
  hz params.o2 h f* f>=  hz params.o2 f/  rot select
  hz params.o3 h f* f>=  hz params.o3 f/  rot select
  hz params.o4 h f* f>=  hz params.o4 f/  rot select
  hz params.o5 h f* f>=  hz params.o5 f/  rot select
  hz params.o6 h f* f>=  hz params.o6 f/  rot select
  1.0 fmax
;

( params hz hand -- i : the string st-fret puts the note on, 0 = lowest. )
dsp: st-string | params:StringParams hz hand -- i |
  params hand st-hand-ratio | h |
  0.0
  hz params.o2 h f* f>=  1.0  rot select
  hz params.o3 h f* f>=  2.0  rot select
  hz params.o4 h f* f>=  3.0  rot select
  hz params.o5 h f* f>=  4.0  rot select
  hz params.o6 h f* f>=  5.0  rot select
;

( Per-note loop coefficients from hz and the knobs.  Runs at note-on, on
  note-expr, and every 64 samples [control!] so the knobs act live.

  Loss is a first-order shelf, y = g-hi x + g-dif LP[x], LP a one-pole at
  KNEE x f0: partials below it lose DECAY's share per period, partials
  above HF DEC's.  Measured basses [tools/fit/string_fit.py] turn from
  slow to fast decay around the 5th-8th harmonic at any pitch, which a
  plain one-pole in the loop [loss rising as f^2] can't follow.  The
  shelf is normalized so the fundamental's per-period gain is exact.

  Dispersion: AP-N first-order allpasses, all at c = -r.  At low w each
  section's phase delay falls as g0 r w^2 / [3 [1-r]^2], and a stiff
  string needs N B n^2 / 2 less delay at its n-th partial; both go as
  w^2, so r solves r[1+r] / [1-r]^3 = 3 B N^3 / [8 pi^2 AP-N], exact in
  the low partials and saturating above w ~ [1-r] / sqrt r. )
:: THUMP-K 10.0 ;
:: FRET-END 0.3 ;        ( a 20-fret neck ends 0.315 of the scale from the bridge )
:: FRET-GAP 0.045 ;      ( gap at BUZZ 0+, x the period, in velocity-samples: a hard finger pluck swings 0.03 )
:: FRET-GAP-SPAN 0.035 ; ( how much of it BUZZ 1 closes )
:: THUMB-STOP 0.3 ;      ( the stop takes this share of what is left each sample: flesh over bone, ~70 us )
:: POP-SOFT 0.15 ;       ( ms: a popped string leaves the finger this fast )
:: POP-REACH 0.4 ;       ( with frets in reach a pluck pulls the string this many gaps from rest, soft.. )
:: POP-REACH-V 9.0 ;     ( ..and this many more at full velocity, as its square )
:: FRET-HARD 0.9 ;      ( share of the overshoot stopped each sample: 1 a rigid fret that sends the wave back whole, 0.5 one that swallows it )
:: THUMB-K 1.0 ;         ( SLAP 1: the thumb moves the string this much faster than a finger, +1 )
:: THUMB-REACH 0.5 ;     ( a thumb carries the string this share of the gap past rest, soft.. )
:: THUMB-REACH-V 0.6 ;   ( ..and this much more at full velocity: the string bends over the fret )
:: AP-N 16 ;
:: AP-NF 16.0 ;
dsp: string-tune | state:StringState params:StringParams -- |
  params.sr | sr |
  ( Bridge travel in semitones, also on the control ticks after note-off.
    Keep state.hz at the finger pitch so bends compose without accumulating. )
  state.hz params.whammy state.fret-offset f+ 0.08333333333333333 f* exp2 f* 20.0 4000.0 fclamp | hz |
  sr hz f/ | n |
  6.283185307179586 hz f* sr f/ | w0 |
  w0 cos | cw |  w0 sin | sw |
  ( per-period gains: low partials, upper partials, released )
  ( On the high strings a stopped fingertip absorbs upper partials.
    Retain the user's fundamental decay, lower the loss shelf knee. )
  state.treble state.wrist params.humanize fmin f* | stop |
  params.decay | t0 |
  state.choke hz f/ | choke |
  ( Palm pressure takes energy out on every trip. High partials
    lose more at the bridge than the fundamental. )
  params.palm dup f* hz f/ | pressure |
  -6.907755278982137 t0 hz f* f/ pressure 16.0 f* f- choke f- exp | glo |
  params.feedback 1.0 params.palm f- f* 5.0 f* hz f/ -> state.return-g
  state.accent 0.5 f> state.shp 0.5 f> and | popping |
  ( The popped wave loses energy at multiple contacts. Keep its upper
    partials alive longer in the loop between collisions. )
  params.hf-decay popping 3.3 1.0 select f* params.ref-hz hz f/ log2 params.hf-track f* exp2  f*  t0 fmin | t1 |
  -6.907755278982137 t1 hz f* f/ pressure 48.0 f* f- choke 2.15 f* f- exp | ghi |
  -6.907755278982137 params.release hz f* f/ state.lift-loss f* choke f- exp | grel |
  -6.283185307179586 params.knee f* 1.0 stop 2.4 f* f+ f/ hz f* sr f/ exp 0.0 0.9999 fclamp | a |
  ( the shelf at w0: H = ghi + [glo - ghi] [1-a] / [1 - a e^-jw] )
  1.0 a cw f* f- | dr |  a sw f* | di |
  dr dr f* di di f* f+ | den |
  glo ghi f- 1.0 a f- f* den f/ | k |
  ghi k dr f* f+ | re |
  k di f* | im |
  glo  re re f* im im f* f+ fsqrt  f/ | norm |
  ghi norm f* 0.99999 fmin -> state.g-hi
  glo ghi f- norm f* -> state.g-dif
  grel -> state.g-rel
  ( Additional loss to the support in the normal direction, per trip. )
  state.planes 0.0 f> [
    -0.18 state.planes f* hz f/ exp -> state.normal-loss
  ] [ ] ifte
  a -> state.la
  im re f/ st-atan w0 f/ | pdl |
  ( dispersion coefficient from B, key-tracked like a real set of strings )
  params.stiff 0.0001 f*  params.b-ref hz f/ fsqrt  f* | b |
  3.0 b f* n f* n f* n f*  78.95683520871486 AP-NF f* f/ 0.000000001 fmax | kk |
  2.0 kk f/ log2 0.3333333333333333 f* exp2 0.001 1.0 fclamp
  8 [ | u |  1.0 u f- 2.0 u f- f* kk f/ log2 0.3333333333333333 f* exp2 0.001 1.0 fclamp ] times
  | u |
  ( keep the chain's delay under 60% of the period so the line stays long )
  0.6 n f* AP-NF f/ 1.0 fmax | q |
  1.0 u f-  0.0  q 1.0 f- q 1.0 f+ f/ 0.97 fmin  fclamp fneg | ac |
  ac -> state.apc
  1.0  ac sw f*  1.0 ac cw f* f+  f/ st-atan 2.0 f* w0 f/  f- | pda |
  n pdl f- pda AP-NF f* f-  4.0  state.buf-len 16.0 f-  fclamp -> state.dl-tgt
  ( A bend changes tension and wave speed, not the stopped length.
    Keep the pickup positions and impedance on the original string.
    Slides still move the finger. Bass retains its existing mapping. )
  params.body-base 4.0 f< state.slid 0.5 f< and
    state.stopped-hz state.hz select 20.0 4000.0 fclamp | stopped |
  params stopped params.hand st-fret | ratio |
  params.pickup ratio f* 0.5 fmin n f* 1.0 fmax -> state.pk
  ( the pickups' taps: each coil sees the string at its own point, a
    humbucker's two coils or a wide coil's edges either side of it, a
    split coil's half nearer the neck under the low strings )
  params stopped params.hand st-string | si |
  si -> state.si
  hz 3.0 f* 165.0 fmax 800.0 fmin sr svf-g -> state.knock
  hz 11.0 f* 2200.0 fmin sr svf-g -> state.scoop
  stopped ratio f/ | fo |
  params.ref-hz fo f/ -> state.z
  si params.n-str 0.5 f* f< 1.0 -1.0 select | side |
  params.pickup  params.split-n side f* 0.012 f* params.coil-k f* f+ | cn |
  params.pickup-b  params.split-b side f* 0.012 f* params.coil-k f* f+ | cb |
  cn params.on1 f+ ratio f* 0.5 fmin n f* 1.0 fmax -> state.pn1
  cn params.on2 f+ ratio f* 0.5 fmin n f* 1.0 fmax -> state.pn2
  cb params.ob1 f+ ratio f* 0.5 fmin n f* 1.0 fmax -> state.pb1
  cb params.ob2 f+ ratio f* 0.5 fmin n f* 1.0 fmax -> state.pb2
  ( the frets: the last one sits FRET-END of the open string from the
    bridge; the gap closes as BUZZ rises.  Displacement here is summed
    velocity, so a gap is a share of the period. )
  FRET-END ratio f* 0.5 fmin n f* 2.0 fmax -> state.cd
  FRET-GAP  params.buzz FRET-GAP-SPAN f* f-  n f* -> state.ch
  1.0  1.5707963267948966 hz f* sr f/  f- -> state.cl
  ( THUMP: pitch rises with displacement squared, velocity / f )
  params.ref-hz hz f/ dup f*  params.thump f* THUMP-K f* -> state.th-k
;

( A note-on plucks the string.  A legato one [ctx.legato, the host's
  poly legato, docs/08] doesn't: the finger lands on a fret of the string
  that is ringing [a hammer-on, upward] or leaves one [a pull-off,
  downward], so the loop takes the new length at once, the string keeps
  its sound and its filters their state, and a small excitation from the
  finger joins it, softer and wider than a pluck; a pull-off plucks a
  little as the finger lets go. )
:: HAMMER-AMP 0.3 ;
:: PULL-AMP 0.5 ;
dsp: string-note-on | ctx:Ctx state:StringState params:StringParams -- |
  ctx.legato 0.5 f> | leg |
  ctx.pitch state.p0 f> | up |
  ctx.hz -> state.hz  ctx.hz -> state.stopped-hz
  ctx.pitch -> state.p0
  params.fretless -> state.board
  params.motion 1.5 f> leg state.board 0.5 f> and or mask>f -> state.slid
  state.board 0.5 f> [ 0.0 -> state.sl-env ] [ ] ifte
  ( One gesture per touch. Keep this stream independent of the duration
    of the preceding note and of slide and collision noise. )
  state.gesture& ctx.chan 29.0 f+ rand-seed-once
  params.humanize | amount |
  state.gesture& rand-b amount f* | reach |
  state.gesture& rand-b amount f* | force |
  state.gesture& rand-b | aim |
  state.gesture& rand-b | pressure |
  ( Open strings have no stopping finger. Give each held note its own
    speed, phase and depth, independent of the expression vibrato. )
  4.65 aim 0.65 f* f+ -> state.trem-rate
  state.gesture& rand-u 6.28318530718 f* -> state.trem-phase
  params ctx.hz params.hand st-fret 1.01 f>
    1.35 pressure 0.35 f* f+ 0.0 select -> state.trem-depth
  0.0 -> state.trem-target
  leg state.bend 0.0 select -> state.bend
  ( The pick catches briefly before clearing the string. Use the same
    gesture as the pluck. A legato change has no new pick contact. )
  params.body-base 0.0 f= params.body 2.5 f< and | electric |
  electric leg not and amount 0.0 select -> state.edge
  ( Fade in over 220..380 Hz. Open strings have no stopping finger. )
  electric state.trem-depth 0.0 f> and
    ctx.hz 220.0 f- 0.00625 f* 0.0 1.0 fclamp 0.0 select -> state.treble
  state.treble state.edge f* | treble |
  1650.0 pressure 480.0 f* f+ params.sr svf-g -> state.edge-g
  87.0 1.0 treble 1.1 f* f+ f/ aim 31.0 f* f+ params.inv-sr f* -> state.edge-rate
  electric amount 0.0 select -> state.wrist
  1.0 -> state.wrist-rate
  state.gesture& rand-u dup f* amount f* | friction |
  friction leg 1.25 0.6 select f* -> state.rub
  friction 0.85 f* -> state.lift
  0.0 -> state.q
  ctx.vel -> state.vel
  leg state.age 0.0 select -> state.age
  0.0 -> state.et
  1.0 -> state.gate
  ( SLAP plays the instrument's upper strings popped, a finger under the
    string, and the lower ones with the thumb: HAND decides which string
    a note is on, so it decides this too )
  ( SLAP AT zero preserves the manual SLAP + BUZZ response. Latch
    automatic articulation per attack. Legato uses the fretting hand. )
  params.slap-at 0.5 f+ floor | threshold |
  threshold 0.0 f> state.board 0.5 f< and | split |
  split ctx.vel 127.0 f* 0.5 f+ floor threshold f>= and leg not and | accent |
  split not params.buzz 0.0 f> and state.board 0.5 f< and | manual-frets |
  manual-frets params.slap 0.0 f> and accent or | slapping |
  split mask>f -> state.split
  accent mask>f -> state.accent
  0.0 -> state.s1  0.0 -> state.s2
  0.0 -> state.k1  0.0 -> state.k2
  0.0 -> state.contact
  state.scrape& ctx.chan 19.0 f+ rand-seed-once
  state.scrape& rand-b | drift |
  -375.0 params.inv-sr f* exp -> state.decay-hit
  slapping  params ctx.hz 20.0 4000.0 fclamp params.hand st-string params.n-str 0.5 f* f>=  and | pop |
  pop 1.0 accent 0.285 params.shape select select -> state.shp
  ( A loose fretting hand absorbs the wave on every trip. Keep the
    attack and vary the pressure independently from pick velocity. )
  params.dead-vel 0.5 f+ floor | limit |
  limit 0.0 f> ctx.vel 127.0 f* 0.5 f+ floor limit f<= and leg not and | dead |
  dead [
    43.0 pressure amount f* 18.0 f* f+ -> state.choke
    ( The pitched wave is the attack. Suppress the added pick scrape,
      winding noise and finger lift on this already stopped string. )
    0.0 -> state.edge
    0.0 -> state.rub
    0.0 -> state.lift
  ] [ 0.0 -> state.choke ] ifte
  ( The fretting hand rolls off the chord. Each finger takes a different
    time to settle on the string, then absorbs energy at its own rate.
    Keep the gate immediate for feedback and note expression. )
  params.body-base 4.0 f< dead not and amount 0.0 select | loosen |
  0.0 -> state.stop-at
  0.012 aim 0.011 f* f+ loosen f* params.sr f* -> state.lift-lag
  1.0 pressure 0.36 f* loosen f* f+ -> state.lift-loss
  ( A stopped string pulls slightly sharp under finger pressure. Keep
    this separate from fret selection, slides and bridge motion. )
  params.body-base 4.0 f< state.trem-depth 0.0 f> and dead not and
    pressure 0.026 f* 0.009 f+ amount f* 0.0 select -> state.fret-offset
  leg state.planes params.planes select -> state.planes
  state params string-tune
  ( A fresh stroke sets the pick angle. Hammer-ons keep both waves.
    The second polarization has a slightly longer round trip. )
  leg not [
    params.planes 0.0 f> [
      0.0 -> state.roll  0.0 -> state.side-lp
      0.0 AP-N [ | i | 0.0 state.side-x& i f!i  0.0 state.side-y& i f!i  i 1.0 f+ ] times drop
      0.00078 state.si 0.00016 f* f- 0.00018 fmax -> state.delta
      0.00029 params.planes f* -> state.cross
      0.48 reach 0.19 f* f+ params.planes f* fneg -> state.angle
    ] [ ] ifte
  ] [ ] ifte
  ( Start the excitation at the pick's arrival. The bridge and the rest
    of the instrument keep running. A hammer-on bypasses the pick.
    Map pitch-sorted C E G A back to the physical order G C E A. )
  params.strum 0.0 f= not leg not and [
    state.si | si |
    params.body 3.5 f> si 2.5 f< and
      si 1.5 f< si 1.0 f+ 0.0 select si select | rank |
    params.n-str 1.0 f- | span |
    params.strum 0.0 f< span rank f- rank select | order |
    ( Accelerate across the chord. Keep both ends fixed and the
      jitter smaller than the shortest interval between neighbours. )
    order span order f- f* span f/ | arc |
    order arc 0.31 reach 0.11 f* f+ amount f* f* f+
      params.strum fabs f* 0.001 f* params.sr f* 0.5 f+ floor fneg -> state.et
  ] [ ] ifte
  leg state.board 0.5 f> and state.dl state.dl-tgt select -> state.dl
  leg state.clear-n state.dl-tgt 2.0 f+ select -> state.clear-n
  leg state.lp1 0.0 select -> state.lp1
  state.apx& | xs |  state.apy& | ys |
  0.0 AP-N [ | i |  leg xs i f@i 0.0 select xs i f!i  leg ys i f@i 0.0 select ys i f!i  i 1.0 f+ ] times drop
  leg state.tens 0.0 select -> state.tens
  leg state.xn 0.0 select -> state.xn
  leg state.xb 0.0 select -> state.xb
  0.0 4 [ | i | 0.0 state.travel& i f!i i 1.0 f+ ] times drop
  leg state.yc 0.0 select -> state.yc
  ( a thumb is heavy: a soft slap is slower, but not by as much as a soft pluck )
  slapping pop not and | thumb |
  accent params.slap 0.15 fmax params.slap select | weight |
  thumb  weight THUMB-K f* 1.0 f+  ctx.vel 0.05 1.0 fclamp log2 -0.7 f* exp2 f*  1.0 select -> state.tg
  ctx.vel THUMB-REACH-V f* THUMB-REACH f+ state.ch f* -> state.el
  0.0 -> state.e1  0.0 -> state.e2
  leg state.vib-t 0.0 select -> state.vib-t
  leg state.vib 0.0 select -> state.vib
  ctx.vel 0.0001 1.0 fclamp log2 1.3 f* exp2 | a |
  leg  a  up HAMMER-AMP PULL-AMP select f*  dead a 1.32 f* a select  select  1.0 force 0.085 f* f+ f* -> state.amp
  ( A shallow pick can barely catch a string. Couple contact width,
    force and the edge scrape instead of dropping a programmed note. )
  params.stroke fabs params.strum fabs 1.0 fmin fmax | sweep |
  params.body-base 4.0 f< leg not and dead not and sweep amount f* 0.0 select | rake |
  aim -0.62 fmin -0.62 f- 2.0 f* rake f* | skim |
  state.amp 1.0 skim f+ force 0.18 f* rake f* f+ 0.09 fmax f* -> state.amp
  ( width: soft at low velocity, sharp at high; a fingertip twice as soft )
  ( A broad thumb stroke and a short popped release. Vary contact
    width and position together once per stroke. )
  pop accent 0.16 POP-SOFT select accent 4.6 drift 0.38 f* f+ params.soft select select | ms |
  ms 1.0 pressure rake f* params.flex f* 0.54 f* f+ f* 1.0 force 0.19 f* f- f* 0.001 f* params.sr f*  params.ref-hz ctx.hz 20.0 4000.0 fclamp f/ fsqrt f*
    1.4 ctx.vel 0.8 f* f-  f*  leg 2.0 1.0 select f*  1.0 fmax | wid |
  ( Upstrokes clear sooner and nearer the bridge. A hammer has no pick. )
  leg 0.0 params.stroke select | stroke |
  leg state.return-lp 0.0 select -> state.return-lp
  1.0 treble 0.65 f* f+ 1.0 stroke 0.25 f* f- f* wid f/ 1.0 fmin -> state.inv-w
  ( A flexible pick spreads the release. Two cascaded relaxations act
    on the excitation only, so the ringing string retains its brightness.
    A harder stroke clears the edge faster. )
  params.flex 0.0 f> [
    19000.0 1.0 params.flex 15.0 f* f+ f/ 0.45 ctx.vel 0.8 f* f+ f*
      1.0 force 0.18 f* f+ f* | cutoff |
    params.sr cutoff svf-dc-coeff
  ] [ 1.0 ] ifte -> state.flex-a
  0.0 -> state.pick1  0.0 -> state.pick2
  2.0 params.soft f/ fsqrt 0.5 4.0 fclamp -> state.pu-g
  ctx.hz 20.0 4000.0 fclamp | hz |
  accent pop 0.095 0.218 select drift 0.023 f* f+ params.pos select reach 0.018 treble 0.045 f* f+ f* f+ stroke 0.022 f* f+ 0.001 fmax params hz params.hand st-fret f* 0.5 fmin  params.sr hz f/ f* -> state.pd
  ( Reinforce the first mode with one broad displacement opposite the
    pick. Align its centre half a period after the pick centre. The
    waveguide alone carries the decay. Leave dead strokes alone. )
  0.0 -> state.fund-end
  params.fund 0.0 f> dead not and leg not and [
    hz params.inv-sr f* | rate |
    state.pd 1.0 state.inv-w f/ f+ 0.5 f* | start |
    start 1.0 rate f/ f+ -> state.fund-end
    rate -> state.fund-rate
    params.fund state.pd rate f* 0.32 fmin f* 3.6 f* state.amp f* -> state.fund-g
  ] [ ] ifte
  ( a pluck with frets in reach [a pop] is as far as a finger can pull,
    counted in gaps, never more than the free pluck )
  accent manual-frets or
    ctx.vel dup f* POP-REACH-V f* POP-REACH f+ state.ch f*  state.pd state.amp f* 0.000001 fmax f/  1.0 fmin
    1.0
  select -> state.pg
  dead 0.0 leg 0.3 1.0 select select -> state.nz-env
  -1.0  0.002 wid params.inv-sr f* f+  params.sr f*  f/ exp -> state.nz-k
  state.rng& ctx.chan 3.0 f+ rand-seed-once
  state.sl-rng& ctx.chan 11.0 f+ rand-seed-once
;

dsp: string-note-off | ctx state:StringState params -- |
  state.lift state.rub fmax -> state.rub
  ( A short note may finish before the pick reaches it. )
  state.et 0.0 f< [ 0.0 -> state.amp  0.0 -> state.fund-end ] [ ] ifte
  state.age state.lift-lag f+ -> state.stop-at
  0.0 -> state.gate
;

( Per-note expression [docs/22]: the note's pitch curve moves the string.
  As a BEND the pitch follows the curve.  As a SLIDE it moves fret by
  fret: the offset from the note's start rounds to semitones, each step
  glides in about 10 ms [the loop's delay glide], and each fret crossed
  ticks the slide noise.  AUTO is a bend until the curve goes further
  than a bend can, more than BEND-MAX up or any way below where the note
  started, and a slide from then on. )
:: BEND-MAX 3.5 ;
dsp: string-note-expr | ctx:Ctx state:StringState params:StringParams -- |
  ctx.pitch state.p0 f- | d |
  d BEND-MAX f>  d -0.25 f<  or mask>f  state.slid fmax | auto |
  params.motion 0.5 f<  auto  params.motion 1.5 f> mask>f  select | sl |
  state.board 0.5 f> params.motion 0.5 f< and 1.0 sl select -> state.slid
  d 0.5 f+ floor | q |
  sl 0.5 f> state.board 0.5 f< and  q d select | e |
  ( fret ticks: a step in q while sliding )
  q state.q f- fabs 1.0 fmin  sl f* 1.0 state.board f- f* 0.6 f*  state.sl-env f+ 1.5 fmin -> state.sl-env
  q -> state.q
  state.p0 e f+ 69.0 f- 0.08333333333333333 f* exp2 440.0 f* -> state.hz
  ctx.slide 0.0 1.0 fclamp -> state.vib-t
  state params string-tune
;

dsp: string-control | ctx state:StringState params:StringParams -- |
  state params string-tune
  ( A small rate drift on the player's vibrato, independent of depth. )
  state.wrist 0.0 f> [
    state.et params.inv-sr f* 7.8 f* state.trem-phase f+ sin
      0.105 f* state.trem-rate 4.65 f- 0.09 f* f+ state.wrist f* 1.0 f+ -> state.wrist-rate
  ] [ ] ifte
  ( Start after 90 ms and ease in over a quarter second. A slow sway
    varies both rate and depth. The base motion stays within 1.7 cents. )
  params.humanize 0.0 f> state.trem-depth 0.0 f> and state.gate 0.5 f> and [
    state.et params.inv-sr f* | t |
    t 0.09 f- 4.0 f* 0.0 1.0 fclamp | ramp |
    t 5.13 f* state.trem-phase f+ sin | sway |
    t state.trem-rate f* 6.28318530718 f* state.trem-phase f+ sway 0.53 f* f+ sin | wave |
    wave 0.8 sway 0.2 f* f+ f* ramp f* state.trem-depth f* params.humanize f* | fine |
    ( A stopped treble note settles under the finger, then the wrist
      rolls the string sharp and releases it. Back off under expression. )
    state.treble 0.0 f> state.wrist 0.0 f> and [
      state.treble state.wrist params.humanize fmin f* | hand |
      t 0.095 f- 4.5 f* 0.0 1.0 fclamp | hold |
      wave 1.0 f+ 0.5 f* sway 0.18 f* 0.82 f+ f* hold f*
        state.trem-depth f* 42.0 f* | lift |
      t -22.0 f* exp 21.0 f* lift f+ hand f* 22.0 fmin
        1.0 state.vib 6.0 f* f- 0.0 fmax f* fine f+
    ] [ fine ] ifte
  ] [ 0.0 ] ifte -> state.trem-target
;

( buf len pos -- y : 4-tap Lagrange read at fractional ring index pos. )
dsp: st-read | buf len pos -- y |
  pos floor | i |  pos i f- | d |
  1.0 len f/ | il |
  buf  i 1.0 f- dup il f* floor len f* f-  f@i | xm |
  buf  i dup il f* floor len f* f-  f@i | x0 |
  buf  i 1.0 f+ dup il f* floor len f* f-  f@i | x1 |
  buf  i 2.0 f+ dup il f* floor len f* f-  f@i | x2 |
  d 1.0 f- | dm1 |  d 2.0 f- | dm2 |  d 1.0 f+ | dp1 |
  d dm1 f* dm2 f* -0.16666666666666666 f* xm f*
  dp1 dm1 f* dm2 f* 0.5 f* x0 f*  f+
  dp1 d f* dm2 f* -0.5 f* x1 f*  f+
  dp1 d f* dm1 f* 0.16666666666666666 f* x2 f*  f+
;

( state params -- n : the slide's noise, into the string: the finger
  rasping over the windings while the pitch moves, and a tick at each
  fret crossed. HUMANIZE adds brief touches even without a slide. )
dsp: st-slide-noise | state:StringState params:StringParams -- n |
  state.dl-tgt state.dl f- fabs state.dl f/ 3000.0 f* 1.0 fmin | speed |
  state.sl-env params.sl-dec f* -> state.sl-env
  state.sl-env speed f+  state.slid f*  params.slide f* state.rub f+  state.amp f* | a |
  state.rub params.sl-dec f* -> state.rub
  state.sl-rng& rand-b | w |
  state.sl-hp  w state.sl-hp f- params.sl-hpa f* f+ | hl |
  hl -> state.sl-hp
  w hl f- | hp |
  state.sl-lp  hp state.sl-lp f- params.sl-lpa f* f+ | lp |
  lp -> state.sl-lp
  lp a f* 0.01 f*
;

( Smoothed step 0 -> 1 over the width, and a raised-cosine pulse, at
  sample x of the excitation [x < 0: not started]. )
dsp: st-step | x iw -- s |  x iw f* 0.0 1.0 fclamp cospi -0.5 f* 0.5 f+ ;
dsp: st-pulse | x iw -- s |  x iw f* 0.0 1.0 fclamp 2.0 f* cospi -0.5 f* 0.5 f+ ;

dsp: string-excite | state:StringState params:StringParams -- e |
  state.et | t |  t state.pd f- | td |  state.inv-w | iw |
  t iw st-step  td iw st-step f- | pl |
  ( a thumb [SLAP]: a heavy pulse that stops dead when it has carried the
    string to the fret; the stop is the click.  The echo stops the same. )
  state.pu-g state.tg f* | tg |
  t iw st-pulse tg f*  state.el state.e1 f- 0.0 fmax THUMB-STOP f*  fmin | ta |
  td iw st-pulse tg f*  state.el state.e2 f- 0.0 fmax THUMB-STOP f*  fmin | tb |
  state.e1 ta f+ -> state.e1  state.e2 tb f+ -> state.e2
  state.tg 1.0 f>  ta tb f-  t iw st-pulse td iw st-pulse f- state.pu-g f*  select | pu |
  pl state.pg f* pu f- state.shp f* pu f+  state.amp f*
  state.rng& rand-b state.nz-env f* params.noise state.accent 0.055 f* f+ f* state.amp f*  f+
  | pick |
  t state.fund-end f< [
    pick state.fund-end t f- state.fund-rate st-pulse state.fund-g f* f-
  ] [ pick ] ifte | raw |
  state.nz-env state.nz-k f* -> state.nz-env
  state.flex-a 1.0 f< [
    state.pick1 raw state.pick1 f- state.flex-a f* f+ | p1 |
    state.pick2 p1 state.pick2 f- state.flex-a f* f+ | p2 |
    p1 -> state.pick1  p2 -> state.pick2  p2
  ] [ raw ] ifte
;

( The popped string approaches the frets from the far side. Each
  contact exchanges velocity between the outgoing and returning wave.
  Cap the exchange at the closing speed to keep it passive. )
dsp: st-fret-hit | state:StringState buf len limit wave peak i scale gap -- out hit |
  state.cd scale f* floor | lag |
  state.w lag f- dup 0.0 f< len 0.0 select f+ | at |
  ( Ignore the old contents while the ring refills. Only exchange
    waves at distinct taps inside the current delay. )
  lag limit f< state.age lag f>= and | valid |
  valid buf at f@i 0.0 select | incoming |
  incoming wave f- | closing |
  state.travel& i f@i state.cl f* closing f+ | travel |
  travel state.ch 0.94 f* gap f* f- 0.0 fmax | over |
  valid over 0.49 f* closing 0.69 f* 0.0 fmax fmin 0.0 select | hit |
  valid [ incoming hit f- buf at f!i ] [ ] ifte
  travel hit f- state.travel& i f!i
  wave hit f+ peak hit fmax
;

dsp: st-disperse | lp c xs ys -- wave |
  lp 0.0 AP-N [ | x i |
    xs i f@i | x1 |  ys i f@i | y1 |
    c x f* x1 f+ c y1 f* f- | y |
    x xs i f!i  y ys i f!i
    y i 1.0 f+
  ] times drop
;

dsp: st-loop | io ctx:Ctx state:StringState params:StringParams -- |
  state.buf& p@64 | buf |  state.buf-len 4.0 f- | len |
  ( Zero selects the single-plane renderer. Retire the lateral wave
    until the next fresh pluck so it cannot return with stale audio. )
  params.planes 0.0 f= [ 0.0 -> state.planes ] [ ] ifte
  state.age | t |
  t state.clear-n f>= | live |
  ( loop delay: glide toward the target, shortened by tension )
  state.dl  state.dl-tgt state.dl f- 0.002 f* f+ | dl |
  dl -> state.dl
  ( finger vibrato: the finger pushes the string sharp and lets it back,
    never below the note; a smoothstep of a triangle, near a sine )
  state.vib  state.vib-t state.vib f- params.vib-a f* f+ | vd |
  vd -> state.vib
  state.vib-ph params.vib-inc state.wrist-rate f* f+ ffrac | vph |
  vph -> state.vib-ph
  1.0  vph 2.0 f* 1.0 f- fabs f- | tri |
  tri tri f*  3.0 2.0 tri f* f-  f* | vw |
  1.0  vd params.vib-depth f* vw f* 0.057762265046662105 f*  f- | vm |
  ( Smooth control steps before moving the fractional delay. )
  state.bend state.trem-target state.bend f- params.tens-a f* f+ -> state.bend
  dl vm f* 1.0 state.bend 0.00057762265 f* f- f*  1.0 state.tens state.tens f* state.th-k f* 0.1 fmin f-  f* | d |
  state.w | w |
  buf len  w d f- len f+  st-read | r |
  live r 0.0 select | rr |
  ( loss )
  state.la | a |
  state.gate 0.5 f> | held |
  held t state.stop-at f< or | ringing |
  ringing state.g-hi state.g-rel select | gh |
  ringing state.g-dif 0.0 select | gd |
  1.0 a f- rr f*  a state.lp1 f* f+ | s |
  s -> state.lp1
  rr gh f*  s gd f* f+ | lp |
  ( Model a nearby speaker as a local return into the held string.
    Reject DC, bound the force and ease it in after the pick transient. )
  held state.return-g 0.0 f> and [
    state.return-lp lp state.return-lp f- params.tens-a f* f+ | dc |
    dc -> state.return-lp
    lp dc f- | v |
    v 1.0 v fabs 12.0 f* f+ f/ state.return-g f*
      state.age params.inv-sr f* 3.0 f* 1.0 fmin f* lp f+
  ] [ lp ] ifte | lp |
  ( dispersion )
  state.apc | c |  state.apx& | xs |  state.apy& | ys |
  lp c xs ys st-disperse | y |
  state.et 0.0 f< [ 0.0 ] [
    state params string-excite  state params st-slide-noise f+
  ] ifte | e |
  d -> state.loop-d  e -> state.drive
  ( the bridge: the string pushes on it with the wave arriving there, and
    moves with it [string_body.fy] )
  ctx.shared& p@64 | body:FwBody |
  body.vb | vb |
  body.f  y 2.0 f* vb f+ state.z f* f-  -> body.f
  y e f+ vb f+ | nw0 |
  state.accent 0.5 f> | accent |
  accent state.shp 0.5 f> and [
    ( Every second fret toward the nut, distance scaled by 2^[2/12].
      Below nine samples the rounded delays can coincide. )
    state.cd 9.0 f>= d 4.0 f- len fmin 0.0 select | limit |
    state buf len limit nw0 0.0 0.0 1.0 1.0 st-fret-hit | w1 h1 |
    state buf len limit w1 h1 1.0 1.122462 0.93 st-fret-hit | w2 h2 |
    state buf len limit w2 h2 2.0 1.259921 0.95 st-fret-hit | w3 h3 |
    state buf len limit w3 h3 3.0 1.414214 0.9 st-fret-hit
  ] [
    ( Manual frets and thumb strokes: the string's displacement over the last fret is the
      sum of its velocity there, this sample's write less the wave that
      passed cd samples back.  It cannot pass the fret: what would carry it
      past is taken out of the wave leaving the fret one way and given to
      the wave leaving the other, a reflection, the string rattling.  The
      two waves trade the same amount, so the knock can only lose energy,
      and FRET-HARD sets how much.  A
      thumb or a finger pushes the string toward the frets; a pluck [SHAPE
      past half] lets it go from the far side, so it meets them half a
      period on. )
    state.cd floor  d 4.0 f- floor  fmin 1.0 fmax | cdi |
    w cdi f-  dup 0.0 f< len 0.0 select f+ | ci |
    buf ci f@i | rc |
    state.shp 0.5 f> -1.0 1.0 select | side |
    state.yc state.cl f*  nw0 rc f- side f*  f+ | yf |
    accent state.split 0.5 f< params.buzz 0.0 f> and or state.board 0.5 f< and | frets |
    frets  state.ch yf f- 0.0 fmin accent 0.64 FRET-HARD select f*  0.0 select  side f* | x |
    rc x f- buf ci f!i
    yf x side f* f+ -> state.yc
    nw0 x f+ x fabs
  ] ifte | nw peak |
  accent [ state.contact state.decay-hit f* peak fmax -> state.contact ] [ ] ifte
  nw buf w f!i
  nw -> state.nw
  w -> state.wc
  w 1.0 f+ dup len f>= 0.0 rot select -> state.w
  ( a thumb's pulse is fast, not far: it counts for no more than a hard pluck )
  state.tens  nw fabs 1.5 fmin state.tens f- params.tens-a f* f+ -> state.tens
  ( old note fading out while the ring refills )
  r  1.0 t 0.015625 f* f- 0.0 fmax f*  live 0.0 rot select -> state.fade
  t 1.0 f+ -> state.age
  state.et 1.0 f+ -> state.et
;

( buf len w nw d -- y : the string seen d samples back along the ring
  from this sample's write: the pickup comb, a linear tap. )
dsp: st-tap | buf len w nw d -- y |
  w d f- len f+ | pp |
  pp floor | pi |  pp pi f- | pf |
  buf  pi dup len f>= len 0.0 select f-  f@i | p0 |
  buf  pi 1.0 f+ dup len f>= len 0.0 select f-  f@i | p1 |
  nw  p1 p0 f- pf f* p0 f+  f-
;

( Project the second wave at the same pickup positions. Suppress stale
  taps on a reused voice until the new string has reached the coil. )
dsp: gt-side-tap | state:StringState d -- y |
  state.side-buf& p@64 state.side-len 4.0 f- state.wc state.side-nw d st-tap | tap |
  state.age d 1.0 f+ f> tap state.side-nw select
;

( The second polarization shares the gesture, pitch expression and
  tension. It radiates less at the bridge and keeps its upper partials
  longer. Exchange a fraction of the velocity difference at the support,
  a passive two-way coupling. The main plane still drives the body. )
dsp: gt-cross | io ctx state:StringState params:StringParams |
  state.planes 0.0 f> [
    state.side-buf& p@64 | buf |  state.side-len 4.0 f- | len |
    state.wc | w |
    state.loop-d 1.0 state.delta f+ f* | delay |
    buf len w delay f- len f+ st-read | r |
    state.age 1.0 f- delay 2.0 f+ f>= r 0.0 select | x |
    state.la | a |
    1.0 a f- x f* a state.side-lp f* f+ | lp |
    lp -> state.side-lp
    state.g-hi state.g-dif 0.32 f* f+ 0.99999 fmin | high |
    ( Recover 32% of the shelf loss at high frequencies. Keep a little
      damping at the bottom, and bound the combined gain below unity. )
    state.g-dif 0.64 f* 0.99999 high f- fmin | diff |
    state.gate 0.5 f> state.age 1.0 f- state.stop-at f< or x high f* lp diff f* f+ x state.g-rel f* select
      state.apc state.side-x& state.side-y& st-disperse | back |
    ( As the pick slips, its contact rolls across the string. The
      lateral force follows the normal force with a short lag. )
    state.roll state.drive state.roll f- params.sl-hpa f* f+ | roll |
    roll -> state.roll
    back roll state.angle f* f+ | side |
    side state.nw f- state.cross f* | exchange |
    state.nw exchange f+ state.normal-loss f* | main |
    main -> state.nw  main state.buf& p@64 w f!i
    side exchange f- | out |
    out -> state.side-nw  out buf w f!i
    state state.pn1 gt-side-tap state state.pn2 gt-side-tap f+ params.wn f*
    state state.pb1 gt-side-tap state state.pb2 gt-side-tap f+ params.wb f* f+ 0.5 f* | side |
    side -> state.side-pickup
  ] [ ] ifte
;

( x y k -- y' : a pickup's magnetic pull.  The string swinging toward the
  magnet sees more flux than swinging away, so the coil's output is the
  string's velocity times 1 / [1 - k x]^2, x its displacement there:
  even harmonics that grow with the swing [Horton and Moore 2009]. )
dsp: st-magnet | x y k -- o |
  1.0  x k f* -0.5 0.5 fclamp  f- | g |
  y g g f* f/
;

( Band output of the TPT filter in 04-filters/tpt_svf.fy. )
dsp: st-band | s1p s2p x g damp2 -- bp |
  s1p f@64 | a |  s2p f@64 | b |
  x damp2 g f+ a f* f- b f- 1.0 damp2 g f* f+ g g f* f+ f/ | high |
  g high f* a f+ | mid |
  g mid f* b f+ | low |
  g high f* mid f+ s1p f!64
  g mid f* low f+ s2p f!64
  mid
;

( Accented pickup only. Reduce the upper-mid ring of the single fret
  and emphasize the third partial, nearer the fourth on the low E.
  The short push and rebound are separate from the pitched sustain. )
dsp: st-accent | state:StringState params:StringParams pickup -- heard |
  state.shp 0.5 f> | pop |
  state.s1& state.s2& pickup state.scoop 1.18 st-band | bp |
  state.k1& state.k2& pickup state.knock 0.26 st-band | mid |
  pickup pop 0.15 1.08 select bp f* f- pop 0.85 0.58 select f*
    mid pop -0.035 0.57 select f* f+ | tone |
  1.0 state.contact 0.45 f* 0.22 fmin f- | damping |
  state.et 1.0 f- params.inv-sr f* | seconds |
  seconds 68.0 st-pulse | push |
  seconds 0.009574468085 f- 47.0 st-pulse | pull |
  state.scrape& rand-b push 0.19 f* state.contact 1.12 f* f+ f* | noise |
  push pull 0.43 f* f- state.amp f* | impact |
  ( The finger releases the string over the first four milliseconds. )
  pop [ seconds 250.0 st-step ] [ 1.0 ] ifte | touch |
  tone damping f* touch f* noise pop 0.49 0.46 select f* f+
    impact pop 0.285 0.5 select f* f+
;

( A few milliseconds of edge friction heard at the pickup, outside
  the string loop. Ease in the string as the pick lets go. )
dsp: st-edge | state:StringState params:StringParams pickup -- y |
  state.et 1.0 f- state.edge-rate f* | u |
  u 1.0 f< u 0.0 f>= and [
    state.k1& state.k2& state.scrape& rand-b state.edge-g 0.48 st-band | rasp |
    u 1.0 st-pulse state.edge f* state.amp f* params.noise f* | touch |
    pickup 1.0 1.0 u 1.1 st-step f- state.edge f* f- f*
      rasp touch f* 2.4 state.treble 10.0 f* f+ f* f+
  ] [ pickup ] ifte
;

( io ctx state params -- : the pickups.  Each coil sees the string at its
  taps; the selector mixes them as the wiring would; the result joins the
  other strings' on the body's pickup line, ahead of the shared wiring. )
dsp: st-pickup | io ctx:Ctx state:StringState params:StringParams -- |
  ctx.shared& p@64 | body:FwBody |
  state.buf& p@64 | buf |  state.buf-len 4.0 f- | len |
  state.wc | w |  state.nw | nw |
  buf len w nw state.pn1 st-tap  buf len w nw state.pn2 st-tap  f+ 0.5 f* | yn |
  buf len w nw state.pb1 st-tap  buf len w nw state.pb2 st-tap  f+ 0.5 f* | yb |
  params.height 0.0 f>
    [ state.xn params.ht-a f* yn f+ | xn |  xn -> state.xn
      state.xb params.ht-a f* yb f+ | xb |  xb -> state.xb
      xn yn params.ht-k st-magnet  xb yb params.ht-k st-magnet ]
    [ yn yb ]
  ifte | yn yb |
  yn params.wn f* yb params.wb f* f+ | pickup |
  state.planes 0.0 f> [
    pickup state.side-pickup 0.48 f* f+ 1.0 state.angle 0.24 f* f+ f/
  ] [ pickup ] ifte | pickup |
  state.accent 0.5 f> [ state params pickup st-accent ] [
    state.edge 0.0 f> [ state params pickup st-edge ] [ pickup ] ifte
  ] ifte | heard |
  body.pu heard state.fade f+ f+ -> body.pu
  1.0 body.mute& state.si f!i
;

( io ctx state params -- : one voice sample.  It is heard through the
  body word: its pickup signal and bridge force go there. )
dsp: k-string-voice | io ctx state params |
  io ctx state params call: st-loop
  io ctx state params call: st-pickup
;
