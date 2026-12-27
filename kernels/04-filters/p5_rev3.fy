( Profit-5 Rev 3. Behavioral model of a four-pole CEM3320 lowpass.
  The four TPT cells have a direct term of G^4. Solve the feedback
  algebraically so tuning does not depend on an extra sample of delay.
  Predict the swing at the summing node, then solve again with the
  input pair's secant gain held for this substep. The current limit
  bounds self-oscillation. The gain and coupling are approximations.
  Reference: Prophet-5 Rev 3 service manual section 2-6 and the single
  saw and resonance sections of youtube.com/watch?v=fdNShNbvfBo. )

include "../00-primitives/math.fy"

ustruct: P5FourPole
  f64 z1 f64 z2 f64 z3 f64 z4
;

dsp: p5-rev3-coeffs | fc osr res -- G k |
  ( The open saw retains energy through the top octave. Extend the
    travel at the top end with RES down, returning to the calibrated
    tracking curve before self-oscillation. Keep the corner below the
    2x Nyquist even at low host rates. )
  fc 16.0 18000.0 fclamp | hz |
  hz 18000.0 f/ | t |
  1.0 res 1.25 f* f- 0.0 fmax | open |
  hz 1.0 t t f* open f* 0.72 f* f+ f*
    osr 0.34 f* fmin 3.141592653589793 f* osr f/ tan-warp | g |
  g 1.0 g f+ f/
  res 4.36 f*
;

dsp: p5-rev3-step | m:P5FourPole x G k -- y |
  G G f* | G2 |
  k G2 f* G2 f* | loop-gain |
  m.z1 G f* m.z2 f+ G f* m.z3 f+ G f* m.z4 f+ 1.0 G f- f* | memory |
  x k memory f* f- | v |
  v 1.0 loop-gain f+ f/ 1.12 f* | swing |
  v 1.0 swing swing f* f+ fsqrt loop-gain f+ f/ | u |
  m.z1 u m.z1 f- G f* f+ | a |
  m.z2 a m.z2 f- G f* f+ | b |
  m.z3 b m.z3 f- G f* f+ | c |
  m.z4 c m.z4 f- G f* f+ | d |
  a a f+ m.z1 f- -> m.z1
  b b f+ m.z2 f- -> m.z2
  c c f+ m.z3 f- -> m.z3
  d d f+ m.z4 f- -> m.z4
  d
;
