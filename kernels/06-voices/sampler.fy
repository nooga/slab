( sampler.fy - polyphonic multisample voice over a host-loaded keymap.

  The host loads a keymap [src/keymap.zig: a WAV, an SFZ, or a folder]
  into one f64 pool with zero guards around each sample, plus a table of
  MAX-ZONES zones, and injects both pointers into params [manifest
  `keymap`].  Unused zones have an impossible key range.

  note-on picks the first zone whose key and velocity ranges hold the
  note [an unrolled `times` scan], and copies what the voice needs.  The
  pitch is TUNE plus the distance from the zone's root [or ROOT when the
  file didn't say].  Two engines:

    CLEAN  band-limited: a 16-tap windowed sinc whose cutoff follows
           the read speed, from the octave copy [src/keymap.zig
           withMips] that puts it between 1 and 2 stored samples per
           output sample, so nothing folds over the output's Nyquist
    VARI   drop-sample playback: the voice's own sample clock steps
    FIXED  through the sample stored at RATE with no interpolation,
           quantized to BITS [see smp-clock] - the Fairlight /
           Emulator / SP-1200 way, where the grain and the aliasing are
           the machine's.  Steps are polyBLEPed onto their true times,
           so the host's grid adds no aliasing of its own.

  Then a 4-pole lowpass whose corner can follow the pitch [TRK: 1 moves
  it with the voice's clock like the CMI's output filter], the RC
  envelope [env_rc.fy: a retrigger attacks from where it is, a release
  falls from where it is], and velocity.  A note that takes over a
  sounding voice lets the old output decay out over ~3 ms instead of
  stepping to the new sample's first value.

  Choke groups: every note-on takes a sequence number; a note in group
  g > 0 writes it into params.choke[g], and a voice whose off-by names a
  group that has seen a newer note fades out in 4 ms. One-shot zones
  [drums] ignore note-off and play to the end. )

include "../00-primitives/ctx.fy"  ( kernel ABI: Ctx, Io )
include "../03-envelopes/primitives/env_rc.fy"
include "../00-primitives/math.fy"
include "../00-primitives/table.fy"
include "../04-filters/coeffs.fy"
include "../04-filters/tpt_svf.fy"
include "../09-digital/digital.fy"

( One keymap zone: ZONE-CELLS f64 cells, mirrored by Zone in src/keymap.zig.
  The zone plays on the rr-pos-th of every rr-len notes on its key.
  trigger 1 is a release zone: it plays at note-off, rt-decay dB
  quieter per second the note was held. )
ustruct: Zone
  f64 start  f64 len  f64 sr
  f64 lo-key  f64 hi-key  f64 lo-vel  f64 hi-vel
  f64 root  f64 gain  f64 loop-mode  f64 loop-start  f64 loop-end
  f64 group  f64 off-by  f64 pan  f64 rr-len  f64 rr-pos
  f64 trigger  f64 rt-decay
  f64 mips  f64 mip1  f64 mip2  f64 mip3  f64 mip4
;

