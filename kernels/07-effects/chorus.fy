( chorus.fy - Juno-style BBD chorus: one modulated delay tap per
  channel, triangle LFO, right channel running the inverted LFO - the
  half-period phase shift IS the Juno stereo trick - and a one-pole
  lowpass on the wet path standing in for the BBD's darkness.

  The MODE switch selects the measured Juno-106 voicings as base
  values; RATE and DEPTH are multipliers around them, so noon = the
  canned warm sound and the extremes are new territory:

    mode I     LFO 0.513 Hz   center 3.35 ms   depth +-1.80 ms
    mode II    LFO 0.863 Hz   center 3.35 ms   depth +-1.80 ms
    mode I+II  LFO 9.75 Hz    center 3.20 ms   depth +-0.20 ms

  SPREAD scales the right channel's LFO inversion: 1 = full Juno wide,
  0 = mono chorus.

  The choke controls [docs/43] go past the Juno: FEEDBACK sends the wet
  tap back into the line [a flanger's comb, sharper notches], WET HP
  high-passes the wet so the lows stay dry and centered, and INVERT
  flips the wet's polarity, so at MIX 0.5 the low end cancels and the
  moving notches eat the harmonics of whatever runs through it - the
  "choked" distorted bass that a second distortion brings back.  All
  three default off and leave the Juno exactly as it was.  Probe case: chorus-render - impulse train, the wet
  tap's delay trace is recovered per impulse and ratcheted against
  center/depth/rate. )

include "../00-primitives/ctx.fy"  ( kernel ABI: Ctx, Io )
include "../00-primitives/math.fy"
ustruct: ChorusState
  f64 buf        ( host-injected ring base pointer )
  f64 buf-len    ( host-injected element count )
  f64 wpos
  f64 lfo-phase
  f64 lpf-z      ( BBD tone filter state )
  f64 hp-z       ( WET HP: the lowpass it subtracts )
;

ustruct: ChorusParams
  ( user-facing )
  f64 mode       ( 0 I, 1 II, 2 I+II )
  f64 rate-mul
  f64 depth-mul
  f64 tone-hz
  f64 spread
  f64 mix
  f64 feedback   ( 0..0.9 )
  f64 hp-hz      ( 0 = off )
  f64 invert     ( 0 / 1 )
  ( derived - filled by chorus-block-prepare )
  f64 lfo-inc
  f64 center-spl
  f64 depth-spl
  f64 tone-a
  f64 hp-a
  f64 wet-sign
  f64 lpf          ( 0 original coefficient, 1 calibrated cutoff )
;

( ctx state params -- : mode voicing times the musical multipliers. )
dsp: chorus-block-prepare
  | ctx:Ctx state params:ChorusParams |
  ctx.sr | sr |
  params.mode | mode |
  mode 0.5  0.513  mode 1.5  0.863  9.75  fsel-lt  fsel-lt
  params.rate-mul f* sr f/
  -> params.lfo-inc
  mode 1.5  3.35  3.20  fsel-lt  0.001 f* sr f*
  -> params.center-spl
  mode 1.5  1.80  0.20  fsel-lt  0.001 f* sr f*
  params.depth-mul f*
  -> params.depth-spl
  ( Set the wet pole to -3 dB at TONE. Solve a² = 2[1-cos w][1-a]
    at block rate. OLD keeps the original Euler coefficient, including
    its bypass above sr/2pi. )
  params.lpf 0.5 f< [
    params.tone-hz 6.2831853 f* sr f/ 0.0 1.0 fclamp
  ] [
    1.0 params.tone-hz sr f/ 0.49 fmin 6.283185307179586 f* cos f- | u |
    u u 2.0 f+ f* fsqrt u f-
  ] ifte -> params.tone-a
  params.hp-hz 6.2831853 f* sr f/ 0.0 1.0 fclamp
  -> params.hp-a
  1.0  params.invert 2.0 f*  f-
  -> params.wet-sign
;

( io ctx state params -- : one BBD tick.  The triangle argument gets a
  chan * spread/2 offset - a half-period shift inverts a triangle, so
  spread 1 is the Juno's mirrored L/R modulation. )
dsp: k-chorus-tick
  | out:Io ctx:Ctx state:ChorusState params:ChorusParams |
  state.buf& p@64 | buf |
  state.buf-len | len |
  state.lfo-phase params.lfo-inc f+ ffrac | ph |
  ph -> state.lfo-phase
  ph  ctx.chan 0.5 f* params.spread f*  f+ ffrac
  0.5 f- | u |
  u fabs 4.0 f* 1.0 f- | tri |
  params.center-spl  params.depth-spl tri f*  f+
  1.0  len 4.0 f-  fclamp | d |
  out.in-l | x |
  state.wpos | w |
  params.feedback 0.0 f=  [ x ]  [ x  state.lpf-z params.feedback f*  f+ ]  ifte
  buf w f!i
  w d f- | rp0 |
  rp0 0.0  rp0 len f+  rp0 fsel-lt | rp |
  buf rp f@i | s0 |
  rp 1.0 f+ | rp1 |
  rp1 len  rp1  rp1 len f-  fsel-lt | rpw |
  buf rpw f@i | s1 |
  s0  s1 s0 f-  rp ffrac f*  f+ | v |
  state.lpf-z | z |
  z  v z f-  params.tone-a f*  f+ | zn |
  zn -> state.lpf-z
  state.hp-z | hz |
  hz  zn hz f-  params.hp-a f*  f+ | hzn |
  hzn -> state.hp-z
  zn hzn f-  params.wet-sign f* | wet |
  w 1.0 f+ | w1 |
  w1 len  w1  w1 len f-  fsel-lt
  -> state.wpos
  x  1.0 params.mix f-  f*
  wet params.mix f*  f+
  out f!64
;
