( Session Kit: velocity-layered acoustic strikes from the bundled VCSL set.
  Reuse Sampler's zone selection, octave copies and band-limited reader.
  A second head blends wire-off snare or adds definition to the ride. )

include "sampler.fy"
include "../00-primitives/rand.fy"

ustruct: KitHead
  f64 pos  f64 end  f64 inc  f64 gain
;
ustruct: KitState
  f64 piece
  KitHead main  KitHead extra
  f64 env  f64 decay  f64 tip  f64 fall  f64 bend
  f64 pan  f64 lp  f64 tone  f64 tick  f64 brightness  f64 swell
;

ustruct: KitParams
  ( user-facing: per piece tune [semitones], decay [x], level )
  f64 kick-tune   f64 kick-decay   f64 kick-level
  f64 snare-tune  f64 snare-decay  f64 snare-level
  f64 tom-tune    f64 tom-decay    f64 tom-level
  f64 hat-tune    f64 hat-decay    f64 hat-level
  f64 crash-tune  f64 crash-decay  f64 crash-level
  f64 ride-tune   f64 ride-decay   f64 ride-level
  f64 stick       ( striker hardness -1..1 )
  f64 wires       ( snare wire amount 0..1 )
  f64 glide       ( pitch drop 0..2 )
  f64 bloom       ( metal sustain 0..2 )
  f64 width       ( stereo width 0..1 )
  f64 level
  f64 pool  f64 zones  f64 zone-count  f64 edits
  f64 rr 12         ( one round-robin counter per articulation )
  ( derived )
  f64 inv-sr
  f64 choke-r
  f64 hat-clock   ( the clock of the last closed or pedal hat )
;

( p a0 .. a11 -- y : the value for piece p )
dsp: sel12 | p a0 a1 a2 a3 a4 a5 a6 a7 a8 a9 a10 a11 -- y |
  a0
  p 0.5 f> a1 rot select  p 1.5 f> a2 rot select  p 2.5 f> a3 rot select
  p 3.5 f> a4 rot select  p 4.5 f> a5 rot select  p 5.5 f> a6 rot select
  p 6.5 f> a7 rot select  p 7.5 f> a8 rot select  p 8.5 f> a9 rot select
  p 9.5 f> a10 rot select  p 10.5 f> a11 rot select
;

dsp: kit-block-prepare | ctx:Ctx state params:KitParams -- |
  1.0 ctx.sr f/ -> params.inv-sr
  -416.0 params.inv-sr f* exp -> params.choke-r
;

( pitch -- piece : the GM drum map; notes outside 35..59 fold into it )
dsp: kit-piece | pitch -- p notelow |
  pitch 34.5 f<  pitch 59.5 f> or | out |
  out  pitch 12.0 f/ ffrac 12.0 f* 0.5 f+ floor 36.0 f+  pitch  select | n |
  n 36.5 f< 0.0
  n 37.5 f< 2.0
  n 38.5 f< 1.0
  n 39.5 f< 2.0
  n 40.5 f< 1.0
  n 41.5 f< 3.0
  n 42.5 f< 6.0
  n 43.5 f< 3.0
  n 44.5 f< 7.0
  n 45.5 f< 4.0
  n 46.5 f< 8.0
  n 47.5 f< 4.0
  n 48.5 f< 5.0
  n 49.5 f< 9.0
  n 50.5 f< 5.0
  n 51.5 f< 10.0
  n 52.5 f< 9.0
  n 53.5 f< 11.0
  n 56.5 f< 9.0
  n 57.5 f< 9.0
  10.0  select select select select select select select select select select
        select select select select select select select select select select
  ( the lower note of each tom pair, and the second kick, sit lower )
  n 35.5 f<  n 41.5 f< n 40.5 f> and or  n 45.5 f< n 44.5 f> and or  n 48.5 f< n 47.5 f> and or
    mask>f
;

( Copy just this strike's read window. Keep positions in the chosen
  octave to avoid reading the next recording at the end of a one-shot. )
dsp: skin-open | h:KitHead pr:KitParams key vel cnt ratio skip level -- |
  pr.zones& p@64 | zt |
  zt key vel cnt 0.0 zone-find | k |
  k 0.0 fmax ZONE-CELLS f* | c |
  zt c f@i | start |
  zt c 1.0 f+ f@i | len |
  zt c 2.0 f+ f@i 1.0 fmax | sr |
  sr pr.inv-sr f* ratio f* | inc |
  zt c inc start smp-octave | scale off |
  start scale f* off f+ | base |
  base skip sr f* scale f* f+ -> h.pos
  k 0.0 f< 0.0 base len scale f* f+ select -> h.end
  inc scale f* -> h.inc
  zt c 8.0 f+ f@i level f* -> h.gain
;

dsp: skin-clear | h:KitHead -- |
  0.0 -> h.gain  SMP-SILENCE -> h.pos  0.0 -> h.end  0.0 -> h.inc
;

