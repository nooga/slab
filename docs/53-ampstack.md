# Ampstack — measured heads, cabinets and microphones

**Research and listening prototype.** The new DIST control defaults to the original close sound. The listening prototype uses a stock
Ampstack into Convo and external WAVs.

## What Slab models today

Read [amp.fy](../kernels/07-effects/amp.fy) alongside the
[panel](../machines/amp2/amp2.fy). BASS, CLEAN, BRIT and HIGAIN share
a 4× oversampled signal path. Their cascaded asymmetric stages,
coupling filters and tone-stack parts differ. The component choices
take cues from the '59 Bassman, blackface and JCM800 circuits.
There is a push-pull stage with sag, a presence shelf and an aligned
DI blend. These are families of sounds. We have no measured match
against a specific physical head.

The five cabs model resonance, three broad peaks or dips, and a
fourth-order high cut. MIC changes the upper bell and the cut frequency.
DIST approximates pulling back by reducing bass and treble. Both axes
are parametric. Measured microphone positions remain future work.

## First listening test

Play the same eight seconds of Barka twice, from the clean line into the
overdriven double. Keep the notes, amp gain and tone fixed. A uses the
built-in 1×12 and 4×12. B sets CAB and BLEND to zero and feeds each amp
to its own Convo at 100% wet and zero predelay. The external responses
are Cambridge 1×12 and Northbridge 4×12 from the
[0xFX bundle and source notes](https://raw.githubusercontent.com/averagenative/0xFX/HEAD/resources/ir/bundled/README.md).
The comparison is matched to −17 LUFS per excerpt. B has less high
buzz on sustained distortion. This comparison changes the cabinet and
the mic together. It does not isolate a known speaker, mic or position.
Keep these files local. Verify the original measurements and
redistribution terms before choosing factory assets.

## Proposed next experiments

1. **Start with the speaker.** Measure one open 1×12, a closed 4×12
   and an 8×10 bass cabinet. Use the same clean, calibrated drive for
   each sweep. Keep raw captures and record cabinet, speaker, impedance,
   level, mic, preamp, sample rate, axis, distance, room and rights.
   Start with a dynamic and a ribbon, at cap center, cap edge and cone
   edge, at 2, 10 and 30 cm. Reserve intermediate positions for tests.
   [Two notes](https://us-store.two-notes.com/blogs/news/what-is-the-difference-between-dynir-and-impulse-response)
   is a reference for the mic controls. A single WAV only fixes one pose.
2. **Make moving a mic continuous.** Align direct arrivals to fractional
   samples, maintain polarity, use a shared gain reference per sweep
   set, and retain propagation delay separately. Test interpolated
   responses against the held-out positions for spectral error and
   cancellations. Compare minimum-phase interpolation against aligned
   captures on bass DI blends. Precompute kernels outside the callback,
   crossfade changes and measure CPU, latency and noise under automation.
   Keep the dry DI *outside* the cabinet and match its latency. Convo
   normalizes individual files, so use it for the first audition only.
3. **Measure heads separately.** Start with a clean combo at breakup,
   a British crunch head and an SVT-type bass head. Use a properly rated
   reactive load with a line output. Record the same DI at several input
   levels and gain, tone and master positions. Measure gain, EQ interaction,
   harmonic growth, attack compression and recovery with a held-out
   palm mute, open chord, bend and low picked bass phrase. Compare a
   fitted circuit model with a fixed-setting
   [Neural Amp Modeler](https://github.com/sdatkinson/neural-amp-modeler)
   reference. [Proteus](https://github.com/GuitarML/Proteus) also documents
   training against several settings. Prefer the least expensive design
   that tracks both knob sweeps and the held-out performances.
4. **Integrate after listening.** Preserve legacy sound IDs. Select a head
   independently of the cab. Show the cone and mic in the display,
   with radial position and distance as automatable axes. Let users load
   their own cabinet WAV as a fixed position. Test a changed sample rate,
   offline bounce, bypass, missing assets and old projects. Audition
   blind at equal loudness with the same DI before naming any model
   after a physical reference.
