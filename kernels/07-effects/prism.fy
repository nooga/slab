( Prism. Change the difference signal only. The center remains dry even
  when motion and dispersion generate a stereo image from a mono input. )
include "../00-primitives/ctx.fy"
include "../00-primitives/math.fy"

ustruct: PrismState
  f64 ap1 f64 ap2 f64 ap3 f64 ap4
  f64 phase f64 hp1 f64 hp2 f64 split
;
ustruct: PrismParams
  f64 bass f64 cross f64 low f64 high f64 air f64 motion f64 rate f64 listen f64 out
  f64 a1 f64 a2 f64 a3 f64 a4 f64 step f64 g f64 den f64 blend f64 gain
;

dsp: prism-pole | hz inv -- a |
  hz 3.141592653589793 f* inv f* tan-warp | t |
  1.0 t f- 1.0 t f+ f/
;

dsp: prism-prepare | ctx:Ctx s:PrismState p:PrismParams -- |
  240.0 ctx.inv-sr prism-pole -> p.a1
  620.0 ctx.inv-sr prism-pole -> p.a2
  1730.0 ctx.inv-sr prism-pole -> p.a3
  4600.0 ctx.inv-sr prism-pole -> p.a4
  p.rate ctx.inv-sr f* -> p.step
  p.bass 20.0 fmax 3.141592653589793 f* ctx.inv-sr f* tan-warp | g |
  g -> p.g
  1.0 1.0 g 1.4142135623730951 f+ g f* f+ f/ -> p.den
  p.cross ctx.sr 0.4 f* fmin 3.141592653589793 f* ctx.inv-sr f* tan-warp | t |
  t 1.0 t f+ f/ -> p.blend
  p.out fabs 0.00001 f< 1.0 p.out db>lin select -> p.gain
;

( First-order allpass in transposed form. )
dsp: prism-ap | z x a -- y |
  z f@64 x a f* f- | y |
  x a y f* f+ z f!64
  y
;

dsp: k-prism | io:Io ctx s:PrismState p:PrismParams -- |
  io.in-l io.in-r f+ 0.5 f* | mid |
  io.in-l io.in-r f- 0.5 f* | side |
  s.ap1& mid p.a1 prism-ap | a |
  s.ap2& a p.a2 prism-ap | b |
  s.ap3& b p.a3 prism-ap | c |
  s.ap4& c p.a4 prism-ap | d |
  s.phase p.step f+ ffrac | ph |
  ph -> s.phase
  ( Dispersion vanishes at DC. Slow equal-and-opposite gain modulation
    sweeps the center while the original stereo field stays in place. )
  side d a f- p.air f* 0.5 f* f+ mid ph sin2pi f* p.motion f* f+ | x |
  ( Butterworth high pass on side only. Keep both integrators warm. )
  x p.g 1.4142135623730951 f+ s.hp1 f* f- s.hp2 f- p.den f* | hp |
  hp p.g f* s.hp1 f+ | bp |
  bp hp p.g f* f+ -> s.hp1
  s.hp2 bp p.g f* 2.0 f* f+ -> s.hp2
  p.bass 1.0 f< x hp select | band |
  ( Complementary one-pole split, exact reconstruction at unity. )
  band s.split f- p.blend f* | delta |
  s.split delta f+ | low |
  low delta f+ -> s.split
  band p.high f* low p.low p.high f- f* f+ | image |
  p.listen 0.5 f< mid image f+ p.listen 1.5 f< mid image select select p.gain f* -> io.out-l
  p.listen 0.5 f< mid image f- p.listen 1.5 f< mid image select select p.gain f* -> io.out-r
;
