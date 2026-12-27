( Stereo split-band de-esser. Compare the energy above the split
  [two cascaded high passes] with the whole voice. The first stage
  alone is subtracted for a complementary shelf with no idle coloration. )
include "../../kernels/00-primitives/ctx.fy"
include "../../kernels/04-filters/coeffs.fy"
include "../lib/manifest.fy"

ustruct: EssState
  f64 l1
  f64 l2
  f64 r1
  f64 r2
  f64 air
  f64 full
  f64 reduction
;

ustruct: EssParams
  f64 freq
  f64 threshold
  f64 range
  f64 release
  f64 listen
  f64 hp
  f64 rms
  f64 attack
  f64 decay
;

dsp: ess-prepare | ctx:Ctx state p:EssParams -- |
  ctx.sr | sr |
  p.freq sr 0.4 f* fmin sr svf-g | g |
  g 1.0 g f+ f/ -> p.hp
  -500.0 sr f/ exp -> p.rms
  -1000.0 sr f/ exp -> p.attack
  -1.0 sr p.release f* f/ exp -> p.decay
;

dsp: ess-high | addr x a -- high |
  addr f@64 | z |
  x z f- a f* | v |
  z v f+ | low |
  low v f+ addr f!64
  x low f-
;

dsp: ess-power | addr l r c -- power |
  l l f* r r f* f+ | x |
  x addr f@64 x f- c f* f+ | power |
  power addr f!64
  power
;

dsp: ess-tick | io:Io ctx s:EssState p:EssParams -- |
  s.l1& io.in-l p.hp ess-high | hl |
  s.r1& io.in-r p.hp ess-high | hr |
  s.l2& hl p.hp ess-high | dl |
  s.r2& hr p.hp ess-high | dr |
  s.air& dl dr p.rms ess-power | air |
  s.full& io.in-l io.in-r p.rms ess-power | full |
  ( Relative threshold in dB. A floor keeps room noise out. )
  air full 0.000001 f+ f/ 0.0000001 1.0 fclamp log2 3.0103 f* | ratio |
  ratio p.threshold f- 0.0 p.range fclamp | target |
  s.reduction target p.attack p.decay fsel-lt | c |
  target s.reduction target f- c f* f+ | gr |
  gr -> s.reduction
  1.0 0.0 gr f- db>lin f- | cut |
  hl cut f* | dlost |
  hr cut f* | rlost |
  p.listen 0.5 io.in-l dlost f- dlost fsel-lt -> io.out-l
  p.listen 0.5 io.in-r rlost f- rlost fsel-lt -> io.out-r
;

: manifest
  "De-Esser" effect-block machine*
  "ess-tick" render!
  "ess-prepare" block-prepare!
  EssState.size state-size!
  EssParams.size params-size!
  260.0 panel-w!
  stereo
  "VOICE" "FREQ" "ess-freq" EssParams.freq 2500.0 10000.0 5000.0 curve-exp knob
  "VOICE" "THRESH" "ess-thresh" EssParams.threshold -30.0 -2.0 -12.0 curve-lin knob
  "VOICE" "RANGE" "ess-range" EssParams.range 0.0 18.0 8.0 curve-lin knob
  "VOICE" "REL" "ess-rel" EssParams.release 0.005 0.15 0.035 curve-exp knob
  "VOICE" "LISTEN" "ess-listen" EssParams.listen 0.0 switch
    "OUT" 0.0 opt "DIFF" 1.0 opt
  "VOICE" 5 strip
  machine-desc
;
