"""Generate Nightshift with python3 machines/fm86/tools/nightshift.py.

No input cartridges are required. Arguments after the script name select
individual voices. Use --check to verify the committed bank without writing.
"""
import json
from pathlib import Path
import sys

from design import MACHINE, op, voice

BANK = Path(MACHINE) / "presets" / "nightshift"
MODERN, DX7, II = range(3)
patches = {}


def patch(name, note, engine, algorithm, operators, **kwargs):
    assert len(operators) == 6 and name not in patches
    params = voice(algorithm, operators, **kwargs)
    params["engine"] = engine
    patches[name] = dict(slab="preset", schema=1, machine="fm86", note=note, params=params)


# Operator order is 1 through 6. Each envelope has four rates then four levels.
# Volumes target a -6 dBFS peak on the standard bench chord.
# Bass keys are centred around A2. A hard thumb and a much softer left-hand
# ghost should sound like two articulations of the same string.
patch("thumbprint", "Slap bass. Play ghost notes below 60 and pop the octave above 110.",
      DX7, 16, [
          op(0.5, 99, (92, 40, 31, 77, 99, 81, 57, 0), 2, 2),
          op(0.5, 83, (97, 52, 33, 75, 99, 77, 43, 0), 4, 2),
          op(1, 91, (97, 51, 36, 76, 99, 73, 45, 0), 4, 1, -2),
          op(2, 83, (97, 62, 45, 78, 99, 58, 0, 0), 6, 3),
          op(4, 84, (99, 59, 55, 85, 99, 53, 0, 0), 6, 3),
          op(7.5, 85, (99, 76, 56, 84, 99, 45, 0, 0), 5, 3),
      ], volume=1.084, fb=6, peg=(87, 67, 54, 80, 52, 50, 50, 57))

patch("snapback", "Popped string and a tight palm mute. Leave a gap between sixteenths.",
      II, 5, [
          op(.5, 99, (96, 46, 37, 83, 99, 76, 0, 0), 2, 2),
          op(1, 82, (93, 52, 37, 74, 98, 71, 24, 0), 4, 3),
          op(1, 96, (99, 54, 45, 88, 98, 68, 0, 0), 3, 1, 1),
          op(1, 90, (99, 56, 47, 82, 98, 69, 0, 0), 5, 3),
          op(2, 96, (98, 61, 52, 81, 99, 61, 0, 0), 5, 3),
          op(5.5, 94, (99, 64, 59, 85, 99, 53, 0, 0), 6, 4),
      ], volume=0.832, fb=5, peg=(90, 60, 68, 73, 49, 50, 50, 60))

# The lower pair stays centred while the upper four operators articulate
# a vowel. The slow modulator climbs through the decay of the fast one.
patch("rip-current", "Vocal bass. Hold A2 for a beat, then strike the octave hard.",
      MODERN, 1, [
          op(.5, 97, (76, 35, 29, 68, 97, 80, 58, 0), 1, 2),
          op(.5, 79, (62, 44, 37, 64, 99, 67, 54, 0), 3, 2),
          op(.5, 99, (83, 38, 31, 68, 99, 83, 27, 0), 2, 1, 2),
          op(.51, 88, (80, 46, 30, 66, 98, 74, 67, 0), 2, 1, -3),
          op(1, 85, (94, 57, 32, 69, 97, 68, 79, 0), 4, 2),
          op(.5, 86, (31, 36, 34, 71, 97, 86, 33, 0), 4, 2, 2),
      ], volume=0.813, fb=5)

patch("night-busker", "Finger bass. Rounded fundamental, small fret buzz and a long sustain.",
      DX7, 7, [
          op(.5, 99, (77, 34, 29, 69, 99, 89, 73, 0), 2, 1),
          op(.5, 73, (82, 43, 33, 76, 97, 78, 65, 0), 4, 2),
          op(1, 91, (91, 48, 34, 70, 99, 76, 44, 0), 3, 1, -1),
          op(1, 77, (83, 47, 39, 67, 96, 74, 36, 0), 5, 2),
          op(3, 70, (92, 61, 43, 73, 98, 51, 0, 0), 4, 3),
          op(6.7, 73, (99, 73, 54, 77, 99, 53, 0, 0), 5, 3),
      ], volume=1.072, fb=6)

