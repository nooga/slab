"""Knuckle Run Quartet. Run from the repo with PYTHONPATH=tools."""

import json
import random
from pathlib import Path
from slabkit import Song, fx

here = Path(__file__).parent
original = json.loads((here / "knuckle_run.slab/project.json").read_text())
rng = random.Random(40471)
song = Song("Knuckle Run Quartet", bpm=146, key="E minor")
form = [
    ("Count it in", 4),
    ("Head", 8),
    ("Tines", 8),
    ("Blue Hour", 8),
    ("Knuckle Run", 12),
    ("Head out", 8),
    ("The tag", 4),
]
sections = [song.section(*item) for item in form]
room = song.bus(
    "Live room", fx=[fx("verb2", "velvet-room", mix=1, decay=1.18, predelay=0.021, damp=5500)]
)
rig = song.bus("Four tens", volume=0.70)
bass, ghost = [
    song.track(
        t["name"],
        "bass",
        t["instrument"].get("preset"),
        params=t["instrument"]["params"],
        volume=t["volume"],
        output=rig,
    )
    for t in original["tracks"]
]
g = song.track(
    "Blue Hour",
    "guitar",
    "blue-hour",
    volume=0.675,
    pan=-0.23,
    params={
        "gt-planes": 0.85,
        "gt-flex": 0.26,
        "gt-hand": 5,
        "gt-strum": 3.3,
        "gt-level": 0.53,
        "gt-soft": 1.23,
        "gt-tone": 3420,
        "gt-tpot": 0.89,
        "gt-vibdepth": 0.29,
        "gt-release": 0.088,
    },
    fx=[
        fx("comp2", "vocal-leveler", thresh=-20, atk=0.012, makeup=2),
        fx("amp2", "guitar-clean", gain=0.2, mid=0.61, treble=0.52, mic=0.37, level=-3),
        fx("eq2", hpf_on=1, hpf_hz=110, p1_hz=320, p1_db=-1.8),
    ],
)
r = song.track(
    "Harp 73",
    "rhodes",
    "stage/harp-73",
    volume=0.54,
    pan=0.24,
    fx=[
        fx("eq2", hpf_on=1, hpf_hz=125, p1_hz=340, p1_db=-1.7, p2_hz=2200, p2_db=1.5),
        fx("comp2", "gentle-glue", thresh=-18, makeup=2),
    ],
)
k = song.track(
    "Session Kit",
    "kit",
    "funk-dry",
    volume=0.86,
    params={
        "sk-ride-level": 0.39,
        "sk-ride-decay": 0.39,
        "sk-crash-level": 0.56,
        "sk-snare-tune": 2,
        "sk-kick-level": 0.91,
    },
    fx=[fx("comp2", "drum-bus", mix=0.48, makeup=2)],
)
for t, send in [(g, -13), (r, -17), (k, -17)]:
    t.send(room, send)
song.master(
    fx=[
        fx("comp2", "gentle-bus-glue", thresh=-16, ratio=1.6, atk=0.025, rel=0.11, makeup=1),
        fx("limiter2", gain=5.8, ceil=-1.5),
    ],
    subsonic=True,
)
clips = {}


def hit(t, m, x, key, length, v, late=0):
    a = next(a for a in reversed([0, 4, 12, 20, 28, 40, 48]) if a <= m)
    if (t, a) not in clips:
        clips[t, a] = t.clip(sections[[0, 4, 12, 20, 28, 40, 48].index(a)])
    c = clips[t, a]
    start = max(0, (m - a) * 4 + x + late)
    c.note(key, start, min(length, c.span - start - 0.002), min(127, v))
    return c


def expr(c, points, dim="pitch"):
    c.bend(points, notes=lambda n: n is c.notes[-1], dim=dim)


# Low to high rootless voicings. The guitar takes the upper three notes.
vo = {
    "e": [55, 59, 62, 66],
    "a": [55, 59, 61, 66],
    "c": [52, 59, 62, 67],
    "d": [54, 60, 64, 69],
    "b": [57, 63, 67, 74],
    "f": [57, 60, 64, 69],
    "g": [53, 59, 64, 69],
    "h": [56, 62, 67, 71],
    "s": [57, 62, 64, 69],
}
roots = dict(e=28, a=33, c=36, d=38, b=35, f=30, g=31, h=28, s=33)
head = "eeaaecfb"
changes = "eeee" + head + "cdbecdfb" + head + "eeadeaebeeeh" + head + "eabh"
assert len(changes) == 52


