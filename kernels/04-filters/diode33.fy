( Diode ladder, small-signal topology after T. Stinchcombe, Analysis of
  the Moog transistor ladder and derivative filters, section 3.3.
  Half capacitor at the driven end, single diode termination. In normalized
  time the four derivatives are 2[u - 2a + b], a - 2b + c, b - 2c + d,
  c - d. The determinant is s^4 + 9s^3 + 24s^2 + 19s + 2.
  Trapezoidal integrators. Eliminate from the top once per host sample.
  The differential pair is a soft limiter on the input minus feedback.
  One linear prediction corrects for the instantaneous return path before
  saturation. This is a reduced model, not a component simulation. )

include "../02-shapers/rational.fy"

ustruct: Diode33
  f64 a  f64 b  f64 c  f64 d
;

dsp: diode33-step | s:Diode33 x g ia ib ic id k -- y |
  s.d id f* | d0 |
  s.c g d0 f* f+ ic f* | c0 |
  s.b g c0 f* f+ ib f* | b0 |
  s.a g 2.0 f* b0 f* f+ ia f* | a0 |
  g ib f* | gb |
  g ic f* | gc |
  g id f* | gd |
  d0 gd c0 gc b0 gb a0 f* f+ f* f+ f* f+ | free |
  g 2.0 f* ia f* | ga |
  x k free f* f-  1.0 k ga f* gb f* gc f* gd f* f+ f/ tanh-rational | u |
  a0 ga u f* f+ | a |
  b0 gb a f* f+ | b |
  c0 gc b f* f+ | c |
  d0 gd c f* f+ | d |
  a 2.0 f* s.a f- -> s.a
  b 2.0 f* s.b f- -> s.b
  c 2.0 f* s.c f- -> s.c
  d 2.0 f* s.d f- -> s.d
  d
;
