( ms20_voice_probe.fy - MS-20-style mono voice.

  The host calls `k-ms20-voice-sample` once per sample [io advances];
  note-on/off gate the envelopes.  Signal path:

    MG + filter EG -> VCO1 + VCO2 + noise -> mixer -> series HPF
      -> LPF [ms20_lpf.fy, 4x, dec4] -> VCA -> DC block -> out

  The mixer is clean: a quiet sum [0.36 K35, 0.40 OTA, 0.62 for the old
  and ACID paths]. The filter stages supply the grit. Clipping two detuned
  saws in the mixer first only made intermodulation mud on low notes.

  The oscillators free-run - a note never resets their phase - and the
  envelopes are RC [env_rc.fy]: a retrigger attacks from the current
  level, so nothing in the voice jumps.

  AGE is the analog layer, backported from Profit-5: the VCOs wander on
  a slow drift, mostly together [one board, one temperature], the cutoff
  wanders, each saw bows toward the capacitor ramp [vco.fy], the mix
  goes through a coupling cap that sags pulse tops, the filter EG bleed is off, and the LPF's feedback diodes mismatch [a lopsided
  clip].  A -86 dB noise floor sits under it all.  The LPF is fed through
  a real 4x upsampler: holding each sample across the substeps sent its
  images into the hot input stage, which folded them back as grit that
  had nothing to do with the note.  A legato note [ctx.legato] only
  moves the pitch.

  PORTAMENTO glides every note, in octaves, the way the MS-20's does [up
  to 10 s].  VCO2's RING is the MS-20's: an XOR of VCO1's pulse [at PW]
  and VCO2's square, which with +-1 pulses is minus their product.  It
  keeps both pitches and follows PW, closer to sync than to a ring
  modulator.  The filter EG has EG1's DELAY, the amp EG has EG2's HOLD. )

include "../00-primitives/ctx.fy"  ( kernel ABI: Ctx, Io )
include "../00-primitives/math.fy"
include "../00-primitives/oversample.fy"
include "../01-oscillators/primitives/phase.fy"
include "../01-oscillators/primitives/blep.fy"
include "../01-oscillators/primitives/shapes.fy"
include "../01-oscillators/primitives/vco.fy"
include "../08-analog/analog.fy"
include "../02-shapers/rational.fy"   ( tanh-rational )
include "../03-envelopes/primitives/env_rc.fy"
include "../04-filters/coeffs.fy"   ( svf-g, svf-damping )
include "../04-filters/ms20_hpf.fy"
include "../04-filters/ms20_lpf.fy"
include "../04-filters/ms20_sk.fy"