patch("body-double", "Hard dance bass. A clean low octave under a hollow, growling fifth.",
      MODERN, 3, [
          op(.5, 99, (93, 39, 32, 76, 99, 91, 76, 0), 1, 2),
          op(1, 79, (96, 51, 36, 82, 98, 75, 42, 0), 3, 2),
          op(2, 60, (88, 54, 38, 77, 93, 67, 18, 0), 5, 2),
          op(1, 95, (87, 43, 30, 78, 99, 87, 62, 0), 2, 1, -2),
          op(1.5, 89, (97, 48, 35, 74, 99, 82, 51, 0), 4, 1),
          op(1, 77, (72, 43, 29, 65, 97, 69, 64, 0), 3, 2, 3),
      ], volume=0.841, fb=6)

# Keys. Let the bell disappear into the body on long notes. Negative
# right-hand scaling on the hard tines keeps high chords playable.
patch("concierge", "Ballad piano. Soft ninths give a rounded reed. Lean into the top voice for a silver tine.",
      MODERN, 5, [
          op(1, 99, (93, 16, 20, 49, 99, 86, 0, 0), 2, 3, -2),
          op(1, 86, (90, 35, 24, 61, 99, 74, 34, 0), 6, 3),
          op(1, 94, (98, 25, 23, 55, 99, 81, 0, 0), 3, 3, 2),
          op(12, 69, (98, 46, 34, 72, 98, 55, 0, 0), 7, 3, 1, (52, 4, 33, 0, 1)),
          op(1, 92, (81, 20, 19, 51, 99, 84, 0, 0), 2, 3, 5),
          op(2, 65, (96, 38, 33, 53, 97, 80, 31, 0), 4, 3, -1),
      ], volume=0.733, fb=4, oks=0)

patch("strike-zone", "Hard fusion tines. Dig in above velocity 95 for a short metallic crack over a sustained bark.",
      DX7, 7, [
          op(1, 99, (98, 25, 21, 59, 99, 86, 13, 0), 3, 3, 1),
          op(1, 88, (94, 41, 28, 62, 99, 73, 38, 0), 6, 2),
          op(1, 95, (99, 39, 26, 63, 99, 76, 0, 0), 2, 3, -4),
          op(10, 71, (99, 51, 39, 67, 99, 55, 0, 0), 6, 3, 2, (51, 0, 36, 0, 0)),
          op(2, 73, (97, 47, 39, 68, 96, 67, 0, 0), 4, 2),
          op(3, 71, (99, 60, 40, 70, 99, 47, 0, 0), 6, 3),
      ], volume=0.851, fb=6)

patch("pearl-diver", "Wide beating tines. A pair of upper partials drifts above the body of a long chord.",
      II, 28, [
          op(1, 97, (93, 16, 17, 47, 98, 88, 0, 0), 2, 3, -3),
          op(1, 72, (96, 39, 29, 66, 99, 75, 35, 0), 5, 2),
          op(2, 91, (98, 32, 25, 51, 99, 72, 0, 0), 4, 3, 4),
          op(7, 76, (98, 41, 36, 69, 97, 55, 0, 0), 6, 3, -3, (49, 0, 28, 0, 0)),
          op(1, 69, (96, 53, 38, 61, 96, 73, 27, 0), 3, 3),
          op(1, 95, (78, 17, 18, 46, 98, 87, 0, 0), 2, 3, 5, ams=1),
      ], volume=0.684, fb=4, lfo=(31, 15, 0, 29, 0, 4), oks=0)

patch("low-light", "Mellow tremolo piano. Warm low mids for sparse voicings behind a singer.",
      MODERN, 3, [
          op(1, 99, (77, 21, 20, 50, 99, 88, 23, 0), 2, 2, 2, ams=2),
          op(1, 76, (89, 39, 28, 65, 99, 76, 48, 0), 4, 3, -1),
          op(3, 60, (88, 46, 37, 70, 96, 65, 0, 0), 6, 3),
          op(1, 92, (82, 20, 19, 49, 99, 86, 0, 0), 2, 2, -4, ams=2),
          op(2, 67, (95, 43, 31, 65, 98, 65, 44, 0), 5, 3),
          op(5, 58, (96, 57, 34, 76, 99, 59, 0, 0), 5, 3),
      ], volume=0.841, fb=3, lfo=(28, 9, 0, 62, 0, 4), oks=0)

patch("boardwalk", "Bright electric grand. Octave hammer, woody mids and a quick release for house stabs.",
      II, 26, [
          op(1, 99, (96, 32, 24, 67, 99, 84, 18, 0), 2, 3, -1),
          op(1, 96, (99, 43, 29, 71, 99, 74, 0, 0), 3, 2, 3),
          op(1, 89, (97, 40, 35, 73, 99, 68, 32, 0), 4, 3),
          op(2, 96, (98, 38, 29, 73, 99, 70, 0, 0), 3, 3, 2),
          op(1, 75, (94, 53, 33, 71, 97, 69, 26, 0), 5, 2),
          op(8, 67, (99, 69, 41, 78, 99, 43, 0, 0), 6, 3, 0, (59, 0, 27, 0, 0)),
      ], volume=0.851, fb=6)