:: MAX-ZONES 256 ;
:: ZONE-CELLS 24.0 ;
( a zone that isn't there plays here: guard zeros wide enough for the
  sinc's 13 taps either side )
:: SMP-SILENCE 13.0 ;

( The interpolation kernel: sinc[x] under a cosh window [Kaiser-like,
  beta 7] over |x| <= 8, 128 points per zero crossing.  Read at fc * t,
  it is a lowpass at fc of the stored rate; SMP-TAPS taps cover it down
  to fc = 16 / SMP-TAPS.  [Six crossings in 20 taps leave a fold from
  30 kHz at -45 dB; eight in 26 put it at -70.] )
:: SMP-TAPS 26 ;
:: _smp-lib "/usr/lib/libSystem.B.dylib" dl-open ;
:: _smp-sin  _smp-lib "sin" dl-sym ;
:: _smp-cosh  _smp-lib "cosh" dl-sym ;
:: _smp-sqrt  _smp-lib "sqrt" dl-sym ;
noalloc: smp-libsin  _smp-sin bind: d:d ;
noalloc: smp-libcosh  _smp-cosh bind: d:d ;
noalloc: smp-libsqrt  _smp-sqrt bind: d:d ;
table: smp-kern 1024
  128.0 f/ dup
  0.000000001 f+ 3.141592653589793 f* dup smp-libsin swap f/
  swap 0.125 f* dup f* 1.0 swap f- smp-libsqrt 7.0 f* smp-libcosh 548.317035155212 f/
  f*
;

( Per-zone edits over the knobs, host-owned: src/keymap.zig ZoneEdits.
  The voice reads its zone's cells at note-on and writes hit / last,
  which the panel's zone list reads to light the zone that played. )
ustruct: ZoneEdits
  f64 level 256   ( dB )
  f64 tune 256    ( semitones )
  f64 decay 256   ( seconds to -60 dB; 0 = off )
  f64 tone 256    ( filter offset, octaves )
  f64 cut 256     ( choke: 0 the pack's group/off-by, 1 none, n+1 group n )
  f64 hit 256     ( sequence number of the zone's newest note )
  f64 last        ( the zone of the newest note )
;


ustruct: SamplerState
  ( the zone, copied at note-on; positions are pool indices )
  f64 start
  f64 end
  f64 ls         ( loop start )
  f64 le         ( loop end, exclusive )
  f64 loop-on
  f64 oneshot
  f64 gain
  f64 off-by
  f64 seq        ( this note's sequence number, for choke )
  f64 key        ( the note, for the release zone search )
  f64 velk       ( its velocity, 0..127 )
  f64 cnt        ( its round-robin count )
  ( release sample: a second playhead started at note-off )
  f64 r-ph
  f64 r-end
  f64 r-inc
  f64 r-gain
  ( playback )
  f64 ph         ( read position in the pool )
  f64 inc        ( advance per host sample )
  f64 inc0       ( the note's own advance, before any bend )
  f64 bend       ( per-note pitch expression, semitones from key )
  f64 f-oct      ( filter corner at note-on, octaves over FILTER: TRK and TONE )
  f64 gain0      ( the zone's level at note-on; per-note gain scales it )
  f64 held       ( CLOCK: the value on the output, before its BLEP )
  f64 pend       ( CLOCK: next output, naive + after-step correction )
  f64 i-prev     ( CLOCK: the stored sample index last read )
  f64 kr         ( CLOCK: stored samples per pool sample, RATE / the file's )
  f64 oc         ( FIXED: output clock phase, a tick per 1.0 )
  f64 fg         ( filter coefficient for this note )
  f64 fade       ( per-zone DECAY: the level it has faded to )
  f64 fade-k     ( and its per-sample factor, 1 = none )
  f64 f1  f64 f2  f64 f3  f64 f4
  ( envelope )
  f64 age
  f64 gate-time
  f64 vel
  EnvRc env
  f64 chk        ( choke fade, 1 until a newer note in the group )
  f64 last-y     ( the voice's last output )
  f64 xf         ( what it was when a new note took the voice, decaying )
  ( octave copy: read position = ph * lsc + loff, likewise the release's )
  f64 lsc  f64 loff
  f64 r-lsc  f64 r-loff
  f64 seam  f64 seam-inv  f64 edge
;

ustruct: SamplerParams
  ( keymap - injected by the host )
  f64 pool       ( pointer to the sample pool )
  f64 zones      ( pointer to MAX-ZONES zones )
  f64 zone-count
  f64 edits      ( pointer to ZoneEdits )
  ( user-facing )
  f64 tune       ( semitones )
  f64 root       ( MIDI note for zones whose files carry no root )
  f64 start      ( playback start, 0..1 of the zone's length )
  f64 loop-mode  ( 0 AUTO [the file's] / 1 OFF / 2 ON [BEG..END] )
  f64 loop-start ( 0..1 )
  f64 loop-end   ( 0..1 )
  f64 model      ( MODEL: the panel's last pick; the knobs it set carry it )
  f64 engine     ( 0 CLEAN / 1 VARI / 2 FIXED )
  f64 rate       ( CLOCK: the rate the sample is stored at, Hz )
  f64 bits       ( CLOCK quantizer, 1..16 )
  f64 qmode      ( 0 linear round / 1 truncate / 2 mu-law )
  f64 filter-hz  ( lowpass corner at the zone's root )
  f64 trk        ( 0..1: how far the corner follows the pitch )
  f64 res        ( 0..1 )
  f64 atk
  f64 dec
  f64 sus
  f64 rel
  f64 vel-amt    ( 0..1: velocity to level )
  f64 level
  ( derived / shared - block-prepare and note-on )
  f64 inv-sr
  f64 step       ( CLOCK quantizer step )
  f64 oc-inc     ( FIXED: output clock ticks per host sample, <= 1 )
  f64 fd2        ( second filter stage's damping )
  f64 note-seq   ( note-ons so far )
  f64 choke 16  ( per group 0..15: the sequence number of its newest note )
  f64 rr-count 128  ( per key: note-ons so far, for round robin )
  EnvRcCoefs co
  f64 chk-c      ( choke fade coefficient, 99% in 4 ms )
  f64 stop  f64 crossfade  f64 slices
  f64 xf-c       ( take-over decay, 99% in 3 ms )
;

:: BW-D1 0.9238795325112867 ;

( ctx state params -- )
dsp: sampler-block-prepare | ctx:Ctx state params:SamplerParams |
  1.0 ctx.sr f/ -> params.inv-sr
  1.0 params.bits 1.0 16.0 fclamp f- exp2 -> params.step
  params.rate params.inv-sr f* 1.0 fmin -> params.oc-inc
  0.3826834323650898  1.0 params.res 0.0 1.0 fclamp 0.92 f* f-  f* -> params.fd2
  params.co&  params.atk params.dec params.sus params.rel  0.0 0.0  params.inv-sr env-rc-coefs
  0.004 params.inv-sr 4.605170185988091 env-rc-coef -> params.chk-c
  0.003 params.inv-sr 4.605170185988091 env-rc-coef -> params.xf-c
;

( zt key vel cnt trig -- k : the first zone of trigger trig [0 attack,
  1 release] holding key and vel [0..127] whose round-robin slot is cnt
  [the key's note count] mod rr-len, or -1.  vel is rounded first: the
  ranges are whole numbers [an SFZ's lovel/hivel], so 101.6 must not fall
  between hivel=101 and lovel=102.
  Unrolled over every zone; `best 0.0 f<` keeps the first match. )
dsp: zone-find | zt key vel0 cnt trig -- k |
  vel0 0.5 f+ floor | vel |
  -1.0 0.0 MAX-ZONES [ | best i |
    i ZONE-CELLS f* | c |
    zt c 3.0 f+ f@i key f<=   key zt c 4.0 f+ f@i f<=  and
    zt c 5.0 f+ f@i vel f<=  and   vel zt c 6.0 f+ f@i f<=  and
    zt c 15.0 f+ f@i | n |
    cnt  cnt n f/ floor n f*  f-  zt c 16.0 f+ f@i  f- fabs 0.5 f<  and
    zt c 17.0 f+ f@i trig f- fabs 0.5 f<  and
    best 0.0 f<  and
    i best select
    i 1.0 f+ ] times
  drop
;

( zt c inc start -- lsc loff : the octave copy for a read advancing inc
  stored samples per output sample: floor[log2[inc / 0.75]] if the zone
  has it, so the copy's advance lies in 0.75..1.5 [or under].  Position
  in it = ph * lsc + loff. )
dsp: smp-octave | zt c inc start -- lsc loff |
  inc 1.3333333333333333 f* log2 floor 0.0 fmax  zt c 19.0 f+ f@i fmin | lvl |
  0.0 lvl f- exp2 | sc |
  lvl 0.5 f>  zt c 19.0 f+ lvl f+ f@i  start  select | base |
  sc
  base start sc f* f-
;

( buf pos inc -- y : band-limited read at pos, advancing inc per output
  sample: the windowed sinc at fc = 0.95 / max[inc, 1.05], so what would
  fold lands above 20 kHz and 60 dB down [no lower than 16 / SMP-TAPS:
  the octave copies keep inc under 1.5], over the SMP-TAPS stored
  samples around pos, normalized by the taps' sum. )
dsp: smp-sinc | buf pos inc -- y |
  pos floor | i0 |
  pos i0 f- | u |
  0.95 inc 1.05 fmax f/ 0.6153846153846154 fmax 128.0 f* | fs |
  0.0 0.0 -12.0 SMP-TAPS [ | acc hs j |
    u j f- fabs fs f* 1023.99 fmin | ix |
    smp-kern ix tbl-lerp | h |
    buf i0 j f+ f@i | x |
    acc h x f* f+  hs h f+  j 1.0 f+ ] times
  drop | acc hs |
  acc hs f/
;

( ctx state params -- : find the zone, set up playback, take a sequence
  number and choke the note's group.  No zone: len 0, silent. )
dsp: sampler-note-on | ctx:Ctx state:SamplerState params:SamplerParams |
  params.zones& p@64 | zt |
  ctx.pitch | key |
  ( round robin: this key's note count picks among its rr zones )
  key 0.0 127.0 fclamp floor | kk |
  params.rr-count& kk f@i | cnt |
  cnt 1.0 f+  params.rr-count& kk f!i
  zt key ctx.vel 127.0 f* cnt 0.0 zone-find | k |
  key -> state.key
  ctx.vel 127.0 f* -> state.velk
  cnt -> state.cnt
  ( no release playing until note-off; the guard zeros read as silence )
  SMP-SILENCE -> state.r-ph
  SMP-SILENCE -> state.r-end
  1.0 -> state.r-lsc
  0.0 -> state.r-loff
  0.0 -> state.r-inc
  0.0 -> state.r-gain
  k 0.0 f>= | hit |
  k 0.0 fmax ZONE-CELLS f* | c |
  ( a miss plays an empty zone in the pool's leading guard zeros )
  hit  zt c f@i  SMP-SILENCE  select | start |
  hit  zt c 1.0 f+ f@i  0.0  select | len |
  ( a zone of rate 0 is CMI voice RAM [.VC]: the sampler plays it as
    24 kHz; the Unfairlight plays it at its RATE )
  zt c 2.0 f+ f@i | zsr0 |
  zsr0 0.5 f<  24000.0  zsr0  select | zsr |
  zt c 7.0 f+ f@i | zroot |
  zt c 9.0 f+ f@i | zmode |
  zt c 10.0 f+ f@i | zls |
  zt c 11.0 f+ f@i | zle |
  start -> state.start
  ( Equal chops of a single source, repeated from C at the native pitch.
    Multi-zone instruments keep their key mapping. )
  params.zone-count 1.0 f= params.slices 1.0 f> and | chop |
  chop params.slices 1.0 select | count |
  kk 60.0 f- 128.0 count f* f+ count f/ ffrac count f* 0.5 f+ floor | slot |
  params.stop len f* | stop |
  params.start len f* stop fmin | begin |
  stop begin f- count f/ | width |
  begin slot width f* f+ | from |
  chop  from width f+ stop fmin  stop  select | until |
  start until f+ -> state.end
  chop params.stop 1.0 f< or  1000.0 zsr f/  1.0  select -> state.edge
  params.edits& p@64 | ed:ZoneEdits |
  k 0.0 fmax | k0 |
  zt c 8.0 f+ f@i  ed.level& k0 f@i db>lin  f* -> state.gain
  state.gain -> state.gain0
  ( CUT overrides the pack: group n both joins and is cut by n )
  ed.cut& k0 f@i | cut |
  cut 0.5 f> | own |
  own  cut 1.0 f-  zt c 12.0 f+ f@i  select | cg |
  own  cut 1.0 f-  zt c 13.0 f+ f@i  select -> state.off-by
  ( loop: AUTO takes the file's mode and points, ON forces a loop,
    one-shot zones never loop )
  zmode 1.5 f> | oneshot |
  oneshot mask>f -> state.oneshot
  zle zls f> | has-pts |
  params.loop-mode 0.5  zmode 0.5 f> mask>f  params.loop-mode 1.5 0.0 1.0 fsel-lt  fsel-lt | lon |
  oneshot chop or 0.0 lon select -> state.loop-on
  params.loop-mode 1.5 f<  has-pts and | use-file |
  use-file  zls  params.loop-start len f*  select  until 1.0 f- 0.0 fmax fmin start f+ | ls |
  use-file  zle  params.loop-end len f*  select  until fmin start f+  ls 1.0 f+ fmax | le |
  state.loop-on params.crossfade f* zsr f* le ls f- 0.5 f* fmin | seam |
  seam -> state.seam
  1.0 seam 0.000001 fmax f/ -> state.seam-inv
  ls seam f+ -> state.ls
  le -> state.le
  ( pitch: semitones from the root; the clock ratio includes the rates )
  zroot 0.0  params.root zroot fsel-lt | root |
  chop root key select params.tune f+  ed.tune& k0 f@i f+  root f- 0.08333333333333333 f* exp2 | ratio |
  zsr ctx.sr f/ ratio f* 16.0 fmin -> state.inc
  state.inc -> state.inc0
  zt c state.inc start smp-octave
  -> state.loff -> state.lsc
  0.0 -> state.bend
  start from f+ -> state.ph
  0.0 -> state.held
  0.0 -> state.pend
  -1.0 -> state.i-prev
  params.rate zsr f/ 0.001 1.0 fclamp -> state.kr
  1.0 -> state.oc
  ( filter corner follows the pitch by TRK octaves per octave )
  ratio log2 params.trk f*  ed.tone& k0 f@i f+ | f-oct |
  f-oct -> state.f-oct
  f-oct exp2 params.filter-hz f* ctx.sr svf-g -> state.fg
  ( DECAY: -60 dB over the zone's decay time, on top of the envelope )
  ed.decay& k0 f@i | dcy |
  1.0 -> state.fade
  dcy 0.0 f>  -6.907755278982137 dcy ctx.sr f* 0.000000001 fmax f/ exp  1.0  select -> state.fade-k
  0.0 -> state.f1  0.0 -> state.f2  0.0 -> state.f3  0.0 -> state.f4
  0.0 -> state.age
  1000000000.0 -> state.gate-time
  ctx.vel -> state.vel
  state.env& params.co& 0.0 env-rc-trigger
  1.0 -> state.chk
  state.last-y -> state.xf
  ( choke bookkeeping )
  params.note-seq 1.0 f+ | seq |
  seq -> params.note-seq
  seq -> state.seq
  cg 0.0 15.0 fclamp | g |
  params.choke& g f@i | old |
  cg 0.5 f>  seq  old  select  params.choke& g f!i
  ( the panel's hit lights )
  ed.hit& k0 f@i | oldhit |
  hit  seq  oldhit  select  ed.hit& k0 f!i
  hit  k0  ed.last  select -> ed.last
;

( ctx state params -- : release, unless the zone is a one-shot. )
( ctx state params -- : release, unless the zone is a one-shot, and
  start the note's release zone if the keymap has one: same key,
  velocity and round robin, pitched like the note, quieter by rt-decay
  for each second held.  It plays alongside the body's release. )
dsp: sampler-note-off | ctx:Ctx state:SamplerState params:SamplerParams |
  ( only a held note releases: a second note-off, or one after a choke,
    starts nothing )
  state.gate-time 100000000.0 f> | held |
  state.oneshot 0.5  state.age  state.gate-time  fsel-lt -> state.gate-time
  state.env& | e:EnvRc |
  state.oneshot 0.5 f< | rel |
  rel 0.0 e.gate select -> e.gate
  rel 0.0 e.timer select -> e.timer
  params.zones& p@64 | zt |
  zt state.key state.velk state.cnt 1.0 zone-find | k |
  k 0.0 f>=  held and | hit |
  k 0.0 fmax ZONE-CELLS f* | c |
  hit  zt c f@i  SMP-SILENCE  select | start |
  hit  zt c 1.0 f+ f@i  0.0  select | len |
  zt c 7.0 f+ f@i | zroot |
  zroot 0.0  params.root zroot fsel-lt | root |
  params.edits& p@64 | ed:ZoneEdits |
  k 0.0 fmax | k0 |
  state.key state.bend f+  params.tune f+  ed.tune& k0 f@i f+  root f- 0.08333333333333333 f* exp2 | ratio |
  zt c 2.0 f+ f@i | rsr0 |
  rsr0 0.5 f<  24000.0  rsr0  select  ctx.sr f/ ratio f* 16.0 fmin -> state.r-inc
  zt c state.r-inc start smp-octave
  -> state.r-loff -> state.r-lsc
  start -> state.r-ph
  start len f+ -> state.r-end
  0.0  zt c 18.0 f+ f@i state.age f*  f- db>lin | fall |
  zt c 8.0 f+ f@i  ed.level& k0 f@i db>lin f*  fall f*  hit mask>f f* -> state.r-gain
;

( ctx state params -- : per-note expression [docs/22]: retune the voice
  to ctx.pitch, a bend of ctx.pitch - key semitones on the note's own
  advance; the filter tracks the bend by TRK like a note.  Per-note
  gain scales the zone's level. )
dsp: sampler-note-expr | ctx:Ctx state:SamplerState params:SamplerParams |
  state.gain0 ctx.gain f* -> state.gain
  ctx.pitch state.key f- -> state.bend
  state.bend 0.08333333333333333 f* | boct |
  state.inc0  boct exp2 f*  16.0 fmin -> state.inc
  state.f-oct  boct params.trk f*  f+  exp2 params.filter-hz f* ctx.sr svf-g -> state.fg
;

( buf ph -- y : 4-point Hermite at ph between the stored samples. )
dsp: smp-hermite | buf ph -- y |
  ph floor | i0 |
  ph i0 f- | u |
  buf i0 1.0 f- f@i | xm |
  buf i0 f@i | x0 |
  buf i0 1.0 f+ f@i | x1 |
  buf i0 2.0 f+ f@i | x2 |
  x1 xm f- 0.5 f* | c1 |
  xm  x0 2.5 f* f-  x1 2.0 f* f+  x2 0.5 f* f- | c2 |
  x2 xm f- 0.5 f*  x0 x1 f- 1.5 f*  f+ | c3 |
  c3 u f* c2 f+ u f* c1 f+ u f* x0 f+
;

( state buf params -- y : the stored sample on a held output, quantized.
  The sample is stored at RATE [below the file's rate the read position
  kr = RATE / file-rate steps through a coarser grid, the original read
  at each stored instant].  Two clocks put it on the output:

    VARI   a new stored sample each time the voice's own clock reaches
           one: the rate moves with the note [Fairlight, Emulator,
           Mirage, the LinnDrum's tuning]
    FIXED  the output ticks at RATE whatever the pitch, and each tick
           takes the stored sample under the read position: pitch by
           skipping and repeating [SP-1200, S900, MPC60]

  The step onto a new value is polyBLEPed at its true time: t host
  samples ago.  Above the host rate several steps share one sample; the
  BLEP covers the last. )
dsp: smp-clock | state:SamplerState buf params:SamplerParams -- y |
  ( the stored grid counts from the zone's start, so a read never lands
    before it )
  state.ph state.start f-  state.kr f* | sp |
  sp floor | j |
  j state.kr f/ state.start f+ | pos |
  buf pos smp-hermite | raw |
  state.seam 0.0 f> pos state.le state.seam f- f>= and
    [ state.le pos f- 0.0 state.seam fclamp | left |
      buf state.ls left f- smp-hermite | next |
      raw next f- left f* state.seam-inv f* next f+ ]
    [ raw ] ifte params.step params.qmode quantize-mode | q |
  ( VARI: the read crossed stored sample j, frac[sp]/[inc kr] ago )
  j state.i-prev f= not | ev-v |
  j -> state.i-prev
  sp j f-  state.inc state.kr f* f/ | t-v |
  ( FIXED: the output clock ticked, frac[oc]/oc-inc ago )
  state.oc params.oc-inc f+ | oc |
  oc 1.0 f>= | ev-f |
  ev-f  oc 1.0 f-  oc  select | oc2 |
  oc2 -> state.oc
  params.engine 1.5 f> | fixed |
  fixed ev-f and  fixed not ev-v and  or | ev |
  fixed  oc2 params.oc-inc f/  t-v  select  0.0 1.0 fclamp | t |
  state.held | h |
  ev  q h f-  0.0  select | delta |
  ev  q  h  select | h2 |
  h2 -> state.held
  state.pend  delta t t f* f* 0.5 f*  f+ | y |
  1.0 t f- | u |
  h2  delta u u f* f* 0.5 f*  f-  -> state.pend
  y
;

( io ctx state params -- : one sampler voice tick. )
dsp: k-sampler-voice | out:Io ctx state:SamplerState params:SamplerParams -- |
  params.pool& p@64 | buf |
  state.ph | ph |
  state.end ph f- state.edge f* 0.0 1.0 fclamp | tail |
  state.loop-on 0.5 f> state.edge 1.0 f= or ph state.end f< mask>f tail select | alive |
  ( ENGINE is a mode: CLEAN reads the zone, the others run its clock )
  params.engine 0.5 f<
    [ buf ph state.lsc f* state.loff f+ state.inc state.lsc f* smp-sinc | raw |
      state.seam 0.0 f> ph state.le state.seam f- f>= and
        [ state.le ph f- 0.0 state.seam fclamp | left |
          buf state.ls left f- state.lsc f* state.loff f+ state.inc state.lsc f* smp-sinc | next |
          raw next f- left f* state.seam-inv f* next f+ ]
        [ raw ] ifte ]
    [ state buf params smp-clock ]  ifte | x |
  state.f1& state.f2& x state.fg BW-D1 tpt-svf-lp-step | a |
  state.f3& state.f4& a state.fg params.fd2 tpt-svf-lp-step | y |
  ( advance: wrap inside the loop, else park at the end )
  ph state.inc f+ | p2 |
  state.loop-on 0.5 f>  p2 state.le f>=  and | wrap |
  wrap
    [ state.le state.ls f- 0.000001 fmax | period |
      p2 state.le f- period f/ ffrac period f* state.ls f+ ]
    [ p2 ] ifte state.end fmin -> state.ph
  ( choke: a newer note in the group this voice is off-by )
  params.choke& state.off-by f@i state.seq f>  state.off-by 0.5 f>  and | choked |
  state.age params.inv-sr f+ | age |
  age -> state.age
  choked  state.gate-time age fmin  state.gate-time  select | gt |
  gt -> state.gate-time
  state.env& params.co& env-rc-step | env |
  ( a choke fades from wherever the voice is )
  state.chk | chk |
  choked  chk chk params.chk-c f* f-  chk  select -> state.chk
  1.0 params.vel-amt f-  state.vel params.vel-amt f*  f+ | va |
  state.fade | fade |
  fade state.fade-k f* -> state.fade
  out f@64
  ( the release sample, if note-off started one: clean playback,
    after the filter )
  state.r-ph | rp |
  rp state.r-end f< | ralive |
  rp state.r-inc f+ state.r-end fmin -> state.r-ph
  ralive
    [ buf  rp state.r-lsc f* state.r-loff f+  state.r-inc state.r-lsc f*  smp-sinc
      state.r-gain f*  va f*  params.level f* ]
    [ 0.0 ]  ifte | rx |
  ( a note that took the voice over: the old output decays out )
  state.xf | xf |
  xf xf params.xf-c f* f- -> state.xf
  y env f*  va f*  state.gain f*  fade f*  chk f*  params.level f*  alive f*
  rx f+  xf f+ | v |
  v -> state.last-y
  v f+
  out f!64
;
