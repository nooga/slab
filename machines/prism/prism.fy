( Prism - stereo imaging and monitoring. )
include "../../kernels/07-effects/prism.fy"
include "../lib/manifest.fy"

: manifest
  "Prism" effect-block machine*
  "k-prism" render!  "prism-prepare" block-prepare!
  PrismState.size state-size!  PrismParams.size params-size!
  356.0 panel-w! stereo
  0.2 tail!
  "FIELD" "BASS" "pr-bass" PrismParams.bass 0.0 400.0 0.0 curve-lin knob
  "FIELD" "SPLIT" "pr-cross" PrismParams.cross 100.0 10000.0 1100.0 curve-exp knob
  "FIELD" "LOW" "pr-low" PrismParams.low 0.0 2.0 1.0 curve-lin knob
  "FIELD" "HIGH" "pr-high" PrismParams.high 0.0 2.0 1.0 curve-lin knob
  "DRIFT" "AIR" "pr-air" PrismParams.air 0.0 1.0 0.0 curve-lin knob
  "DRIFT" "MOVE" "pr-motion" PrismParams.motion 0.0 1.0 0.0 curve-lin knob
  "DRIFT" "RATE" "pr-rate" PrismParams.rate 0.01 5.0 0.12 curve-exp knob
  "OUT" "LISTEN" "pr-listen" PrismParams.listen 0 switch
    "STEREO" 0.0 opt "MONO" 1.0 opt "SIDE" 2.0 opt as-display
  "OUT" "LEVEL" "pr-out" PrismParams.out -24.0 6.0 0.0 curve-lin knob
  "FIELD" 4 strip
  "DRIFT" 3 strip
  "OUT" 2 strip
  "IMAGE" stereo-scope-display
  1.4 row
    1.0 cell "IMAGE" 1.0 item
  1.0 row
    1.0 cell "FIELD" 1.0 item
    0.75 cell "DRIFT" 1.0 item
  1.0 row
    1.0 cell "OUT" 1.0 item
  machine-desc
;