# Bells and mallets. Scatter pitch ratios around the strike note while
# keeping one stable partial for playing chords.
patch("belfry", "Tubular bell. Play isolated notes around C4 for a long bronze tail.",
      DX7, 5, [
          op(1, 96, (99, 25, 16, 29, 98, 83, 0, 0), 1, 2, 1),
          op(2.42, 84, (99, 44, 26, 43, 98, 73, 21, 0), 4, 2),
          op(2.01, 93, (98, 21, 17, 29, 99, 80, 0, 0), 2, 2, -3),
          op(3.55, 80, (96, 42, 31, 45, 99, 67, 0, 0), 3, 3),
          op(2.51, 91, (97, 33, 22, 38, 98, 74, 0, 0), 2, 2, 3),
          op(5.1, 72, (99, 57, 34, 44, 99, 66, 0, 0), 5, 3, 2, (50, 0, 36, 0, 0)),
      ], volume=0.832, fb=4, oks=0)

patch("icicle", "Glass pluck. A brittle strike resolves to a pure octave. Try a dotted eighth echo.",
      II, 12, [
          op(1, 99, (99, 38, 31, 48, 99, 79, 0, 0), 2, 2),
          op(3.56, 81, (99, 44, 37, 54, 99, 65, 0, 0), 5, 2),
          op(2, 94, (96, 35, 29, 48, 99, 69, 0, 0), 3, 2, -4),
          op(5.1, 76, (99, 47, 35, 71, 98, 57, 0, 0), 4, 3),
          op(8.9, 69, (97, 61, 42, 69, 98, 51, 0, 0), 6, 3),
          op(1, 71, (89, 46, 34, 67, 99, 66, 0, 0), 5, 3),
      ], volume=0.750, fb=3)

patch("water-clock", "Bell flute. A breathy reed takes over from the struck glass while the key stays down.",
      MODERN, 2, [
          op(2.01, 93, (98, 42, 31, 48, 98, 69, 0, 0), 3, 2, -2),
          op(4.44, 81, (99, 53, 38, 56, 97, 49, 0, 0), 4, 2),
          op(1, 97, (47, 29, 22, 53, 99, 90, 75, 0), 2, 1, 1, ams=1),
          op(2, 70, (62, 33, 25, 52, 92, 82, 77, 0), 3, 3),
          op(1, 68, (54, 31, 28, 57, 98, 77, 66, 0), 2, 2, 2),
          op(5.45, 72, (91, 48, 36, 59, 97, 67, 26, 0), 4, 3),
      ], volume=1.230, fb=5, lfo=(36, 28, 12, 21, 0, 4), pms=2)

patch("rosewood", "Marimba. Hard notes expose the short, hollow fourth harmonic above a wooden knock.",
      MODERN, 28, [
          op(1, 99, (99, 50, 39, 62, 99, 73, 0, 0), 3, 3),
          op(3, 83, (99, 66, 53, 75, 99, 47, 0, 0), 4, 3),
          op(4, 88, (98, 62, 46, 70, 99, 55, 0, 0), 4, 3),
          op(5.22, 73, (99, 75, 53, 72, 98, 42, 0, 0), 6, 4),
          op(2, 70, (97, 69, 42, 71, 97, 49, 0, 0), 3, 2),
          op(1, 90, (95, 48, 34, 57, 98, 68, 0, 0), 2, 3, -2),
      ], volume=0.912, fb=5)

patch("blue-steel", "Vibraphone. A soft mallet gives way to slow motor tremolo. Let the chords overlap.",
      II, 29, [
          op(1, 98, (98, 29, 21, 40, 99, 78, 0, 0), 2, 2, 1, ams=2),
          op(1, 91, (89, 24, 21, 39, 98, 77, 0, 0), 2, 2, -3, ams=2),
          op(4, 89, (96, 40, 29, 48, 99, 57, 0, 0), 4, 2),
          op(2.08, 67, (99, 61, 44, 63, 99, 45, 0, 0), 6, 3),
          op(2, 84, (98, 42, 33, 54, 99, 62, 0, 0), 4, 2, 2),
          op(5, 64, (97, 59, 49, 63, 99, 53, 0, 0), 5, 2),
      ], volume=0.841, fb=2, lfo=(34, 14, 0, 78, 0, 4), oks=0)


