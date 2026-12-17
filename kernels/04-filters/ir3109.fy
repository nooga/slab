( IR3109-style four OTA-C stages. An engineering approximation, not a
  component fit. Each pair senses the difference between its input and
  its own capacitor voltage. Model its current as e/sqrt[1 + drive² e²].
  The separate resonance VCA sees pole four, even for the 12 dB tap.

  TPT integrator states share the four-cell LadderState layout. Predict
  the stage errors with a linear implicit solve, freeze the five secant
  gains for this sample, then solve the corrected feedback loop without
  a sample delay. One correction keeps the cost bounded. )

include "ladder.fy"

( A one-pole TPT step with transconductance reduced by the pair's swing. )
dsp: ir3109-gain | g err drive -- G |
  err drive f* | v |
  g  1.0 v v f* f+ fsqrt g f+ f/
;

( Cascade with zero input, i.e. the state term in the feedback solve. )
dsp: ir3109-sigma | m:LadderState a b c d -- sigma |
  m.s1 1.0 a f- f* | y1 |
  m.s2 y1 m.s2 f- b f* f+ | y2 |
  m.s3 y2 m.s3 f- c f* f+ | y3 |
  m.s4 y3 m.s4 f- d f* f+
;

( g = tan[pi fc / sr]. skew offsets alternate pairs. dc is the low
  frequency part of the resonance VCA output, supplied by the voice. )
dsp: ir3109-step | m:LadderState x g k drive fb-drive skew dc -- p2 p4 fb |
  g 1.0 g f+ f/ | G |
  G G f* | G2 |
  x k dc f* f+ | input |
  m G G G G ir3109-sigma | sig |
  input k sig f* f- 1.0 k G2 f* G2 f* f+ f/ | u |
  m.s1 u m.s1 f- G f* f+ | p |
  m.s2 p m.s2 f- G f* f+ | q |
  m.s3 q m.s3 f- G f* f+ | r |
  m.s4 r m.s4 f- G f* f+ | s |

  g 1.0 skew f+ f* | ga |
  g 1.0 skew f- f* | gb |
  ga u p f- drive ir3109-gain | a |
  gb p q f- drive ir3109-gain | b |
  ga q r f- drive ir3109-gain | c |
  gb r s f- drive ir3109-gain | d |
  s fb-drive f* | z |
  1.0 1.0 z z f* f+ fsqrt f/ | gain |
  k gain f* | K |
  m a b c d ir3109-sigma | offset |
  input K offset f* f- 1.0 K a f* b f* c f* d f* f+ f/ | v |

  m.s1 v m.s1 f- a f* f+ | y1 |
  m.s2 y1 m.s2 f- b f* f+ | y2 |
  m.s3 y2 m.s3 f- c f* f+ | y3 |
  m.s4 y3 m.s4 f- d f* f+ | y4 |
  y1 y1 f+ m.s1 f- -> m.s1
  y2 y2 f+ m.s2 f- -> m.s2
  y3 y3 f+ m.s3 f- -> m.s3
  y4 y4 f+ m.s4 f- -> m.s4
  y2 y4 y4 gain f*
;