dsp: kit-note-on | ctx:Ctx st:KitState pr:KitParams -- |
  ctx.hz kit-piece | p low |
  p -> st.piece
  p 36.0 38.0 37.0 41.0 45.0 48.0 42.0 44.0 46.0 49.0 51.0 53.0 sel12 | key |
  pr.rr& p f@i | count |
  count 1.0 f+ pr.rr& p f!i
  ctx.vel 0.0 1.0 fclamp | v |
  v 127.0 f* pr.stick 14.0 f* f+ 1.0 127.0 fclamp 0.5 f+ floor | vel |
  p 0.5 f> p 1.5 f< and | snare |
  p 9.5 f> p 10.5 f< and | ride |
  p 5.5 f> | metal |
  p pr.kick-tune pr.snare-tune pr.snare-tune pr.tom-tune pr.tom-tune pr.tom-tune
    pr.hat-tune pr.hat-tune pr.hat-tune pr.crash-tune pr.ride-tune pr.ride-tune sel12
    low 2.6 f* f-  count p clock-hash 0.095 f* f+
    p 2.0 -2.7 0.0 -3.0 0.0 0.0 0.0 0.0 0.0 -1.0 -1.0 0.0 sel12 f+
    0.08333333333333333 f* exp2 | ratio |
  p pr.kick-level pr.snare-level pr.snare-level pr.tom-level pr.tom-level pr.tom-level
    pr.hat-level pr.hat-level pr.hat-level pr.crash-level pr.ride-level pr.ride-level sel12
    pr.level f* v 1.14 pow f*
    p 1.35 1.22 0.9 1.1 1.1 1.1 0.79 0.69 0.81 0.88 0.86 0.88 sel12 f* | amp |
  p pr.kick-decay pr.snare-decay pr.snare-decay pr.tom-decay pr.tom-decay pr.tom-decay
    pr.hat-decay pr.hat-decay pr.hat-decay pr.crash-decay pr.ride-decay pr.ride-decay sel12 | dk |
  ( Pre-roll of the mid microphone in seconds. )
  p 0.0 0.0077 0.007 0.008 0.008 0.008 0.0065 0.009 0.007 0.0 0.0 0.0 sel12
    ride vel 63.5 f> and mask>f 0.009 f* f+ | skip |
  ( Equal-power pair biased toward the wires-on take at the default. )
  1.0 pr.wires f- | dry |
  st.main& pr key vel count ratio skip amp snare 1.0 dry dry f* f- fsqrt 1.0 select f* skin-open
  snare ride or [
    st.extra& pr snare 40.0 53.0 select vel count ratio ride 1.17 1.0 select f* snare 0.0077 0.0 select
      amp snare dry 0.46 select f* skin-open
  ] [ st.extra& skin-clear ] ifte
  p -6.4 -4.8 -17.0 -4.0 -4.5 -4.8 -8.0 -13.0 -4.0 -0.75 -1.25 -2.8 sel12
    pr.inv-sr f* dk f/ exp -> st.decay
  1.0 -> st.env
  1.0 -> st.tip
  -52.0 pr.inv-sr f* exp -> st.fall
  metal 0.0 pr.glide v f* p 0.5 f< 0.17 0.048 select f* select -> st.bend
  p 0.0 -0.07 -0.07 0.5 0.1 -0.32 -0.48 -0.48 -0.48 -0.55 0.52 0.52 sel12 pr.width f* -> st.pan
  0.0 -> st.lp
  ctx.sr 2400.0 svf-dc-coeff -> st.tone
  pr.stick 0.62 f* snare 0.77 0.0 select f+ -> st.brightness
  metal pr.bloom 1.0 f- 0.5 f* 0.0 select -> st.swell
  ctx.clock -> st.tick
  p 5.5 f> p 7.5 f< and ctx.clock pr.hat-clock select -> pr.hat-clock
;

dsp: skin-read | h:KitHead buf rate -- y |
  ( Paired voices can evaluate both arms of ifte. Keep every inactive
    sinc window inside the pool, including short or exhausted samples. )
  h.pos h.end f< h.gain 0.0 f> and | active |
  active h.pos SMP-SILENCE select | pos |
  active [
    h.inc rate f* | inc |
    buf pos inc smp-sinc h.gain f*
    h.pos inc f+ -> h.pos
  ] [ 0.0 ] ifte
;

dsp: k-kit-voice | io:Io ctx st:KitState pr:KitParams -- |
  pr.pool& p@64 | buf |
  1.0 st.tip st.bend f* f+ | rate |
  st.main& buf rate skin-read st.extra& buf rate skin-read f+ | x |
  st.lp x st.lp f- st.tone f* f+ | lp |
  lp -> st.lp
  x x lp f- st.brightness f* st.tip f* f+
    1.0 st.swell 1.0 st.tip f- f* f+ f* st.env f* | y |
  io.out-l y 1.0 st.pan f- f* f+ -> io.out-l
  io.out-r y 1.0 st.pan f+ f* f+ -> io.out-r
  st.tip st.fall f* -> st.tip
  st.piece 7.5 f> st.piece 8.5 f< and pr.hat-clock st.tick f> and
    pr.choke-r st.decay select st.env f* -> st.env
;