# Brass, harmonica, organ and two slower ensembles.
patch("hot-section", "Brass section. Hit short chords hard for a double tongue.",
      DX7, 5, [
          op(1, 97, (75, 43, 40, 61, 99, 94, 90, 0), 2, 1, -5),
          op(1, 92, (70, 56, 38, 63, 99, 89, 84, 0), 4, 2),
          op(1, 96, (69, 49, 37, 58, 99, 95, 91, 0), 2, 1, 5),
          op(1, 89, (63, 57, 37, 63, 99, 86, 74, 0), 3, 2, 2),
          op(2, 88, (83, 47, 42, 59, 99, 86, 78, 0), 3, 1),
          op(1, 82, (76, 63, 39, 68, 99, 77, 61, 0), 5, 2),
      ], volume=0.646, fb=5, peg=(82, 65, 50, 70, 52, 50, 50, 46), oks=0)

patch("chromatic", "Harmonica. Lean into a high note and wait for the vibrato.",
      II, 3, [
          op(1, 99, (76, 43, 35, 63, 99, 93, 88, 0), 2, 2),
          op(2, 83, (71, 48, 30, 60, 99, 93, 83, 0), 3, 1),
          op(1, 74, (64, 42, 31, 60, 99, 84, 78, 0), 3, 1),
          op(2, 90, (65, 55, 37, 62, 99, 89, 84, 0), 3, 1, -3),
          op(1, 84, (65, 54, 35, 61, 99, 87, 74, 0), 4, 2),
          op(3.02, 72, (90, 54, 39, 67, 99, 65, 53, 0), 4, 2),
      ], volume=0.944, fb=5, lfo=(38, 27, 16, 0, 0, 4), pms=3)

patch("jetty", "Drawbar organ. A high percussion tab over a hollow lower manual.",
      MODERN, 32, [
          op(0.5, 97, (94, 60, 45, 70, 99, 98, 97, 0), 1),
          op(1, 96, (97, 60, 45, 71, 99, 98, 96, 0), 1, det=1),
          op(1.5, 89, (92, 60, 41, 72, 99, 97, 94, 0), 1, det=-2),
          op(2, 86, (94, 58, 40, 70, 99, 95, 93, 0), 2, det=3),
          op(3, 94, (99, 54, 43, 70, 99, 64, 0, 0), 4, 2),
          op(6, 81, (99, 74, 68, 73, 99, 54, 0, 0), 5, 2),
      ], volume=0.716, fb=4, oks=0)

patch("silver-screen", "String ensemble. Bow noise recedes as the octave swells.",
      II, 5, [
          op(1, 96, (49, 36, 24, 42, 99, 93, 88, 0), 2, 2, -6),
          op(1, 88, (59, 34, 24, 38, 99, 89, 83, 0), 3, 1, 1),
          op(1, 95, (46, 34, 23, 40, 99, 94, 90, 0), 2, 1, 6),
          op(1, 89, (42, 38, 27, 42, 99, 89, 81, 0), 3, 1, -1),
          op(2, 87, (42, 25, 30, 38, 84, 99, 90, 0), 2, 1, 3),
          op(1, 83, (76, 44, 24, 43, 99, 67, 84, 0), 3, 2),
      ], volume=0.750, fb=6, lfo=(32, 32, 9, 0, 0, 4), pms=2, oks=0)

patch("cirrus", "Air choir. Hold open voicings for a slow shift from oo to ah.",
      MODERN, 5, [
          op(1, 98, (44, 29, 21, 36, 99, 91, 85, 0), 2, 1, -4),
          op(2, 72, (43, 27, 22, 38, 66, 99, 79, 0), 2, 1),
          op(2, 90, (39, 24, 25, 35, 83, 99, 84, 0), 2, 1, 4, ams=2),
          op(1, 77, (46, 32, 24, 33, 99, 72, 91, 0), 3, 1),
          op(3, 83, (36, 29, 24, 37, 99, 78, 72, 0), 3, 1, -2, ams=2),
          op(1.01, 71, (48, 35, 27, 42, 99, 73, 60, 0), 3, 1),
      ], volume=1.122, fb=5, lfo=(10, 4, 0, 58, 0, 4), oks=0)


def main():
    check = "--check" in sys.argv
    names = [a for a in sys.argv[1:] if a != "--check"] or patches
    if not check:
        BANK.mkdir(exist_ok=True)
    for name in names:
        path = BANK / (name + ".preset")
        text = json.dumps(patches[name]) + "\n"
        if check:
            if path.read_text() != text:
                sys.exit(f"Regenerate {path}")
        else:
            path.write_text(text)


if __name__ == "__main__":
    main()
