#!/usr/bin/env python3
"""Writes tests/fixtures/shallot.stl, the example model of the README: a bulb with a leaning stem."""
import math, pathlib, struct

# height and radius in millimetres; smooth curves are drawn through these
PROFILE = [(0, 13), (3, 18.5), (8, 23.5), (15, 26), (22, 25), (29, 20.5), (35, 14), (41, 8.6), (47, 6), (53, 5.2), (58, 5)]
AROUND, STEPS = 120, 8


def smooth(points):
    """Catmull-Rom curve through the points."""
    p = [points[0], *points, points[-1]]
    for i in range(1, len(p) - 2):
        for k in range(STEPS):
            t = k / STEPS
            yield tuple(0.5 * (2 * b + (c - a) * t + (2 * a - 5 * b + 4 * c - d) * t * t + (3 * b - a - 3 * c + d) * t ** 3)
                        for a, b, c, d in zip(p[i - 1], p[i], p[i + 1], p[i + 2]))
    yield points[-1]


def ring(z, r):
    lean = 7 * max(0, (z - 26) / 32) ** 2
    ribs = 0.35 * min(1, r / 20)
    return [(lean + (r + ribs * math.cos(12 * a)) * math.cos(a), (r + ribs * math.cos(12 * a)) * math.sin(a), z)
            for a in (2 * math.pi * i / AROUND for i in range(AROUND))]


rings = [ring(z, r) for z, r in smooth(PROFILE)]
faces = []
for low, high in zip(rings, rings[1:]):
    for i in range(AROUND):
        j = (i + 1) % AROUND
        faces += [(low[i], low[j], high[j]), (low[i], high[j], high[i])]
for points, up in ((rings[0], False), (rings[-1], True)):
    centre = tuple(sum(c) / AROUND for c in zip(*points))
    for i in range(AROUND):
        a, b = points[i], points[(i + 1) % AROUND]
        faces.append((centre, a, b) if up else (centre, b, a))
out = pathlib.Path(__file__).resolve().parents[1] / "tests/fixtures/shallot.stl"
with open(out, "wb") as f:
    f.write(b"shallot".ljust(80, b"\0") + struct.pack("<I", len(faces)))
    for face in faces: f.write(struct.pack("<12fH", 0, 0, 0, *[c for p in face for c in p], 0))
print(out, len(faces), "triangles")
