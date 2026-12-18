( cream.fy - Mog Passenger: a Prodigy / Messenger style mono voice.

  Two VCOs and a third that is either a locked SUB or a free OSC, a mixer
  the player drives hot into a transistor ladder, filter and loudness
  contours, glide.  Oscillators, mixer and ladder run at 4x; dec4 brings
  the result down; envelopes, glide, drift and coefficients run once per
  sample.

    OSC 1 ------------------------------.
    OSC 2 [hard sync to OSC 1] ----------+-> mix + noise -> DRIVE
    OSC 3: SUB [square, 1 or 2 octaves   |     -> moog-step x4 -> dec4
           under OSC 1, phase-locked]    |     -> VCA -> DC block -> out
        or OSC [range, wave, detune] ----'

  Ladder level: DRIVE sets how hard the mix feeds the ladder [an eighth
  of the mix per unit drive-g, so the default sits at the transistors'
  knee]; lad-out undoes that gain, so DRIVE trades clean for fat without
  changing the level.  Fed hot, the pairs squash the resonance loop and
  EMPHASIS stops doing anything.  The input also gets 1 + k/2 of bass
  compensation: a bare ladder loses 9 dB of fundamental at half emphasis,
  this one about 3, so resonant basses stay deep.  Applied at the input,
  not the output, it leaves the self-oscillation level alone - the loop's
  tanh sets that - and pushes the pairs a little harder as EMPHASIS rises.

  After the ladder, MODE picks a response by pole mixing its taps, as on
  the Messenger: LP24, LP12, BP12, HP24 [moog-mix].  BASS COMP is the
  Messenger's switch of the same name: off, the ladder thins as EMPHASIS
  rises, like a Minimoog or Prodigy.

  The LFO [TRI SQR SAW S&H, 0.1-20 Hz] bends the pitch by up to an octave
  and the cutoff by up to four; both originals have one.  The contours
  are RC [env_rc.fy]: a retrigger attacks from the current level.

  AGE [0..1] is the analog layer: each oscillator wanders on its own slow
  drift [~6 cents RMS at 1], the cutoff wanders, and OSC 2/3 sit a few
  cents off their dials.  SYNC reset has no BLEP; at 4x the edge's
  aliases mostly land above the band dec4 removes.

  Legato: a note that arrives while one is held [ctx.legato] glides
  without restarting the contours, the way a single-trigger mono plays.

  Backported from Profit-5, on AGE: each saw bows toward the capacitor
  ramp [vco.fy], the mix passes a 10 Hz coupling cap before the ladder,
  the filter contour bleeds into the audio [the Minimoog's thump], the
  ladder's loop saturates lopsided [moog-step-biased], and a -86 dB noise floor sits under it.  FEEDBACK is
  the Model D trick: the VCA output patched back into the mixer; past
  ~0.8 the loop has gain in the band and the voice growls. )

include "../00-primitives/ctx.fy"
include "../00-primitives/math.fy"
include "../00-primitives/oversample.fy"
include "../01-oscillators/primitives/phase.fy"
include "../01-oscillators/primitives/blep.fy"
include "../01-oscillators/primitives/shapes.fy"
include "../01-oscillators/primitives/vco.fy"
include "../03-envelopes/primitives/env_rc.fy"
include "../04-filters/moog_ladder.fy"
include "../08-analog/analog.fy"

ustruct: CreamState
  f64 ph1  f64 ph2  f64 ph3
  f64 out1 f64 out2 f64 out3
  f64 sub-count    ( OSC 1 cycles counted for the SUB, 0 .. 1/sub-oct - 1 )
  f64 vel
  f64 oct          ( current pitch, log2 Hz - glides toward target-oct )
  f64 target-oct
  f64 noise-rng
  f64 lfo-ph
  f64 lfo-sh       ( S&H value, redrawn on each LFO wrap )
  f64 dc-x  f64 dc-y
  EnvRc f-env
  EnvRc a-env
  MoogLadder lad
  Dec4 dec
  Drift dr1  Drift dr2  Drift dr3  Drift drc
  f64 dro-x  f64 dro-y   ( the mix's coupling cap, at 4x )
  MoogLadder side-lad  Dec4 side-dec
  f64 side-lp1  f64 side-lp2
  f64 y-prev             ( VCA output, for FEEDBACK )
;

ustruct: CreamParams
  ( oscillators )
  f64 range1  f64 range2  f64 range3      ( octave multiplier 0.25 .. 4 - switches )
  f64 wave1   f64 wave2   f64 wave3       ( 0 tri 1 saw 2 square 3 wide 4 narrow )
  f64 detune2 f64 detune3                 ( semitones, -7 .. 7 )
  f64 sync2                               ( OSC 2 hard sync to OSC 1 - switch 0/1 )
  f64 env-osc2                            ( filter contour -> OSC 2 pitch, semitones: the sync sweep )
  f64 osc3-mode                           ( 0 SUB 1 OSC - switch )
  f64 sub-oct                             ( SUB frequency: 0.5 or 0.25 of OSC 1 )
  ( mixer )
  f64 lvl1 f64 lvl2 f64 lvl3 f64 noise
  f64 drive                               ( 0..1: into the ladder, 0.5x .. 8x )
  ( filter )
  f64 cutoff                              ( Hz )
  f64 emphasis                            ( 0..1.1; 1 sustains a sine )
  f64 contour                             ( filter EG, octaves )
  f64 kbd                                 ( keyboard tracking 0..1 )
  f64 flt-mode                            ( 0 LP24 1 LP12 2 BP12 3 HP24 - switch )
  f64 bass-comp                           ( 0 off 1 on - switch )
  f64 f-atk f64 f-dec f64 f-sus f64 f-rel
  ( loudness )
  f64 a-atk f64 a-dec f64 a-sus f64 a-rel
  f64 glide                               ( seconds to cover most of an interval )
  f64 age-amt                             ( AGE 0..1 )
  f64 level
  ( modulation )
  f64 lfo-rate                            ( Hz )
  f64 lfo-wave                            ( 0 tri 1 square 2 saw 3 S&H - switch )
  f64 lfo-pitch                           ( LFO -> pitch, semitones )
  f64 lfo-cut                             ( LFO -> cutoff, octaves )
  f64 fbk                                 ( FEEDBACK 0..1: VCA out -> mixer )
  f64 body                                ( blend in the biased mixer and output stage )
  f64 vel-depth                           ( velocity sensitivity of the filter contour )
  f64 analog                              ( 0 classic, 1 analog for all VCOs )
  f64 sweet                               ( 0 standard, 1 sweet ladder )
  ( derived by cream-block-prepare )
  f64 inv-sr
  f64 inv-osr
  f64 osr
  f64 glide-c
  f64 ratio2 f64 ratio3                   ( detune + AGE spread, as ratios )
  f64 drive-g
  f64 post-g
  f64 lad-in                              ( mix -> ladder input: drive-g / 8 )
  f64 lad-out                             ( ladder makeup at this drive )
  f64 drift-c
  f64 cut-drift-c
  f64 comp                                ( bass compensation: 0.5 or 0 )
  f64 pre-comp f64 pair-bias f64 resonance
  f64 mix-a f64 mix-b f64 mix-c f64 mix-d f64 mix-e   ( pole-mix taps )
  f64 rise f64 fall
  f64 curve1 f64 curve2 f64 curve3        ( saw bows, from AGE )
  f64 dro-a
  f64 bleed
  f64 fb-g
  f64 lp-off f64 lp-toff f64 lp-slope f64 lp-hpa   ( the aged ladder loop )
  EnvRcCoefs f-co
  EnvRcCoefs a-co
  f64 width  f64 side-coef
;

( ctx state params -- )
dsp: cream-block-prepare | ctx:Ctx state params:CreamParams -- |
  ctx.inv-sr -> params.inv-sr
  1.0 -753.98223686 ctx.inv-sr f* exp f- -> params.side-coef
  ctx.sr 4.0 f* | osr |
  osr -> params.osr
  ( One-pole slew coefficients at 14 and 11 kHz, evaluated at 4x. )
  1.0 -126907.0 osr f/ exp2 f- -> params.rise
  1.0 -99714.0 osr f/ exp2 f- -> params.fall
  1.0 osr f/ -> params.inv-osr
  ( one-pole in the pitch domain: ~3 time constants over GLIDE )
  params.glide 0.001  1.0
    1.0  -3.0  params.glide ctx.sr f* f/  exp  f-
  fsel-lt -> params.glide-c
  ( AGE puts osc 2 and 3 a few cents off: spread is fixed per part )
  params.detune2  0.0 2.0 spread params.age-amt f* 0.04 f*  f+  0.08333333333333333 f* exp2
    -> params.ratio2
  params.detune3  0.0 3.0 spread params.age-amt f* 0.04 f*  f+  0.08333333333333333 f* exp2
    -> params.ratio3
  ( DRIVE 0..1 -> 0.5x .. 8x, equal steps in dB )
  params.drive 4.0 f* 1.0 f- exp2 | dg |
  dg -> params.drive-g
  dg 0.125 f* | a |
  a -> params.lad-in
  ( 1 / the ladder's large-signal gain, ~0.62 tanh[a / 0.62]; held from
    DRIVE 0.25 down, where the output just gets quieter )
  0.5  a 0.125 fmax 1.6129032258064515 f* tanh 0.62 f*  f/ | makeup |
  makeup -> params.lad-out
  0.76 makeup f/ -> params.post-g
  0.35 ctx.inv-sr drift-coef -> params.drift-c
  0.15 ctx.inv-sr drift-coef -> params.cut-drift-c
  ( SWEET leaves hot drive and self-oscillation alone. At low drive,
    soften the middle of EMPH and move part of BASS after the ladder.
    The input pair gets a small offset, independent of AGE in the loop. )
  0.65 params.drive f- 2.5 f* 0.0 1.0 fclamp
  1.0 params.emphasis f- 5.0 f* 0.0 1.0 fclamp f*
  params.sweet f* | sweet |
  sweet 0.24 f* -> params.pair-bias
  params.emphasis 1.0 params.emphasis f- params.emphasis f* 0.46 f* sweet f* f-
    -> params.resonance
  params.bass-comp 0.5 f* | comp |
  comp -> params.comp
  comp 1.0 sweet 0.47 f* f- f* -> params.pre-comp
  ( pole-mix taps for MODE )
  params.flt-mode | m |
  m 2.5  0.0 1.0  fsel-lt -> params.mix-a
  m 1.5  0.0  m 2.5 2.0 -4.0 fsel-lt  fsel-lt -> params.mix-b
  m 0.5  0.0  m 1.5 1.0  m 2.5 -2.0 6.0 fsel-lt  fsel-lt  fsel-lt -> params.mix-c
  m 2.5  0.0 -4.0  fsel-lt -> params.mix-d
  m 0.5  1.0  m 2.5 0.0 1.0 fsel-lt  fsel-lt -> params.mix-e
  ( AGE: the analog layer backported from Profit-5 )
  params.age-amt | ag |
  ag 0.3 f* -> params.curve1
  ag 0.22 f* -> params.curve2
  ag 0.26 f* -> params.curve3
  1.0  1.0  6.283185307179586 10.0 f* osr f/  f+  f/ -> params.dro-a
  ag 0.05 f* -> params.bleed
  params.fbk 0.6 f* -> params.fb-g
  ag 0.3 f* | off |
  off -> params.lp-off
  off tanh | t |
  t -> params.lp-toff
  1.0  1.0 t t f* f-  f/ -> params.lp-slope
  ( no coupling cap in this loop: even 3 Hz costs a just-over-threshold
    self-oscillation [the whistle preset] its level; the output DC block
    takes the offset's DC instead )
  1.0 -> params.lp-hpa
  params.f-co&  params.f-atk params.f-dec params.f-sus params.f-rel  0.0 0.0  ctx.inv-sr env-rc-coefs
  params.a-co&  params.a-atk params.a-dec params.a-sus params.a-rel  0.0 0.0  ctx.inv-sr env-rc-coefs
;

( ctx state params -- : legato notes only move the pitch target.  The
  very first note starts on pitch instead of gliding up from nothing. )
dsp: cream-note-on | ctx:Ctx state:CreamState params:CreamParams -- |
  ctx.hz 1.0 fmax log2 | o |
  o -> state.target-oct
  state.oct 1.0  o  state.oct  fsel-lt -> state.oct
  ( a fresh voice seeds its drift generators apart from each other, and
    from its unison clones [ctx.chan]; its oscillators start at the
    host's unison phase, not 0 )
  ctx.chan 8.0 f* | ch |
  state.dr1& ch 1.0 f+ drift-seed-once
  state.dr2& ch 2.0 f+ drift-seed-once
  state.dr3& ch 3.0 f+ drift-seed-once
  state.drc& ch 4.0 f+ drift-seed-once
  state.noise-rng& ch 5.0 f+ rand-seed-once
  state.ph1 0.0 f=  ctx.phase  state.ph1  select -> state.ph1
  state.ph2 0.0 f=  ctx.phase 2.618 f* ffrac  state.ph2  select -> state.ph2
  state.ph3 0.0 f=  ctx.phase 4.236 f* ffrac  state.ph3  select -> state.ph3
  state.f-env& params.f-co& ctx.legato env-rc-trigger
  state.a-env& params.a-co& ctx.legato env-rc-trigger
  ctx.legato 0.5  ctx.vel state.vel  fsel-lt -> state.vel
;

( ctx state params -- : per-note expression [docs/22]: the bend is
  already a curve, so it moves the pitch directly, past the portamento. )
dsp: cream-note-expr | ctx:Ctx state:CreamState params:CreamParams -- |
  ctx.hz 1.0 fmax log2 | o |
  o -> state.target-oct
  o -> state.oct
;

( ctx state params -- )
dsp: cream-note-off | ctx state:CreamState params:CreamParams -- |
  state.f-env& params.f-co& env-rc-release
  state.a-env& params.a-co& env-rc-release
;

( Per-core trim skews the fold point, ramp bow and comparator threshold.
  Zero trim preserves the original waveforms, including AGE on saws. )
dsp: cr-wave | w ph dt cv trim -- y |
  w 0.5 f<
  [ trim 0.0 f>
    [ ph 1.0 ph f- f* trim f* 0.16 f* ph f+ tri-raw | x |
      1.0 x x f* f-  x 0.24 f* 0.065 f+ f* x f+ ]
    [ ph tri-raw ] ifte ]
  [ w 1.5 f<
    [ ph dt cv 0.32 trim f* f+ vco-saw ]
    [ w 2.5 0.5 w 3.5 0.7 0.88 fsel-lt fsel-lt | width |
      ph dt width trim 0.018 f* f- pulse-polyblep ] ifte ] ifte
;

( Finite, unequal rise and fall times at the oversampled rate. )
dsp: cr-buffer | x prev params:CreamParams -- y |
  params.analog 0.5 f>
  [ x prev f-  prev x params.rise params.fall fsel-lt f* prev f+ ]
  [ x ] ifte
;

( one 4x substep: OSC 1 leads; OSC 2 restarts when OSC 1 wraps if SYNC
  is on; OSC 3 as SUB restarts on every 1/sub-oct-th wrap of OSC 1, i.e.
  it follows OSC 1's phase exactly. )
dsp: cr-sub | state:CreamState params:CreamParams dt1 dt2 dt3 nz g k pre post fbx extra -- y |
  state.ph1 dt1 f+ | q1 |
  q1 wrap01 | p1 |
  p1 -> state.ph1
  1.0 q1 f<= | wrapped |
  ( OSC 2: free, or restarted at OSC 1's wrap, carried by the overshoot )
  state.ph2 dt2 phase-advance01 | p2free |
  params.sync2 0.5 f>  wrapped and
    p1 dt2 f* dt1 f/ ffrac  p2free  select | p2 |
  p2 -> state.ph2
  ( OSC 3: SUB counts OSC 1's cycles modulo 1/sub-oct and reads its
    phase off that count, so it can never drift from OSC 1; OSC free-runs )
  1.0 params.sub-oct f/ | n |
  state.sub-count | c |
  c 1.0 f+ | cn |
  wrapped  cn n f>= 0.0 cn select  c  select | c2 |
  c2 -> state.sub-count
  state.ph3 dt3 phase-advance01 | p3free |
  params.osc3-mode 0.5 f<  c2 p1 f+ params.sub-oct f*  p3free  select | p3 |
  p3 -> state.ph3
  params.wave1 p1 dt1 params.curve1 params.analog cr-wave
    state.out1 params cr-buffer | o1 |
  params.wave2 p2 dt2 params.curve2 params.analog 0.74 f* cr-wave
    state.out2 params cr-buffer | o2 |
  params.osc3-mode 0.5 f<
    [ p3 dt3 0.5 pulse-polyblep ] [ params.wave3 p3 dt3 params.curve3 params.analog 0.87 f* cr-wave ] ifte
    state.out3 params cr-buffer | o3 |
  o1 -> state.out1
  o2 -> state.out2
  o3 -> state.out3
  o1 params.lvl1 f* o2 params.lvl2 f* f+ o3 params.lvl3 f* f+
  nz params.noise f* f+
  fbx f+ | raw |
  ( A biased mixer before the coupling capacitor. Subtract the idle
    current with tanh[0.22]. DRIVE still sets ladder input. )
  params.body 0.0 f>
  [ raw 0.82 f* 0.22 f+ tanh-fast 0.216518061493029 f- 1.38 f*
    raw f- params.body f* raw f+ ]
  [ raw ] ifte | m |
  ( the coupling cap, then the bleed and noise floor )
  m state.dro-x state.dro-y params.dro-a droop-hp | md |
  m -> state.dro-x
  md -> state.dro-y
  md extra f+
  params.lad-in f* pre f* | x |
  state.lad& x g k  params.lp-off params.lp-toff params.lp-slope params.lp-hpa params.pair-bias moog-step-biased drop
  state.lad&  params.mix-a params.mix-b params.mix-c params.mix-d params.mix-e  moog-mix post f* | out |
  ( A second softer knee after the ladder, still at 4x. Reference the
    knee to the level after gain compensation so DRIVE can change the ladder separately. )
  params.body 0.0 f>
  [ out params.lad-out f* 1.65 f* tanh-fast params.post-g f*
    out f- params.body f* out f+ ]
  [ out ] ifte
;

( Stereo difference at 4x. Keep OSC 1, locked SUB and the feedback loop
  centered. Follow the main filter taps but limit side resonance below
  self-oscillation so a silent oscillator pair cannot sing on its own. )
dsp: cr-side-step | state:CreamState params:CreamParams g k pre post -- side |
  params.width 0.0 f>
  [ state.out2 params.lvl2 f* state.out3 params.lvl3 f* params.osc3-mode f* f-
    params.lad-in f* pre f* | x |
    state.side-lad& x g k 3.4 fmin moog-step drop
    state.side-lad& params.mix-a params.mix-b params.mix-c params.mix-d params.mix-e moog-mix post f* ]
  [ 0.0 ] ifte
;

( io ctx state params -- : one output sample. )
dsp: k-cream-voice | io:Io ctx state:CreamState params:CreamParams -- |
  ( LFO: TRI SQR SAW S&H, bipolar )
  state.lfo-ph params.lfo-rate params.inv-sr f* f+ | lq |
  lq wrap01 | lp |
  lp -> state.lfo-ph
  1.0 lq f<=  state.noise-rng 2.0 f* 1.0 f-  state.lfo-sh  select | sh |
  sh -> state.lfo-sh
  params.lfo-wave 1.5
    params.lfo-wave 0.5
      lp 0.5 f- fabs 4.0 f* 1.0 f-
      lp 0.5  1.0 -1.0  fsel-lt
    fsel-lt
    params.lfo-wave 2.5  lp 2.0 f* 1.0 f-  sh  fsel-lt
  fsel-lt | lfo |
  ( glide in octaves )
  state.oct  state.target-oct state.oct f-  params.glide-c f*  f+ | oct |
  oct -> state.oct
  oct  lfo params.lfo-pitch f* 0.08333333333333333 f*  f+  exp2 | hz |
  ( drift: cents -> ratio, small enough for 1 + x ln2 )
  params.age-amt 0.0035 f* | dscale |
  state.dr1& params.drift-c drift-step dscale f* 1.0 f+ | d1 |
  state.dr2& params.drift-c drift-step dscale f* 1.0 f+ | d2 |
  state.dr3& params.drift-c drift-step dscale f* 1.0 f+ | d3 |
  ( contours )
  state.f-env& params.f-co& env-rc-step | fenv |
  state.a-env& params.a-co& env-rc-step | aenv |
  hz params.inv-osr f* | base |
  base params.range1 f* d1 f* | dt1 |
  base params.range2 f* params.ratio2 f* d2 f*
    fenv params.env-osc2 f* 0.08333333333333333 f* exp2 f* | dt2 |
  params.osc3-mode 0.5  dt1 params.sub-oct f*  base params.range3 f* params.ratio3 f* d3 f*  fsel-lt | dt3 |
  ( cutoff in octaves: contour, keyboard from middle C, drift )
  ( Velocity scales only the filter contour, preserving full depth at 127. )
  fenv params.contour f*  1.0 1.0 state.vel f- params.vel-depth f* f- f*
  oct 8.031359713524661 f-  params.kbd f*  f+
  state.drc& params.cut-drift-c drift-step  params.age-amt 0.07 f* f*  f+
  lfo params.lfo-cut f*  f+
  exp2 params.cutoff f*
  params.osr params.resonance moog-coeffs | g k |
  ( Preserve the total small-signal gain as k changes with cutoff. )
  k params.pre-comp f* 1.0 f+ | pre |
  k params.comp f* 1.0 f+ pre f/ | post |
  ( one noise sample, held across the substeps )
  state.noise-rng& rand-b | nz |
  state.y-prev params.fb-g f* | fbx |
  fenv params.bleed f*  nz 0.0001 f* f+ | extra |
  state.dec&
    state params dt1 dt2 dt3 nz g k pre post fbx extra cr-sub
    state params g k pre post cr-side-step | s0 |
    state params dt1 dt2 dt3 nz g k pre post fbx extra cr-sub
    state params g k pre post cr-side-step | s1 |
    state params dt1 dt2 dt3 nz g k pre post fbx extra cr-sub
    state params g k pre post cr-side-step | s2 |
    state params dt1 dt2 dt3 nz g k pre post fbx extra cr-sub
    state params g k pre post cr-side-step | s3 |
  dec4  params.lad-out f* | y |
  y aenv f* -> state.y-prev
  ( VCA, velocity a gentle 6 dB, then a ~10 Hz DC block )
  y aenv f*  0.5 state.vel 0.5 f* f+ f*  params.level f*  2.0 f* | x |
  x state.dc-x f-  state.dc-y 0.9987 f*  f+ | o |
  x -> state.dc-x
  o -> state.dc-y
  ( Two 120 Hz high passes keep the bottom of the note near center. )
  state.side-dec& s0 s1 s2 s3 dec4 params.lad-out f* | raw |
  raw state.side-lp1 f- | hi |
  state.side-lp1 hi params.side-coef f* f+ -> state.side-lp1
  hi state.side-lp2 f- | band |
  state.side-lp2 band params.side-coef f* f+ -> state.side-lp2
  band params.width f* aenv f* 0.5 state.vel 0.5 f* f+ f* params.level f* 2.0 f* | side |
  io.out-l o side f+ f+ -> io.out-l
  io.out-r o side f- f+ -> io.out-r
;