def stab(t, m, x, d, v, h=None):
    pitches = vo[h or changes[m]]
    if t is g:
        pitches = pitches[-3:]
    for i, key in enumerate(pitches):
        hit(t, m, x, key, d, v + rng.randint(-4, 4) + i, 0.015 + i * 0.007)


# The opening riff becomes the guitar head. Each repeat gets a different answer.
riff = [
    [
        (0, 64, 0.4),
        (0.73, 67, 0.23),
        (1, 69, 0.45),
        (1.72, 71, 0.52),
        (2.55, 74, 0.32),
        (3.25, 71, 0.63),
    ],
    [(0.5, 69, 0.26), (0.76, 67, 0.43), (1.54, 64, 0.62), (2.47, 62, 0.27), (2.71, 64, 0.95)],
    [
        (0, 69, 0.4),
        (0.73, 72, 0.25),
        (1, 73, 0.49),
        (1.74, 76, 0.54),
        (2.55, 79, 0.32),
        (3.26, 76, 0.5),
    ],
    [(0.26, 74, 0.23), (0.5, 73, 0.36), (1.2, 71, 0.32), (1.76, 69, 1.41)],
    [(0, 67, 0.42), (0.76, 69, 0.26), (1, 71, 0.42), (1.78, 74, 0.68), (2.78, 76, 0.74)],
    [(0.23, 79, 0.58), (1, 76, 0.35), (1.53, 74, 0.42), (2.23, 71, 0.51), (3.05, 67, 0.65)],
    [
        (0, 69, 0.52),
        (0.75, 72, 0.31),
        (1.26, 76, 0.42),
        (2, 72, 0.36),
        (2.5, 69, 0.44),
        (3, 66, 0.68),
    ],
    [
        (0, 63, 0.42),
        (0.76, 66, 0.32),
        (1.5, 69, 0.52),
        (2.28, 72, 0.36),
        (3, 71, 0.28),
        (3.5, 63, 0.34),
    ],
]
keys = [
    [(0, 76, 0.8), (1.52, 79, 0.38), (2, 83, 0.64), (3.24, 81, 0.26), (3.5, 79, 0.36)],
    [(0.04, 78, 0.58), (0.76, 76, 0.4), (1.51, 72, 0.67), (2.7, 69, 0.33), (3, 66, 0.54)],
    [
        (0.52, 71, 0.3),
        (0.8, 74, 0.17),
        (1, 75, 0.47),
        (1.68, 78, 0.28),
        (2, 81, 0.79),
        (3.3, 79, 0.33),
    ],
    [(0, 76, 1.3), (1.7, 71, 0.3), (2, 69, 0.25), (2.27, 67, 0.69), (3.46, 64, 0.24)],
    [
        (0.25, 67, 0.51),
        (1, 71, 0.31),
        (1.5, 74, 0.32),
        (1.83, 76, 0.32),
        (2.16, 79, 0.32),
        (2.5, 83, 1.12),
    ],
    [
        (0, 84, 0.37),
        (0.49, 81, 0.47),
        (1.24, 78, 0.22),
        (1.49, 76, 0.21),
        (1.74, 74, 0.25),
        (2, 72, 0.64),
        (3.24, 69, 0.4),
    ],
    [(0, 66, 0.64), (0.73, 69, 0.42), (1.52, 72, 0.42), (2.02, 76, 0.61), (3, 81, 0.68)],
    [
        (0, 79, 0.26),
        (0.33, 78, 0.29),
        (0.67, 75, 0.25),
        (1, 72, 0.82),
        (2.25, 69, 0.45),
        (3, 63, 0.25),
        (3.52, 62, 0.22),
    ],
]
solo = [
    [(0.26, 59, 0.18), (0.5, 62, 0.25), (0.74, 64, 0.83), (1.98, 67, 0.35), (2.49, 71, 1.26)],
    [(0.46, 69, 0.38), (0.8, 67, 0.64), (1.75, 64, 0.28), (2, 62, 0.37), (2.72, 59, 0.67)],
    [
        (0, 64, 0.27),
        (0.26, 67, 0.21),
        (0.49, 69, 0.5),
        (1.29, 72, 0.29),
        (1.57, 73, 0.66),
        (2.7, 76, 0.8),
    ],
    [(0, 79, 1.37), (1.5, 76, 0.25), (1.75, 74, 0.29), (2, 73, 0.41), (2.74, 69, 0.99)],
    [
        (0.01, 71, 0.25),
        (0.34, 74, 0.26),
        (0.68, 76, 0.26),
        (1, 79, 0.48),
        (1.77, 81, 1.4),
        (3.48, 79, 0.3),
    ],
    [(0, 76, 0.64), (0.75, 74, 0.2), (1, 71, 0.35), (1.47, 67, 0.35), (2.22, 64, 1.25)],
    [
        (0, 66, 0.29),
        (0.29, 69, 0.29),
        (0.61, 72, 0.35),
        (1, 76, 0.91),
        (2.44, 74, 0.4),
        (3.02, 72, 0.71),
    ],
    [
        (0, 71, 0.29),
        (0.5, 69, 0.4),
        (1, 67, 0.31),
        (1.53, 63, 0.37),
        (2, 59, 0.42),
        (2.69, 57, 0.2),
        (3, 54, 0.36),
    ],
]


