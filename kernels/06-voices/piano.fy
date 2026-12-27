( piano.fy - a struck-string piano voice built from modes [docs/41].

  One voice is one key: up to three unison strings, a felt hammer that
  strikes them, and a small soundboard the strings drive through the
  bridge.  Everything is a physical quantity - metres, newtons,
  kilograms - so the hammer's tone comes from the felt law and the
  strings' masses, not from a filter.

  STRINGS.  Each string is a bank of transverse modes with the stiff-
  string partials f_n = n f0 sqrt[1 + B n^2] / sqrt[1 + B] [Fletcher
  1964], decaying at sigma_n = b1 + b3 w_n^2 [frequency-dependent loss,
  Chaigne and Askenfelt 1994].  Mode n has the shape sin[n pi x/L] and
  modal mass mu L/2.  The main string carries 56 modes, the two unison
  partners 16 each: their low partials beat against the main string's
  [UNISON detune], and above the 16th partial the main string's modes
  stand for all of a key's strings at once.  Bass keys run the main
  string's upper modes on every 2nd..4th partial, weighted by the square
  root of the stride, so a low A still reaches 7 kHz.

  HAMMER.  A point mass of felt [mass, stiffness K, exponent p from the
  key; Hall 1986, Stulov 1995] launched at the strings at a speed set by
  velocity, pressing them with F = K e^p [1 + alpha de/dt] while the felt
  is compressed.  contact-solve [10-physical/modal.fy] solves the force
  implicitly each sample, so soft hits are short dull pushes and hard
  hits a sharper, brighter knock - the felt stiffens as it compresses.
  Once the hammer has rebounded clear [checked at control rate] the
  render skips the contact solve.

  BRIDGE AND SOUNDBOARD.  The strings end on a bridge that moves.  The
  string force on it, F_b = sum [-1]^[n+1] n pi T/L q_n, drives 12
  soundboard plate modes; the board's acceleration pushes back on each
  string mode as -c_n b'' [c_n = 2 [-1]^[n+1]/[n pi]], the inertia of a
  string whose end is shaken.  That shared bridge couples the unison
  strings: their in-phase motion drains into the board quickly and the
  out-of-phase part lingers - the piano's two-stage decay [Weinreich
  1977].  Where on the board the key's bridge point sits sets how
  strongly each board mode hears it.

  OUTPUT is the board's acceleration seen from two microphone points:
  low notes and board resonances spread across the stereo field, and
  above the board modes the bridge force passes through flat.

  DAMPERS.  A released key drops its damper, adding decay to each mode
  by how far the damper point moves in it; PEDAL lifts the dampers.
  The top 20 keys have no dampers, as on a grand.  The decay factors are
  re-blended at control rate, so the pedal is live on held notes.

  Clean-room: written from the literature cited here and fitted by ear
  and on the bench; no code or data from other piano models. )

include "../00-primitives/ctx.fy"
include "../00-primitives/math.fy"
include "../10-physical/modal.fy"
include "../04-filters/coeffs.fy"      ( svf-dc-coeff )

include "sampler.fy"

:: PN 88 ;     ( string modes per voice: 56 main + 16 + 16 )
:: PN-A 56 ;
:: PN-SEP 16 ; ( partials the unison strings carry separately )
:: PN-LIN 32 ; ( main-string modes before bass keys start striding )
:: BN 12 ;     ( soundboard modes )
:: WR 0.12 ;
:: PN-AF 56.0 ;  :: PN-SEPF 16.0 ;  :: PN-LINF 32.0 ;

( Shared, undamped middle strings from C3 through B5. )
ustruct: GrandSym
  f64 re 36   f64 im 36
;

ustruct: GrandHead
  f64 pos  f64 end  f64 inc  f64 gain
;

