# 54 — Writing a natural band performance in Slab

Open [Loose Change](../songs/loose_change.slab) for funk at 111 BPM or
[Riptide Motel](../songs/riptide_motel.slab) for surf rock at 122 BPM.
Both demos use editable note clips. Save a copy before experimenting.
Bar numbers below start at 1.

## Learn the pocket in two bars

Loop bars 5–6 of Loose Change. Solo **Backbeat** and **Loose change**.
The kick and bass agree on beat one. The bass answers in the gaps. Add
**Sixteenths** and hear how often a quiet scratch carries the pulse between
pitched chords. Add **Velvet** last. If the groove disappears, try removing
a chord from the piano before changing a fader.

To build a variation, set a sixteenth grid in 4/4. Each group below is one
beat, counted “one e and a”. On guitar, play **D** down and **U** up, use
**x** for a muted stroke and leave **.** empty. The hand keeps moving
through rests, so an “e” or “a” is still an upstroke.

| Part | Bar 1 | Bar 2 |
| --- | --- | --- |
| Guitar | `D.xU x.Dx .xDx .U.x` | `.xDx .U.x D.xU .xD.` |
| Kick | `K... ..K. ...K ....` | `K..K .... K.K. ...K` |
| Snare | `.... S..g .... S...` | `.... S... .... S...` |

1. Use Session Kit **funk-dry**. Start the backbeats near velocity 110
   and the ghost snare **g** near 42. At 111 BPM a 0.02 beat delay is
   about 11 ms. Try that on the backbeat while keeping the kick steady.
2. On Knuckle Bass **pocket-switch**, play D2 on the first kick, pop D3
   on the last sixteenth of beat one, then answer with F2, G2 and A2.
   Stay under velocity 105 for fingers. Cross it for a thumb or pop
   according to the string. Shorten a note to make the next kick speak.
3. On Fretwire **middle-eight**, voice Dm9 above the bass with F3, C4,
   E4 and A4 (MIDI 53, 60, 64, 69). Catch just two or three strings on
   the return. Try velocities 96–116 for chords and 48–70 for scratches.
   This preset damps fresh strokes at or below 74. Keep every string of
   a chord on the intended side of that threshold.
4. Start chord notes together. Use clip automation with hold points just
   before each attack. Try STRUM +5 ms and PICK +0.7 going down, then
   −4 ms and −0.5 coming up. Alternate POS between 0.10 and 0.16.
   Set notes long enough for the pick to arrive. Six strings at 5 ms
   spacing need 25 ms to reach the last string. If you draw the sweep
   by hand, zero STRUM to avoid doubling the delay. A gap of 30 ms or
   more between two overlapping notes within a fourth can trigger a
   hammer-on when exactly one note is held.
5. Give Rhodes a short answer after the backbeat. Leave space when
   **Small talk** plays the lead. In bars 29–36 the keys take the solo,
   bars 37–40 strip the band back and bars 41–48 trade the melody.

Listen at half the usual monitoring level. If the beat vanishes, restore
one clear accent before adding more notes. Save one good pass and vary
its last beat when the phrase repeats.

## Make the drummer playable

Write a right hand, a left hand and two feet. Let the right hand leave
the cymbal for a tom fill. Close the hat with the foot under a ride
pattern. On a crash downbeat, leave out the simultaneous hat. Try a
crescendo on snare and toms with one cymbal accent at the destination.

| Session Kit articulation | MIDI |
| --- | --- |
| Kick, snare | 36, 38 |
| Closed, pedal and open hat | 42, 44, 46 |
| High, middle and low tom | 48, 45, 41 |
| Crash, ride and bell | 49, 51, 53 |

Play the ride bow on 51 and save 53 for deliberate bell accents.
Try `funk-dry` for a defined attack or `jazz` for a lighter shimmer.
Both use the same crash and hi-hats. Compare **Upstairs** (bars 13–20)
with **After hours** (29–36) in Loose Change. Change the pattern,
leave gaps and switch surfaces before reaching for more jitter.
See [Session Kit](41-physical-models.md#session-kit) for sample credits.

## Give the guitar a physical gesture

Solo **Jagged glass** and **Worn neck** in bars 1–4 of Riptide Motel.
Listen dry, then bring back the amp, echo and returns one at a time.

- For a metallic chord, try a neck pickup and raise FUND toward 0.5.
  FUND reinforces the fundamental at the pluck and skips dead strokes.
  Compare at equal loudness. Use a gentle upper-mid cut only if needed.
- For a rigid chord ending, raise HUMANIZE. Each finger can take up to
  23 ms to settle after note-off and each string decays a little
  differently. Use PALM for pressure near the bridge during a note.
- For a surf dip, hold the attack steady, then automate WHAMMY down
  about 0.6 semitones and ease it back. A long RELEASE lets the bar
  move the entire ringing chord after note-off. Use a per-note bend for
  one finger. FEEDBACK sustains held strings and stops at release.
- In **The long way** (bars 57–68), alternate short tremolo bursts with
  longer notes. Let the return ring through a rest before the next answer.

## Mix and check the performance

Keep the kick and bass in the centre. Loose Change places rhythm guitar
36% left and Rhodes 24% right. A short room connects the band. The plate
receives keys and lead, leaving the rhythm guitar's attacks clear. In
Riptide Motel, **Three springs** uses the bundled synthetic impulse
`Tank.wav`. Keep it beside `project.json`. **Salt spray** adds the long
guitar wash and **Tile room** gives the kit its own space.

Check a dry passage, a full chorus, a fill and the final decay. Listen in
mono. If the kit goes hollow, bypass parallel time-modulated effects and
compare at matched loudness. Keep the notes fixed for a tone comparison,
then change the playing in a separate pass. When comparing a real DI
with a synth, match voicing, stroke direction and timing before judging
the pickup. Listen to ringing chords and dead strokes separately.

For more detail see [physical models](41-physical-models.md),
[Ampstack](53-ampstack.md) and [mix and export](33-composing.md).