ustruct: Ms20VoiceState
  f64 phase1
  f64 phase2
  f64 dc-prev-x
  f64 dc-prev-y
  f64 noise-rng        ( noise state [rand.fy] )
  f64 hpf-lp           ( HPF Chamberlin state {lp, bp}: must stay contiguous )
  f64 hpf-bp
  f64 mg-phase         ( free-running MG/LFO phase )
  f64 vel
  f64 oct              ( current pitch, log2 Hz - glides toward target-oct )
  f64 target-oct
  EnvRc amp-env
  EnvRc flt-env
  Ms20Lpf lpf
  Dec4 dec
  Up4 up
  Drift dr1  Drift dr2  Drift drc  Drift drv
  f64 dro-x  f64 dro-y   ( the mix's coupling cap )
  Ms20Sk sk-hp  Ms20Sk sk-lp   ( K35/OTA modes: the HPF and LPF, at 4x )
  ( the patch panel [ms20-cord-to] )
  f64 jk 14            ( the jacks, by SRC option: written each sample, read the next )
  f64 sh               ( S&H: noise held at each MG cycle )
  f64 press            ( per-note pressure )
  f64 mg-oct           ( MG FREQ from the cords, octaves, a sample late )
  f64 cut-hz  f64 hpf-hz  f64 pw-v  f64 vca-v  f64 mg-hz  f64 det-v   ( what the cords make of the knobs )
;

ustruct: Ms20VoiceParams
  f64 note-hz          ( this sample's pitch, from the glide )
  f64 inv-sample-rate
  f64 detune           ( VCO2 PITCH, semitones -12 .. 12: the real MS-20's +-1 octave )
  f64 osr              ( 4x rate: the LPF's )
  f64 cutoff           ( base filter cutoff Hz )
  f64 resonance        ( LPF resonance 0..2 )
  f64 drive            ( LPF input drive, x the mode's own )
  f64 level
  f64 lpf-mode         ( 0 HOT 1 WET [the acid pair, ms20_lpf.fy], 2 K35 3 OTA [ms20_sk.fy] - switch )
  f64 amp-attack
  f64 amp-decay
  f64 amp-sustain
  f64 amp-release
  f64 env-amount       ( filter EG -> cutoff, octaves at full envelope )
  f64 filter-attack
  f64 filter-decay
  f64 filter-sustain
  f64 filter-release
  f64 saw-level
  f64 pulse-level
  f64 pulse-width
  f64 vco-octave       ( VCO1 octave/SCALE frequency multiplier - switch )
  f64 vco2-octave      ( VCO2 octave/SCALE frequency multiplier - switch )
  f64 vco1-wave        ( VCO1 waveform index 0=tri 1=saw 2=pulse 3=noise - switch )
  f64 vco2-wave        ( VCO2 waveform index 0=saw 1=square 2=pulse - switch )
  f64 noise-level      ( white-noise amount mixed into the VCO sum )
  f64 hpf-cutoff       ( series HPF cutoff Hz )
  f64 hpf-resonance    ( series HPF resonance/peak )
  f64 mg-freq          ( MG/LFO frequency Hz )
  f64 mg-wave          ( MG waveform morph 0=ramp-down .. 0.5=tri .. 1=ramp-up )
  f64 mg-cutoff        ( MG -> LPF cutoff intensity, octaves )
  f64 mg-pitch         ( MG -> VCO pitch intensity (frequency ratio) )
  f64 mg-pw            ( MG -> pulse width intensity (PWM) )
  f64 eg-pitch         ( filter EG -> VCO pitch intensity )
  f64 portamento       ( glide time, seconds - 0 is off )
  f64 filter-delay     ( filter EG: key-down -> attack, seconds [EG1 DELAY] )
  f64 amp-hold         ( amp EG: key-up -> release, seconds [EG2 HOLD] )
  f64 age-amt          ( AGE 0..1: the analog layer )
  f64 p-src 4          ( the four cords: SRC, DEST and AMT options [ms20.fy] )
  f64 p-dst 4
  f64 p-amt 4
  ( derived per block by ms20-block-prepare )
  EnvRcCoefs amp-co
  EnvRcCoefs flt-co
  Ms20LpfProfile lpf-pr
  Ms20SkProfile sk-pr
  f64 detune-ratio     ( 2^[detune/12] )
  f64 hpf-f            ( HPF Chamberlin f )
  f64 hpf-q            ( HPF damping )
  f64 porta-c          ( glide one-pole coefficient, per sample )
  f64 curve1  f64 curve2  ( saw bows, from AGE )
  f64 drift-c  f64 cut-drift-c
  f64 bleed
  f64 dro-a
  f64 bay-on           ( 1 when a cord is in )
  f64 model            ( file index, resolved into lpf-mode at block rate )
  f64 env-zero  f64 mix-g  f64 dc-a  f64 vca-drive
  f64 bay-hpf          ( 1 when a cord reaches HPF CUT )
;

( ctx state params -- : a note.  A fresh note gates both envelopes from
  wherever they are; a legato note only moves the pitch. )
dsp: ms20-voice-note-on
  | ctx:Ctx state:Ms20VoiceState params:Ms20VoiceParams |
  ctx.hz 1.0 fmax log2 | o |
  o -> state.target-oct
  ( the very first note starts on pitch instead of gliding up from 0 Hz )
  state.oct 1.0  o  state.oct  fsel-lt -> state.oct
  ctx.legato 0.5  ctx.vel state.vel  fsel-lt -> state.vel
  ( unison clones [ctx.chan] drift apart, and start at the host's phase )
  ctx.chan 8.0 f* | ch |
  state.dr1& ch 1.0 f+ drift-seed-once
  state.dr2& ch 2.0 f+ drift-seed-once
  state.drc& ch 3.0 f+ drift-seed-once
  state.drv& ch 4.0 f+ drift-seed-once
  state.noise-rng& ch 5.0 f+ rand-seed-once
  state.phase1 0.0 f=  ctx.phase  state.phase1  select -> state.phase1
  state.phase2 0.0 f=  ctx.phase 2.618 f* ffrac  state.phase2  select -> state.phase2
  state.amp-env& params.amp-co& ctx.legato env-rc-trigger
  state.flt-env& params.flt-co& ctx.legato env-rc-trigger
  ctx.pressure -> state.press
;

( ctx state params -- : per-note expression [docs/22]: the bend is
  already a curve, so it moves the pitch directly, past the portamento. )
dsp: ms20-voice-note-expr
  | ctx:Ctx state:Ms20VoiceState params:Ms20VoiceParams |
  ctx.hz 1.0 fmax log2 | o |
  o -> state.target-oct
  o -> state.oct
  ctx.pressure -> state.press
;

( ctx state params -- : release both envelopes from where they are. )
dsp: ms20-voice-note-off
  | ctx state:Ms20VoiceState params:Ms20VoiceParams |
  state.amp-env& params.amp-co& env-rc-release
  state.flt-env& params.flt-co& env-rc-release
;

( VCO1 with waveform select (tri/saw/pulse), octave scaled, phase advanced. pmod is the frequency
  multiplier from MG/EG routing, pw the effective pulse width. )
dsp: v-vco1 | state:Ms20VoiceState params:Ms20VoiceParams pmod pw -- y |
  state.phase1
  params.note-hz  params.vco-octave  params.inv-sample-rate
  f* f*
  pmod f*
  | phase dt |
  phase dt phase-advance01
  -> state.phase1
  ( a select, not an ifte: the three waves are cheap, and the versioned
    bodies [32 at most] go to VCO2's waves, the filter MODE and the
    patch panel )
  params.vco1-wave 0.5 f<  phase tri-raw
    params.vco1-wave 1.5 f<  phase dt params.curve1 vco-saw fneg
      phase dt pw pulse-polyblep  select  select
;

( VCO2 with waveform select (saw/square/pulse/ring), detuned and
  octave-scaled.  Runs after v-vco1: RING reads VCO1's new phase. )
dsp: v-vco2 | state:Ms20VoiceState params:Ms20VoiceParams pmod pw -- y |
  state.phase2
  params.note-hz  params.detune-ratio  params.vco2-octave  params.inv-sample-rate
  f* f* f*
  pmod f*
  | phase dt |
  phase dt phase-advance01
  -> state.phase2
  phase dt 0.5 pulse-polyblep | sq |
  params.vco2-wave 2.5 f<
  [ params.vco2-wave 0.5 f<
    [ phase dt params.curve2 vco-saw fneg ]
    [ params.vco2-wave 1.5 f<  [ sq ]  [ phase dt pw pulse-polyblep ]  ifte ]  ifte ]
  ( RING: VCO1's pulse at PW times VCO2's square, sign flipped - the XOR )
  [ state.phase1
      params.note-hz params.vco-octave f* params.inv-sample-rate f* pmod f*
      pw pulse-polyblep
    sq f* -1.0 f* ]  ifte
;

( White noise in -1..1 [rand.fy], advancing the rng state. )
dsp: v-noise-raw | state:Ms20VoiceState -- y |
  state.noise-rng rand-next  dup -> state.noise-rng  2.0 f* 1.0 f-
;

( VCO1*lvl + VCO2*lvl + noise*lvl at the circuit's input level. )
dsp: v-osc-mix | state:Ms20VoiceState params:Ms20VoiceParams pmod1 pmod2 pw -- y |
  ( One random draw per sample, also shared by the independent noise fader. )
  state v-noise-raw | noise |
  params.vco1-wave 2.5 f< state params pmod1 pw v-vco1 noise select
  dup state.jk& 11.0 f!i  params.saw-level f*
  state params pmod2 pw v-vco2  dup state.jk& 12.0 f!i  params.pulse-level f*  f+
  noise params.noise-level f*  f+
  params.mix-g f*
;

( phase skew -- bipolar : variable-slope LFO shape. skew picks the peak
  position: ~0 falling ramp, 0.5 triangle, ~1 rising ramp. )
dsp: mg-shape
  | phase skew |
  phase skew
  phase skew f/
  1.0 phase f- 1.0 skew f- f/
  fsel-lt
  2.0 f* 1.0 f-
;

( Self-oscillating series HPF, coefficients from the block. )
dsp: v-hpf | state:Ms20VoiceState params:Ms20VoiceParams x -- y |
  state.hpf-lp&  params.hpf-f  params.hpf-q  x  k-hpf
;

( One LPF substep; the input is held across the four. )
dsp: v-lpf-sub | state:Ms20VoiceState params:Ms20VoiceParams x g -- y |
  state.lpf&  params.lpf-pr&  x g  ms20-lpf-step
;

( One K35/OTA substep: the series HPF -> LPF pair. )
dsp: v-sk-sub | state:Ms20VoiceState params:Ms20VoiceParams x g -- y |
  state.sk-hp&  state.sk-lp&  params.sk-pr&  x g  ms20-sk-step
;

( g pr -- : a cord on HPF CUT sets the K35/OTA HPF's g per sample. )
dsp: ms20-sk-set-ghp | g pr:Ms20SkProfile -- |  g -> pr.g-hp ;

( state params k -- s : the patch panel's pull on DEST option k: every
  cord plugged into it, its jack x AMT.  The jack holds its source's
  value from the sample before [a runtime-indexed load reads the state
  as the word found it], so a cord can loop the VCA back into the
  filter. )
dsp: ms20-cord-to | state:Ms20VoiceState params:Ms20VoiceParams k -- s |
  0.0 0.0 4 [ | i acc |
    i 1.0 f+
    acc
      params.p-dst& i f@i k f=
      state.jk& params.p-src& i f@i f@i  params.p-amt& i f@i f*
      0.0 select
    f+ ] times nip
;

( state params -- dests : the eight destinations, in their units:
  PITCH and VCO2 +-2 octaves, PW +-0.45, the cutoffs +-5 octaves, VCA
  gain +-1, MG FREQ +-4 octaves, FLT IN the signal at the mixer's level. )
dsp: ms20-bay | state:Ms20VoiceState params:Ms20VoiceParams -- dpit d2 dpw dhc dlc dvca dmg din |
  state params 1.0 ms20-cord-to 2.0 f*
  state params 2.0 ms20-cord-to 2.0 f*
  state params 3.0 ms20-cord-to 0.45 f*
  state params 4.0 ms20-cord-to 5.0 f*
  state params 5.0 ms20-cord-to 5.0 f*
  state params 6.0 ms20-cord-to
  state params 7.0 ms20-cord-to 4.0 f*
  state params 8.0 ms20-cord-to 0.62 f*
;

( io ctx state params -- : render one mono voice sample. )
dsp: k-ms20-voice-sample | io ctx state:Ms20VoiceState params:Ms20VoiceParams -- |
  ( portamento, in octaves )
  state.oct  state.target-oct state.oct f-  params.porta-c f*  f+ | oct |
  oct -> state.oct
  oct exp2 -> params.note-hz
  ( MG and the envelopes )
  state.mg-phase | mph0 |
  params.mg-freq  state.mg-oct exp2 f* | mghz |
  mghz -> state.mg-hz
  mph0  mghz params.inv-sample-rate f*  phase-advance01 | mph |
  mph -> state.mg-phase
  mph params.mg-wave 0.02 0.98 fclamp mg-shape | mg |
  state.flt-env&  params.flt-co&  env-rc-step | fenv |
  state.amp-env&  params.amp-co&  env-rc-step | aenv |
  ( the patch panel: the cords' pull on each destination, 0 with none in )
  params.bay-on 0.5 f>
  [ state params ms20-bay ]
  [ 0.0 0.0 0.0 0.0 0.0 0.0 0.0 0.0 ]  ifte | dpit d2 dpw dhc dlc dvca dmg din |
  dmg -> state.mg-oct
  ( the jacks the next sample reads; VCO1, VCO2 and the VCA store theirs
    below.  S&H takes the noise when the MG wraps. )
  state.noise-rng 2.0 f* 1.0 f- | wn |
  mph mph0  wn state.sh  fsel-lt | sh |
  sh -> state.sh
  fenv state.jk& 1.0 f!i
  aenv state.jk& 2.0 f!i
  aenv fneg state.jk& 3.0 f!i
  mg state.jk& 4.0 f!i
  mph 0.5  1.0 -1.0  fsel-lt state.jk& 5.0 f!i
  sh state.jk& 6.0 f!i
  wn state.jk& 7.0 f!i
  oct 8.031359 f- state.jk& 8.0 f!i
  state.vel state.jk& 9.0 f!i
  state.press state.jk& 10.0 f!i
  ( pitch-mod = 1 + mg*mg-pitch + fenv*eg-pitch )
  1.0  mg params.mg-pitch f* f+  fenv params.eg-pitch f* f+  dpit exp2 f* | pmod |
  ( pw = clamp[pulse-width + mg*mg-pw, 0.02, 0.98] )
  params.pulse-width  mg params.mg-pw f* f+  dpw f+  0.02 0.98 fclamp | pw |
  pw -> state.pw-v
  params.detune  d2 12.0 f* f+ -> state.det-v
  ( AGE: the VCOs share a board, so most of their drift is common
    [~6 cents RMS at 1] and a third of it their own - the pitch wanders,
    the interval between them barely does )
  params.age-amt 0.0035 f* | dscale |
  state.drv& params.drift-c drift-step | dv |
  state.dr1& params.drift-c drift-step 0.35 f* dv f+ dscale f* 1.0 f+ pmod f* | pmod1 |
  state.dr2& params.drift-c drift-step 0.35 f* dv f+ dscale f* 1.0 f+ pmod f*  d2 exp2 f* | pmod2 |
  state params pmod1 pmod2 pw v-osc-mix | m |
  ( the coupling cap, then the HPF; the EG's bleed and the noise floor
    join after it )
  m state.dro-x state.dro-y params.dro-a droop-hp | md |
  m -> state.dro-x
  md -> state.dro-y
  ( the noise floor reads the rng after the mixer's noise moved it )
  fenv params.bleed f*  state.noise-rng 2.0 f* 1.0 f- 0.0001 f*  din f+ | bl nf |
  ( cutoff in octaves, like control voltage: base * 2^[env + MG] )
  ( The normalled filter EG is relative to sustain on K35 and OTA. )
  fenv params.env-zero f- params.env-amount f*  mg params.mg-cutoff f*  f+
  state.drc& params.cut-drift-c drift-step  params.age-amt 0.07 f* f*  f+
  dlc f+  exp2  params.cutoff f* | hz |
  hz -> state.cut-hz
  ( a cord on HPF CUT moves its coefficients every sample )
  params.bay-hpf 0.5 f>
  [ params.hpf-cutoff dhc exp2 f* | hh |
    hh -> state.hpf-hz
    hh  1.0 params.inv-sample-rate f/  svf-g 2.0 f* -> params.hpf-f
    hh 20.0 15000.0 fclamp 3.141592653589793 f* params.osr f/ tan-warp  params.sk-pr& ms20-sk-set-ghp ]
  [ params.hpf-cutoff -> state.hpf-hz ]  ifte
  ( MODE: HOT/WET run the acid pair [1x HPF, ladder-style LPF]; K35/OTA
    the MS-20's own filters, both at 4x, the cutoff held to 15 kHz )
  params.lpf-mode 1.5 f<
  [ state params md v-hpf  bl f+  nf f+ | x |
    hz params.osr svf-g | g |
    state.up& x up4 | x0 x1 x2 x3 |
    state.dec&
      state params x0 g v-lpf-sub
      state params x1 g v-lpf-sub
      state params x2 g v-lpf-sub
      state params x3 g v-lpf-sub
    dec4 ]
  [ md bl f+  nf f+ | x |
    hz 15000.0 fmin params.osr svf-g | g |
    state.up& x up4 | x0 x1 x2 x3 |
    state.dec&
      state params x0 g v-sk-sub
      state params x1 g v-sk-sub
      state params x2 g v-sk-sub
      state params x3 g v-sk-sub
    dec4 ]  ifte | y |
  ( VCA: envelope, velocity, level; then the output coupling cap )
  1.0 dvca f+ 0.0 fmax  params.level f* | lv |
  lv -> state.vca-v
  ( Current-limited output after the envelope. Keep LEVEL a trim. )
  y aenv f* | amp |
  amp 1.0 amp amp f* params.vca-drive f* f+ fsqrt f/
  state.vel f* lv f* 1.78 f* | v |
  v state.dc-prev-x f-  state.dc-prev-y params.dc-a f*  f+ | o |
  v -> state.dc-prev-x
  o -> state.dc-prev-y
  o state.jk& 13.0 f!i
  o io f!64
;