ustruct: PianoState
  ( the modes: amplitude [m], velocity [m/s], the exact step [cos, sin/w,
    w sin], the decay factor now / damper up / damper down, hammer force
    -> mode, bridge acceleration -> mode, mode shape at the strike point
    over the strings, mode -> bridge force [N/m] )
  f64 q 88    f64 v 88
  f64 c 88    f64 sw 88     f64 ws 88
  f64 rho 88  f64 ron 88    f64 rfull 88
  f64 gb1 88  f64 gb2 88    f64 cb1 88  f64 cb2 88
  f64 phi 88  f64 kb 88
  f64 bp 12   f64 bv 12     ( board mode displacement, velocity )
  f64 g 12                  ( board mode shape at this key's bridge point )
  f64 fb-lp                 ( bridge force, lowpassed: the resistive part sees the rest )
  f64 vr  f64 br            ( resistive bridge velocity and displacement )
  f64 wrl  f64 wrr          ( this key's resistive radiation to each microphone )
  f64 bacc                  ( bridge acceleration last sample )
  f64 bdisp                 ( bridge displacement last sample )
  f64 tl                    ( strings * T/L: the strings' stiffness on the bridge )
  f64 hu  f64 hv            ( hammer position, velocity [toward the strings] )
  f64 he                    ( felt compression this sample )
  f64 hcomp                 ( D: hammer + string compliance at the strike )
  f64 hk  f64 hp  f64 halpha  f64 hmass
  f64 nstr                  ( strings on this key: 1, 2 or 3 )
  f64 ham-on                ( 1 while the hammer may touch; control clears it )
  f64 gate                  ( 1 held, 0 released )
  f64 damped                ( 1 if the key has a damper )
  f64 pitch
  ( the key, set at note-on for the mode stages )
  f64 k-f0  f64 k-h  f64 k-fny  f64 k-len  f64 k-tens  f64 k-mmode
  f64 k-bb  f64 k-bnorm  f64 k-xs  f64 k-xd  f64 k-s1  f64 k-b3  f64 k-sd
  f64 k-stride  f64 k-detb  f64 k-detc
  f64 lo-zone  f64 touch  f64 hi-zone  f64 hi-mix
  GrandHead soft  GrandHead loud  GrandHead lift
  f64 blend  f64 balance  f64 window  f64 step
  f64 lift-on  f64 lift-gain  f64 clip-env  f64 clip-decay
  f64 colour  f64 lp  f64 pan  f64 trim
  f64 bridge-sums 11        ( running force after each eight modes )
;

ustruct: PianoParams
  ( user-facing )
  f64 hard      ( felt hardness, -1..1: K and p around the key's own )
  f64 felt      ( felt hysteresis 0..1 )
  f64 strike    ( strike point shift, -1..1 )
  f64 decay     ( decay time scale )
  f64 hf-decay  ( s: T60 of the partials near 4 kHz, at middle C )
  f64 stiff     ( inharmonicity scale )
  f64 unison    ( cents between unison strings )
  f64 board     ( bridge coupling 0..1 )
  f64 release   ( s: damper T60 of the fundamental )
  f64 pedal     ( 0 dampers down .. 1 lifted )
  f64 width     ( stereo width 0..1 )
  f64 level
  ( derived )
  f64 sr  f64 inv-sr
  f64 ped-k                     ( [1 - pedal]^2 )
  f64 bc 12  f64 bsw 12  f64 bws 12  f64 brho 12  f64 bb1 12  f64 bb2 12
  f64 bwl 12  f64 bwr 12        ( mic weights per board mode )
  f64 out-g
  f64 yr                        ( bridge mobility of the board's dense modes, s/kg )
  f64 pool  f64 zones  f64 count  f64 edits
  f64 body  f64 action  f64 sympathy
  f64 sym-c 36  f64 sym-s 36
  f64 sym-r  f64 sym-feed
  f64 yr-a                      ( one-pole coefficient: the mobility's high-pass corner )
;

( board mode j: plate indices [a, b] of a rectangular board's first
  modes in rising order, the mode frequency in Hz and its damping ratio. )
( 13 cells: table: also fills index len )
table: board-hz 12
  f>i [ 58 101 142 187 236 291 357 433 522 641 790 985 985 ] swap qnth i>f ;
table: board-a 12  f>i [ 1 2 1 3 2 1 4 3 2 5 4 1 1 ] swap qnth i>f ;
table: board-b 12  f>i [ 1 1 2 1 2 3 1 2 3 1 2 4 4 ] swap qnth i>f ;

( ctx state params -- : shared board coefficients and knob scalings. )
dsp: piano-block-prepare | ctx:Ctx state params:PianoParams -- |
  ctx.sr | sr |
  sr -> params.sr
  1.0 sr f/ | h |
  h -> params.inv-sr
  1.0 params.pedal f- dup f* -> params.ped-k
  ( Resonators rotate at concert pitch. Damper travel changes loss
    without changing tuning, and the contact damps existing energy. )
  0.0 36 [ | i |
    i 0.08333333333333333 f* exp2 821.920953 f* h f* | step |
    step cos params.sym-c& i f!i
    step sin params.sym-s& i f!i
    i 1.0 f+ ] times drop
  params.ped-k 61.0 f* 3.2 f+ h f* fneg exp -> params.sym-r
  params.pedal params.sympathy f* h f* 5.2 f* -> params.sym-feed
  ( board: exact steps; zeta rises gently with the mode number )
  0.0 BN [ | j |
    board-hz j f@i 6.283185307179586 f* | w |
    w h zoh-coefs | c sw ws b1 b2 |
    c params.bc& j f!i  sw params.bsw& j f!i  ws params.bws& j f!i
    b1 params.bb1& j f!i  b2 params.bb2& j f!i
    0.016 j 0.0016 f* f+ w f* h f* fneg exp params.brho& j f!i
    ( mic weights: a mode's net volume [odd-odd modes radiate as a
      monopole] plus its shape at two points either side of centre )
    board-a j f@i | a |  board-b j f@i | b |
    1.0 a cospi f-  1.0 b cospi f- f*  a b f* 9.869604401089358 f* f/ | vol |
    a 0.28 f* sinpi b 0.45 f* sinpi f* | ml |
    a 0.72 f* sinpi b 0.45 f* sinpi f* | mr |
    ml mr f+ 0.5 f* | mm |
    ml mm f- params.width f* mm f+ | ml |
    mr mm f- params.width f* mm f+ | mr |
    vol 0.6 f* ml 0.4 f* f+ params.bwl& j f!i
    vol 0.6 f* mr 0.4 f* f+ params.bwr& j f!i
    j 1.0 f+ ] times drop
  ( the board radiates in proportion to its coupling, so it is divided
    out: COUPLE changes tone and decay, not level )
  params.level 0.05 f* sr f* params.board 0.05 fmax f/ -> params.out-g
  ( above its first modes the board is modally dense and acts like a
    resistance at the bridge [an infinite plate's mobility 1/[8 sqrt[D m]],
    Cremer], high-passed so the board stays stiff below its first modes )
  params.board 0.0002 f* -> params.yr
  sr 220.0 svf-dc-coeff -> params.yr-a
;

( key m -- string length L [m]: a grand's scale, shortened in the bass. )
dsp: pn-length | m -- l |  108.0 m f- 0.0767 f* exp2 0.05 f* 0.05 1.95 fclamp ;

( ctx state params -- : strike this voice.  Builds every mode's
  coefficients for the key and launches the hammer. )
( ctx state params -- : note-on, part 1 - the key's scale, loss, hammer
  and board point.  The mode banks are filled by the stages below; the
  host runs them in order as the composition piano-note-on. )
dsp: piano-key | ctx:Ctx state:PianoState params:PianoParams -- |
  ctx.pitch 21.0 108.0 fclamp | m |
  m -> state.pitch
  m 21.0 f- 87.0 f/ | k |
  ctx.hz | f0 |
  params.inv-sr | h |
  params.sr 0.45 f* | fny |
  ( strings: 1 below B0, 2 below G#2, else 3 )
  m 30.0 f< 1.0  m 44.0 f< 2.0 3.0 select  select | ns |
  ns -> state.nstr
  ( the scale: length, tension, mass )
  m pn-length | len |
  48.0 m f- 0.0 fmax 30.0 f* 700.0 f+ | tens |
  2.0 len f* f0 f* | twolf |
  tens twolf twolf f* f/ | mu |
  mu len f* 0.5 f* | mmode |
  ( inharmonicity: lowest near C3, rising steeply into the treble )
  m 48.0 f- | dm |
  dm 0.0 f>  dm 0.029 f*  dm fneg 0.012 f*  select -4.0 f+ 3.321928094887362 f* exp2
    params.stiff f* | bb |
  1.0 bb f+ fsqrt | bnorm |
  ( strike point: 1/8 of the string in the bass to 1/12.5 at the top )
  0.125 0.045 k f* f- params.strike 0.025 f* f+ 0.04 0.3 fclamp | xs |
  ( loss: fundamental T60 and the T60 near 4 kHz set b1 and b3 )
  ( The outer registers were swelling as the soundboard took over.
    Add broadband loss to the strings there, scaled by the recording mix.
    BODY zero and missing zones retain the original decay law. )
  58.0 m f- 0.04545454545 f* 0.0 1.0 fclamp | bass |
  m 75.0 f- 0.1 f* 0.0 1.0 fclamp | top |
  bass 0.95 f* top 0.8 f* f+ state.blend f* params.decay f/ | loss |
  m 21.0 f- -0.03846 f* exp2 30.0 f* params.decay f* t60>sigma loss f+ | s1 |
  m 60.0 f- -0.04 f* exp2 params.hf-decay f* params.decay f* t60>sigma | shf |
  shf s1 f- 0.0 fmax 25132.741228718345 dup f* f/ | b3 |
  ( damper: a release T60 for the fundamental, felt at x = xs + 0.03 )
  params.release t60>sigma s1 f- 0.0 fmax | sd |
  m 88.0 f<= mask>f | dmp |
  dmp -> state.damped
  xs 0.03 f+ | xd |
  ( bass stride for the main string's upper modes )
  160.0 f0 f/ floor 1.0 4.0 fclamp | stride |
  ( unison detune, a different spread on each key )
  m 0.6180339887 f* ffrac 0.6 f* 0.7 f+ params.unison f* | dc |
  dc fneg 0.0008333333333333334 f* exp2 | detb |   ( 2^[-dc/1200] )
  dc 0.6 f* 0.0008333333333333334 f* exp2 | detc |
  f0 -> state.k-f0  h -> state.k-h  fny -> state.k-fny  len -> state.k-len
  tens -> state.k-tens  mmode -> state.k-mmode  bb -> state.k-bb
  bnorm -> state.k-bnorm  xs -> state.k-xs  xd -> state.k-xd  s1 -> state.k-s1
  b3 -> state.k-b3  sd -> state.k-sd  stride -> state.k-stride
  detb -> state.k-detb  detc -> state.k-detc
  ns tens f* len f/ -> state.tl
  ( the board point of this key's bridge, on a diagonal across the board )
  0.2 0.6 k f* f+ | bx |
  0.72 0.4 k f* f- | by |
  0.0 BN [ | j |
    board-a j f@i bx f* sinpi  board-b j f@i by f* sinpi f* 0.35 f* params.board f*
      state.g& j f!i
    0.0 state.bp& j f!i  0.0 state.bv& j f!i
    j 1.0 f+ ] times drop
  0.0 -> state.bacc  0.0 -> state.bdisp
  0.0 -> state.fb-lp  0.0 -> state.vr  0.0 -> state.br
  ( the dense modes radiate from around the bridge point: bass keys lean
    left, treble keys right, as heard from the player's side )
  k 0.5 f- params.width f* | pan |
  0.5 pan f- WR f* -> state.wrl
  0.5 pan f+ WR f* -> state.wrr
  ( hammer: lighter, harder and more nonlinear toward the treble.  The
    effective masses, stiffnesses and exponents interpolate the values
    Chaigne and Askenfelt [1994] fitted at C2, C4 and C7 )
  m 36.0 f- 60.0 f/ -1.155 f* exp2 0.0049 f* | hm |   ( 4.9 g at C2, 2.2 g at C7 )
  hm -> state.hmass
  m 60.0 f< | lo |
  lo  m 36.0 f- 0.008333 f* 2.3 f+  m 60.0 f- 0.013889 f* 2.5 f+  select 1.8 3.6 fclamp
    -> state.hp
  lo  m 36.0 f- 0.0272 f* 9.0 f+  m 60.0 f- 0.0374 f* 9.653 f+  select
    params.hard f+ 3.321928094887362 f* exp2 -> state.hk
  params.felt 0.6 f* -> state.halpha
  ( hammer speed: 0.25 m/s pianissimo to 6 m/s fortissimo )
  ctx.vel 0.0 1.0 fclamp 4.584962500721156 f* exp2 0.25 f* -> state.hv
  -0.0001 -> state.hu
  -0.0001 -> state.he
  ( compliance: the hammer's own; the mode stages add the strings' )
  ns h f* h f* 0.5 f* hm f/ -> state.hcomp
  1.0 -> state.ham-on
  1.0 -> state.gate
;
( state i -- comp : fill mode i [a literal in each stage, so every
  array access is a fixed field] and return its strike-point compliance. )
dsp: pn-mode | state:PianoState i -- comp |
  state.k-f0 | f0 |  state.k-h | h |  state.k-fny | fny |  state.nstr | ns |
  state.k-len | len |  state.k-tens | tens |  state.k-mmode | mmode |
  state.k-bb | bb |  state.k-bnorm | bnorm |  state.k-xs | xs |  state.k-xd | xd |
  state.k-s1 | s1 |  state.k-b3 | b3 |  state.k-sd | sd |  state.damped | dmp |
  state.k-stride | stride |  state.k-detb | detb |  state.k-detc | detc |
  ( which string and partial this mode is )
  i PN-AF 0.5 f- f< | on-a |
  i PN-AF PN-SEPF f+ 0.5 f- f< | on-b0 |
  on-a  i PN-LINF 0.5 f- f<  and | lin |
  lin  i 1.0 f+  i PN-LINF f- 1.0 f+ stride f* PN-LINF f+  select | na |
  on-b0  i PN-AF f- 1.0 f+  i PN-AF f- PN-SEPF f- 1.0 f+  select | nbc |
  on-a na nbc select | n |
  on-a 1.0  on-b0 detb detc select  select | det |
  ( present: B needs 2 strings, C needs 3 )
  on-a 1.0  on-b0 ns 1.5 f> mask>f  ns 2.5 f> mask>f select  select | here |
  ( merged: main-string modes above the separate partials carry every string )
  on-a  n PN-SEPF 0.5 f+ f>  and | merged |
  merged ns 1.0 select | um |
  on-a lin not and  stride fsqrt 1.0 select | wst |
  n n f* bb f* 1.0 f+ fsqrt bnorm f/ n f* f0 f* det f* | fn |
  fn fny f< mask>f here f* | live |
  fn fny fmin 6.283185307179586 f* | w |
  w h zoh-coefs | c sw ws b1 b2 |
  c state.c& i f!i  sw state.sw& i f!i  ws state.ws& i f!i
  ( the unison strings meet the hammer a few percent apart along their
    lengths, which fills the strike-point notches; merged modes average
    all three )
  n xs f* sinpi | sa |
  n xs f* 1.03 f* sinpi | sb |
  n xs f* 0.97 f* sinpi | sc |
  on-a  merged  sa sb f+ sc f+ 0.3333333333333333 f*  sa  select  on-b0 sb sc select  select | shp |
  shp mmode f/ wst f* um f* live f* | gh |
  gh b1 f* | gb1 |
  gb1 state.gb1& i f!i  gh b2 f* state.gb2& i f!i
  n 1.0 f+ turn-sign | sgn |   ( [-1]^[n+1] )
  sgn 2.0 f* n 3.141592653589793 f* f/ um f* live f* | cn |
  cn b1 f* state.cb1& i f!i  cn b2 f* state.cb2& i f!i
  shp ns f/ live f* | ph |
  ph state.phi& i f!i
  sgn n f* 3.141592653589793 f* tens f* len f/ live f* state.kb& i f!i
  s1 b3 w f* w f* f+ | sig |
  sig h f* fneg exp | ron |
  n xd f* sinpi dup f* 0.6 f* 0.4 f+ sd f* dmp f* | sdn |
  ron state.ron& i f!i
  sig sdn f+ h f* fneg exp state.rfull& i f!i
  ron state.rho& i f!i
  0.0 state.q& i f!i  0.0 state.v& i f!i
  ph gb1 f*
;

dsp: pn-modes-0 | ctx state:PianoState params -- |
  0.0 state.hcomp 16 [ | i comp |  i 1.0 f+  comp state i pn-mode f+ ] times nip
    -> state.hcomp
;
dsp: pn-modes-1 | ctx state:PianoState params -- |
  16.0 state.hcomp 16 [ | i comp |  i 1.0 f+  comp state i pn-mode f+ ] times nip
    -> state.hcomp
;
dsp: pn-modes-2 | ctx state:PianoState params -- |
  32.0 state.hcomp 16 [ | i comp |  i 1.0 f+  comp state i pn-mode f+ ] times nip
    -> state.hcomp
;
dsp: pn-modes-3 | ctx state:PianoState params -- |
  48.0 state.hcomp 16 [ | i comp |  i 1.0 f+  comp state i pn-mode f+ ] times nip
    -> state.hcomp
;
dsp: pn-modes-4 | ctx state:PianoState params -- |
  64.0 state.hcomp 16 [ | i comp |  i 1.0 f+  comp state i pn-mode f+ ] times nip
    -> state.hcomp
;
dsp: pn-modes-5 | ctx state:PianoState params -- |
  80.0 state.hcomp 8 [ | i comp |  i 1.0 f+  comp state i pn-mode f+ ] times nip
    -> state.hcomp
;

( The recorded layer uses a bounded source window. Read a miss from
  the guarded silence cell even on speculatively evaluated paths. )
dsp: gp-open | head:GrandHead zt zone key sr gain -- |
  zone 0.0 f>= | hit |
  zone 0.0 fmax ZONE-CELLS f* | c |
  hit zt c f@i SMP-SILENCE select | base |
  base -> head.pos
  base hit zt c 1.0 f+ f@i 0.0 select f+ -> head.end
  key zt c 7.0 f+ f@i f- 0.08333333333333333 f* exp2
    zt c 2.0 f+ f@i f* sr f/ 0.001 8.0 fclamp -> head.inc
  hit zt c 8.0 f+ f@i gain f* 0.0 select -> head.gain
;

dsp: gp-strike | ctx:Ctx state:PianoState params:PianoParams -- |
  params.zones& p@64 | zt |
  ctx.pitch 21.0 108.0 fclamp 0.5 f+ floor | key |
  ctx.vel 0.0 1.0 fclamp | vel |
  ( A 32-step transition across each velocity boundary. )
  vel 105.0 f* 18.0 f+ params.hard 0.6 f+ 9.0 f* f+ params.felt 0.35 f- 14.0 f* f- 1.0 127.0 fclamp | v |
  zt key v 16.0 f- 1.0 fmax 0.0 0.0 zone-find | lo |
  lo -> state.lo-zone
  v -> state.touch
;

dsp: gp-pair | ctx:Ctx state:PianoState params:PianoParams -- |
  params.zones& p@64 | zt |
  ctx.pitch 21.0 108.0 fclamp 0.5 f+ floor | key |
  state.touch | v |
  state.lo-zone | lo |
  zt key v 16.0 f+ 127.0 fmin 0.0 0.0 zone-find | hi |

  zt lo 0.0 fmax ZONE-CELLS f* 6.0 f+ f@i 0.5 f+ | boundary |
  lo hi f= 0.0 v boundary f- 0.03125 f* 0.5 f+ 0.0 1.0 fclamp select | mix |
  state.soft& zt lo ctx.pitch 21.0 108.0 fclamp params.sr 1.0 mix f- fsqrt gp-open
  hi -> state.hi-zone
  mix -> state.hi-mix
  lo 0.0 f>= params.body 0.0 select -> state.blend
;

dsp: gp-release-prep | ctx:Ctx state:PianoState params:PianoParams -- |
  params.zones& p@64 | zt |
  state.pitch 0.5 f+ floor | key |
  ctx.vel 0.0 1.0 fclamp | vel |
  zt key vel 127.0 f* 0.0 1.0 zone-find | rel |
  state.loud& zt state.hi-zone state.pitch params.sr state.hi-mix fsqrt gp-open
  state.lift& zt rel state.pitch params.sr 1.0 gp-open

  state.soft& | a:GrandHead |
  state.loud& | b:GrandHead |
  a.end a.pos f- a.inc f/ b.end b.pos f- b.inc f/ fmin 1.0 fmax | frames |
  1.0 frames f/ -> state.step
  1.0 -> state.window
  0.0 -> state.lift-on
  vel 0.6 f* 0.4 f+ -> state.lift-gain
  1.0 -> state.clip-env
  1.0 -> state.clip-decay
  0.0 -> state.lp
  params.sr params.felt 0.35 f- -3.2 f* params.hard 0.6 f+ 0.6 f* f+ exp2
    9500.0 f* 900.0 18000.0 fclamp svf-dc-coeff -> state.colour
  key 60.0 f- 0.009 f* -0.32 0.32 fclamp params.width f* -> state.pan
  ( Level the modal tail against the recorded attack on either side of C5. )
  key 72.0 f- fabs 0.085 f* 1.0 fmin | distance |
  vel 0.61 f- 0.0 fmax 1.45 f* distance 0.64 f* f+ | cut |
  1.0 0.43 cut f- state.blend f* f+ 0.18 1.5 fclamp -> state.trim
  vel 0.62 f* 0.6 f+  vel 14.0 f* 1.0 fmin f* -> state.balance
;

( Level the overlap from a sparse look at the first 175 ms. Layer pairs
  can differ by over 20 dB or partially cancel. Interpolate energy in dB,
  bounding the correction for nearly silent or out-of-phase recordings.
  Run only at note-on. )
dsp: gp-touch | ctx state:PianoState params:PianoParams -- |
  state.hi-mix | t |
  t 0.0 f> t 1.0 f< and [
    state.soft& | a:GrandHead |
    state.loud& | b:GrandHead |
    params.pool& p@64 | buf |
    0.0 0.0 0.0 0.0 96 [ | i aa bb ab |
      i 87.37 f* params.sr f* 0.00002083333333333333 f* | frame |
      buf a.pos frame a.inc f* f+ a.end fmin f@i | x |
      buf b.pos frame b.inc f* f+ b.end fmin f@i | y |
      i 1.0 f+ aa x x f* f+ bb y y f* f+ ab x y f* f+ ] times | idx aa bb ab |
    1.0 t f- | u |
    aa 0.0000001 fmax log2 u f* bb 0.0000001 fmax log2 t f* f+ exp2 | want |
    aa u f* bb t f* f+ ab 2.0 f* t u f* fsqrt f* f+ | got |
    want got 0.0000001 fmax f/ fsqrt 0.1 2.0 fclamp
  ] [ 1.0 ] ifte state.balance f* -> state.balance
;

( ctx state params -- : strike this voice.  Each stage writes at most
  16 modes, which keeps a word's pending stores inside the compiler's
  frame. )
dsp: piano-note-on | ctx state params |
  ctx state params call: gp-strike
  ctx state params call: gp-pair
  ctx state params call: piano-key
  ctx state params call: pn-modes-0
  ctx state params call: pn-modes-1
  ctx state params call: pn-modes-2
  ctx state params call: pn-modes-3
  ctx state params call: pn-modes-4
  ctx state params call: pn-modes-5
  ctx state params call: gp-release-prep
  ctx state params call: gp-touch
;


( ctx state params -- : key up - the damper falls [control blends it in]. )
dsp: piano-note-off | ctx state:PianoState params -- |
  0.0 -> state.gate
;

( ctx state params -- : every 32 samples.  Blend each mode's decay
  between damper up and damper down by the key and the pedal, and retire
  the hammer once it has rebounded clear of the strings. )
dsp: piano-control | ctx state:PianoState params:PianoParams -- |
  1.0 state.gate f- params.ped-k f* state.damped f* | kd |
  ( The damper sound waits for contact even if the pedal is held
    through note-off. Recapturing the pedal arrests further damping. )
  kd 0.04 f> 1.0 state.lift-on select -> state.lift-on
  -6.907755278982137 params.inv-sr f* params.release f/ kd f* exp -> state.clip-decay
  0.0 PN [ | i |
    state.ron& i f@i | ron |
    ron  ron state.rfull& i f@i f- kd f*  f- state.rho& i f!i
    i 1.0 f+ ] times drop
  state.hv 0.0 f<  state.he -0.002 f< and | gone |
  gone 0.0 state.ham-on select -> state.ham-on
;

( state params ba -- F : the hammer.  Predict the strings' mean
  displacement at the strike point without a new force, then solve the
  felt contact for this sample's force on each string. )
dsp: piano-hammer | state:PianoState params:PianoParams ba -- f |
  0.0 0.0 PN [ | i acc |
    i 1.0 f+  acc
    state.c& i f@i state.q& i f@i f*  state.sw& i f@i state.v& i f@i f* f+
      state.rho& i f@i f*  state.cb1& i f@i ba f* f-
      state.phi& i f@i f* f+ ] times nip | ypred |
  params.inv-sr | h |
  state.hu state.hv h f* f+ | ufree |
  ufree ypred f-  state.he  state.hcomp  state.hk state.hp state.halpha params.sr
    contact-solve | e f |
  e -> state.he
  state.nstr f state.hmass f/ f* | a |
  ufree 0.5 h f* h f* a f* f- -> state.hu
  state.hv h a f* f- -> state.hv
  f
;

( Free step of a single mode. The hammer and bridge act after decay. )
dsp: pn-free | state:PianoState i -- q v |
  state.q& i f@i | q |  state.v& i f@i | v |
  state.c& i f@i | c |  state.rho& i f@i | r |
  c q f*  state.sw& i f@i v f* f+  r f*
  state.ws& i f@i q f* fneg  c v f* f+  r f*
;

dsp: pn-bridge | state:PianoState i acc ba q v -- next sum |
  q state.cb1& i f@i ba f* f- | qn |
  v state.cb2& i f@i ba f* f- | vn |
  qn state.q& i f!i  vn state.v& i f!i
  i 1.0 f+  acc state.kb& i f@i qn f* f+
;

( fy emits stores in order. Materialize the running sum every eight
  modes so the JIT can consume qn while it is still in registers.
  Carry the same sum forward to preserve the exact addition order. )
dsp: pn-checkpoint | state:PianoState next total -- i sum |
  total state.bridge-sums& next 0.125 f* 1.0 f- f!i
  next total
;

dsp: piano-strike | state:PianoState f ba -- force |
  0.0 0.0 11 [ | start sum |
    state
    start sum 8 [ | i acc |
      state i pn-free | q v |
      state i acc ba
        q state.gb1& i f@i f f* f+
        v state.gb2& i f@i f f* f+ pn-bridge
    ] times pn-checkpoint
  ] times nip
;

( After rebound the hammer can no longer drive any mode. )
dsp: pn-ring-eight | state:PianoState ba start sum -- next total |
  state
  start sum 8 [ | i acc |
    state i acc ba state i pn-free pn-bridge
  ] times pn-checkpoint
;

dsp: piano-ring | state:PianoState ba -- force |
  0.0 0.0 4 [ | i acc | state ba i acc pn-ring-eight ] times nip | low |
  ( Frequencies increase within the main string. If mode 33 was
    band-limited at note-on, all higher main modes are silent too. )
  state.kb& 32.0 f@i 0.0 f= [ low ] [
    32.0 low 3 [ | i acc | state ba i acc pn-ring-eight ] times nip
  ] ifte | main |
  ( The bass has only one or two strings. )
  state.nstr 1.5 f> [
    56.0 main 2 [ | i acc | state ba i acc pn-ring-eight ] times nip | pair |
    state.nstr 2.5 f> [
      72.0 pair 2 [ | i acc | state ba i acc pn-ring-eight ] times nip
    ] [ pair ] ifte
  ] [ main ] ifte
;

dsp: gp-read | head:GrandHead buf advance -- sample |
  head.end head.pos f- | left |
  left 0.0 f> advance 0.5 f> and
    [ buf head.pos smp-hermite head.gain f* left 0.001 f* 1.0 fmin f*
      head.pos head.inc f+ head.end fmin -> head.pos ]
    [ 0.0 ] ifte
;

( The board and strings run throughout. The recording hands over to
  the vibrating strings with a smoothstep over the second half. )
dsp: gp-body | state:PianoState params:PianoParams -- level sample |
  state.window 1.42 f* 1.0 fmin | u |
  u u f* 3.0 u 2.0 f* f- f* | weight |
  state.window state.step f- 0.0 fmax -> state.window
  params.pool& p@64 | buf |
  state.soft& buf 1.0 gp-read state.loud& buf 1.0 gp-read f+ | tap |
  state.lp tap state.lp f- state.colour f* f+ | lp |
  lp -> state.lp
  state.clip-env state.clip-decay f* -> state.clip-env
  state.lift& buf state.lift-on gp-read state.lift-gain f* params.action f* | release |
  state.lift-gain 1.0 params.inv-sr 0.38 f* f- f* -> state.lift-gain
  ( Ease up the string contribution before the sample falls away. )
  1.0 state.blend weight f* f- state.trim f*
  lp weight f* state.clip-env f* state.balance f* release f+
    state.blend f* params.level f* 1.6 f*
;

( io state params fb -- : the soundboard, driven by the bridge force;
  its acceleration goes back to the strings and out to the microphones. )
dsp: piano-board | io:Io state:PianoState params:PianoParams fb -- |
  0.0 0.0 0.0 0.0 0.0 BN [ | j ba bd ol or |
    state.g& j f@i | g |
    state.bp& j f@i | p |  state.bv& j f@i | v |
    params.bc& j f@i | c |  params.brho& j f@i | r |
    g fb f* | fj |
    c p f*  params.bsw& j f@i v f* f+  r f*  params.bb1& j f@i fj f* f+ | pn |
    params.bws& j f@i p f* fneg  c v f* f+  r f*  params.bb2& j f@i fj f* f+ | vn |
    pn state.bp& j f!i  vn state.bv& j f!i
    vn v f- | dv |
    j 1.0 f+
    ba g dv f* f+
    bd g pn f* f+
    ol params.bwl& j f@i dv f* f+
    or params.bwr& j f@i dv f* f+ ] times | j ba bd ol or |
  ( the resistive part: velocity = mobility x the high-passed force )
  state.fb-lp | lp0 |
  fb lp0 f- params.yr-a f* lp0 f+ | lp |
  lp -> state.fb-lp
  fb lp f- params.yr f* | vrn |
  vrn state.vr f- | dvr |
  vrn -> state.vr
  state.br 0.9995 f* vrn params.inv-sr f* f+ | brn |   ( leaky: no drift )
  brn -> state.br
  ba dvr f+ params.sr f* -> state.bacc
  bd brn f+ -> state.bdisp
  state.blend 0.0 f> [ state params gp-body ] [ 1.0 0.0 ] ifte | model clip |
  io.out-l ol state.wrl dvr f* f+ params.out-g f* model f* f+ clip 1.0 state.pan f- f* f+ -> io.out-l
  io.out-r or state.wrr dvr f* f+ params.out-g f* model f* f+ clip 1.0 state.pan f+ f* f+ -> io.out-r
;

( io ctx state params -- : one voice sample.  Output ACCUMULATES. )
dsp: k-piano-voice | io:Io ctx state:PianoState params -- |
  state.bacc | ba |
  state.ham-on 0.5 f>
    [ state state params ba piano-hammer ba piano-strike ]
    [ state ba piano-ring ] ifte
  state.tl state.bdisp f* f- | fb |
  io state params fb piano-board
;

( One-way coupling from the summed dry piano, never the resonated mix.
  Alternate stereo placement to keep a mono sum at the same gain. )
dsp: gp-sym | io:Io ctx sym:GrandSym params:PianoParams -- |
  io.out-l io.out-r f+ 0.5 f* params.sym-feed f* | drive |
  params.sym-r | r |
  0.0 0.0 0.0 36 [ | i sum side |
    sym.re& i f@i | x |
    sym.im& i f@i | y |
    params.sym-c& i f@i | c |
    params.sym-s& i f@i | s |
    c x f* s y f* f- r f* drive f+ | xn |
    s x f* c y f* f+ r f* sym.im& i f!i
    xn sym.re& i f!i
    i 1.0 f+ sum xn f+ xn side f- ] times | idx mono delta |
  delta params.width f* 0.6 f* | spread |
  io.out-l mono spread f- f+ -> io.out-l
  io.out-r mono spread f+ f+ -> io.out-r
;