def phrase(t, m, notes, velocity):
    for x, key, d in notes:
        c = hit(
            t,
            m,
            x,
            key,
            d,
            velocity + rng.randint(-8, 6) - (7 if d < 0.3 else 0),
            rng.uniform(0.003, 0.027),
        )
        if t is g and d > 0.8:
            expr(c, [(0, 0), (0.27, 0.01), (d - 0.05, 0.65)], "slide")
        if t is g and (m, key) in [(20, 64), (23, 79), (25, 64), (44, 76)]:
            expr(c, [(0, -0.8), (0.11, -0.15), (0.18, 0)])
        if m == 24 and key == 81:
            expr(c, [(0, 0), (0.14, 0.08), (0.44, 1.97), (1.01, 1.9), (1.31, 0.1)])


for m in range(52):
    h = changes[m]
    cut = m in [3, 11, 19, 27, 35, 39, 47]
    if m < 4:
        stab(r, m, 0.02 if m == 0 else 0.76, 1.18, 80)
        stab(r, m, 2.52, 0.34, 87, "a")
        if m == 2:
            phrase(g, m, [(1.5, 59, 0.19), (1.75, 62, 0.24), (2, 64, 0.51), (3.01, 67, 0.45)], 88)
        if m == 3:
            phrase(g, m, [(2.54, 59, 0.21), (2.78, 62, 0.32), (3.4, 63, 0.35)], 91)
    elif m < 12 or 40 <= m < 48:
        i = m - 4 if m < 12 else m - 40
        phrase(g, m, riff[i], 95)
        if m >= 40 and i in (0, 2, 4, 7):
            phrase(r, m, [(x, p + 12, d) for x, p, d in riff[i]], 82)
        for x, d in (
            [(0.45, 0.32), (2.25, 0.23), (3.48, 0.29)]
            if not i % 2
            else [(0, 0.75), (1.28, 0.26), (2.78, 0.65)]
        ):
            stab(r, m, x, d, 73 if m < 40 else 78)
    elif m < 20:
        phrase(r, m, keys[m - 12], 102)
        for x in [0.72, 2.5, 3.55] if m % 2 else [0, 1.73, 2.96]:
            stab(g, m, x, 0.29, 79)
    elif m < 28:
        phrase(g, m, solo[m - 20], 98)
        for x, d in (
            [(0.51, 1.16), (2.76, 0.39)] if m % 2 else [(0, 0.51), (1.77, 0.38), (3.23, 0.51)]
        ):
            stab(r, m, x, d, 71)
    elif m < 40:
        # Keep the triplet climb exposed and answer the bass in the gaps.
        if m in [28, 30, 32, 34, 36, 38]:
            stab(r, m, 0, 0.62, 74)
        if m in [29, 31, 33, 37]:
            stab(g, m, 1.73, 0.26, 83)
            stab(r, m, 2.52, 0.32, 71)
        if m in [34, 39]:
            stab(g, m, 3, 0.54, 90, h)
    else:
        for x in [0, 1.73, 2.55] if m < 50 else [0, 0.78, 1.5] if m == 50 else [0]:
            for t in (g, r):
                stab(t, m, x, 2.64 if m == 51 else 0.35, 94)
    if not 28 <= m < 40:
        root = roots[h]
        if m == 0:
            line = []
        elif m >= 48:
            line = (
                [(0, 0, 2.7, 117)]
                if m == 51
                else [
                    (0, 0, 0.44, 115),
                    (0.78, 12, 0.3, 110),
                    (1.5, 0, 0.37, 116),
                ]
                if m == 50
                else [
                    (0, 0, 0.55, 115),
                    (0.5, 12, 0.25, 110),
                    (1.72, 0, 0.4, 119),
                    (2.5, 12, 0.27, 112),
                    (3.5, 7, 0.33, 82),
                ]
            )
        else:
            nxt = roots[changes[m + 1]]
            if 12 <= m < 20:
                line = [
                    (0, 0, 1.2, 93),
                    (1.5, 7, 0.4, 77),
                    (2.24, 12, 0.65, 95),
                    (3.5, nxt - root - 1, 0.39, 77),
                ]
            elif m % 2:
                line = [
                    (0, 0, 0.68, 113),
                    (0.82, 7, 0.21, 75),
                    (1.48, 12, 0.35, 108),
                    (2, 0, 0.45, 94),
                    (2.76, 10, 0.26, 84),
                    (3.52, nxt - root - 1, 0.36, 78),
                ]
            else:
                line = [
                    (0, 0, 0.45, 115),
                    (0.48, 12, 0.21, 110),
                    (1.26, 3 if h == "e" else 7, 0.23, 78),
                    (1.51, 5, 0.31, 87),
                    (2, 0, 0.52, 107),
                    (2.77, 7, 0.25, 75),
                    (3.25, 12, 0.38, 111),
                ]
            if cut:
                line = line[:3]
        for x, i, d, v in line:
            hit(bass, m, x, root + i, d, v)
        if 1 <= m < 50:
            for x in [0.73, 1.99] if cut else [0.28, 1.15, 3.01]:
                hit(ghost, m, x, root + 7, 0.075, rng.randint(48, 76))

    def drum(x, key, v):
        hit(
            k,
            m,
            x,
            key,
            0.15,
            v + rng.randint(-3, 3),
            rng.uniform(0.001, 0.012) + (0.023 if key == 38 else 0),
        )

    if m == 51:
        drum(0, 36, 116)
        drum(0, 49, 102)
        continue
    if m == 0:
        for x in (0, 1, 2, 3, 3.5):
            drum(x, 44, 74)
        continue
    ride = 12 <= m < 20 or 40 <= m < 48
    for i in range(8):
        if cut and i >= 5 or m == 50 and i >= 4:
            break
        drum(
            i * 0.5,
            (51 if i % 2 == 0 or i == 5 else 44) if ride else 46 if i == 7 and m % 2 else 42,
            [83, 54, 67, 51, 80, 54, 65, 57][i],
        )
        if i in (2, 6) and m % 3 == 1:
            drum(i * 0.5 + 0.27, 42, 38)
    for x in [0, 0.75, 1.5] if m == 50 else [0, 1.5, 2.75] if m % 2 else [0, 0.75, 2, 3.25]:
        if not cut or x < 2:
            drum(x, 36, 111 if x == 0 else 96)
    for x in [1, 3]:
        if (cut or m == 50) and x == 3:
            continue
        drum(x, 37 if m in [1, 2, 28, 29] else 38, 102 if x == 1 else 108)
    if m % 2 and not cut:
        drum(2.26, 38, 44)
    if m in [4, 12, 20, 30, 40, 48]:
        drum(0, 49, 86)
    if m in (11, 27):
        for i, key in enumerate([38, 45, 41]):
            drum(2.5 + i * 0.33, key, 88 + i * 6)
    elif cut and m not in (35, 39):
        for i, key in enumerate(([38, 38, 48, 45, 41, 38] if m % 3 else [38, 48, 45, 38, 41, 41])):
            drum(2.5 + 0.25 * i, key, 67 + i * 7)
    if m == 39:
        drum(3, 36, 114)
        drum(3, 49, 83)
# The original MIDI, including pitch curves and ghost timing, stays intact.
path = here / "knuckle_run_quartet.slab"
song.save(str(path))
doc = json.loads((path / "project.json").read_text())
doc["tracks"][1]["effects"] = original["master"]["effects"][:4]
for track, source in zip(doc["tracks"][2:4], original["tracks"]):
    track["clips"] += [dict(c, start=c["start"] + 112) for c in source["clips"]]
    track["clips"].sort(key=lambda c: c["start"])
(path / "project.json").write_text(json.dumps(doc) + "\n")
