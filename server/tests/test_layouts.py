"""Homes of other shapes than the two-room flat: a room scanned by turning on
the spot, an L-shaped room, a room with a slanted wall, two rooms on a narrow
corridor, and a small flat with a toilet.
Each is recorded, mapped and drawn like a real scan; the plan must show the
true rooms and wall lengths."""
from functools import lru_cache

import numpy as np
import pytest

import synthetic as syn
from maketto_server import plan, slam, tsdf

H = syn.HEIGHT


class Home(syn.Flat):
    def __init__(self, build):
        self.build = lambda: build(self)
        super().__init__()


def slab(f, x0, z0, x1, z1):
    f.rect([x0, 0, z0], [x1 - x0, 0, 0], [0, 0, z1 - z0], "wood")
    f.rect([x0, H, z0], [x1 - x0, 0, 0], [0, 0, z1 - z0], "blank")


def spin(cx, cz, r, turns, n, start=0.0):
    """Turn round the point (cx, cz), `r` metres behind it, looking across it
    at the room and a little up and down."""
    a = start + np.linspace(0, 2 * np.pi * turns, n)
    return [([cx - r * np.cos(x), 1.4 + .08 * np.sin(i / 3), cz - r * np.sin(x)],
             [cx + 3 * np.cos(x), 1.35 + .45 * np.sin(i / 4), cz + 3 * np.sin(x)]) for i, x in enumerate(a)]


def glide(points, n):
    """Walk through (position, where the phone looks) one after the other."""
    pts = [np.concatenate([np.array(p, float), np.array(t, float)]) for p, t in points]
    out = []
    for s in np.linspace(0, len(pts) - 1, n):
        i = min(int(s), len(pts) - 2)
        q = pts[i] * (1 - s + i) + pts[i + 1] * (s - i)
        out.append((q[:3], q[3:]))
    return out


# --- L-shaped room with a door into a hallway nobody walks into ---------------
def build_L(f):
    slab(f, 0, 0, 6, 3)
    slab(f, 0, 3, 3.5, 5)
    f.wall([0, 0, 0], [6, 0, 0], hole=(2.0, 0.9, 1.6, 1.2), posters=1)
    f.wall([6, 0, 0], [0, 0, 3], posters=1)
    f.wall([3.5, 0, 3], [2.5, 0, 0], posters=1)
    f.wall([3.5, 0, 3], [0, 0, 2], posters=1)
    f.wall([0, 0, 5], [3.5, 0, 0], posters=2)
    f.wall([0, 0, 0], [0, 0, 5], hole=(3.6, 0, 0.9, 2.1), posters=1)
    f.rect([-1.5, 0, 2.5], [1.5, 0, 0], [0, 0, 3], "wood")          # hallway floor
    f.wall([-1.5, 0, 2.5], [0, 0, 3], posters=1)                    # hallway far wall
    f.box([4.2, 0, 0.3], [1.6, 0.8, 0.8])
    f.box([0.4, 0, 0.5], [0.9, 0.45, 0.5])
    f.box([1.0, 0, 4.4], [1.8, 1.9, 0.55])


def path_L():
    p = spin(2.0, 1.6, .6, 1.1, 80)
    p += glide([p[-1], ([3.4, 1.4, 1.5], [6, 1.3, 1.6]), ([4.6, 1.4, 1.5], [7, 1.3, 1.5])], 20)
    p += spin(4.7, 1.5, .5, 1.05, 60)
    p += glide([p[-1], ([3.0, 1.4, 1.8], [1.5, 1.3, 4.5]), ([1.8, 1.4, 3.2], [1.6, 1.3, 6])], 25)
    p += spin(1.75, 3.9, .45, 1.05, 55, 1.5)
    p += glide([p[-1], ([1.9, 1.4, 2.6], [2.5, 1.3, 0]), ([2.0, 1.4, 1.8], [4.5, 1.35, 1.0])], 25)
    return p


# --- two rooms on a 1.3 m corridor ---------------------------------------------
def build_corridor(f):
    slab(f, 0, 0, 4, 3.5)
    slab(f, 4.1, 0, 8.1, 3.5)
    slab(f, 0, 3.6, 8.1, 4.9)
    f.wall([0, 0, 0], [4, 0, 0], hole=(1.2, 0.9, 1.5, 1.2), posters=1)
    f.wall([0, 0, 0], [0, 0, 3.5], posters=2)
    f.wall([4, 0, 0], [0, 0, 3.5], posters=1)
    f.wall([0, 0, 3.5], [4, 0, 0], hole=(1.5, 0, 0.9, 2.1), posters=1)
    f.wall([0, 0, 3.6], [4, 0, 0], hole=(1.5, 0, 0.9, 2.1), posters=1)
    f.wall([4.1, 0, 0], [4, 0, 0], posters=2)
    f.wall([4.1, 0, 0], [0, 0, 3.5], posters=1)
    f.wall([8.1, 0, 0], [0, 0, 3.5], posters=1)
    f.wall([4.1, 0, 3.5], [4, 0, 0], hole=(1.5, 0, 0.9, 2.1), posters=1)
    f.wall([4.1, 0, 3.6], [4, 0, 0], hole=(1.5, 0, 0.9, 2.1), posters=1)
    f.rect([4, 0, 3.6], [0.1, 0, 0], [0, H, 0], "blank")
    f.wall([0, 0, 4.9], [8.1, 0, 0], posters=3)
    f.wall([0, 0, 3.6], [0, 0, 1.3], posters=0)
    f.wall([8.1, 0, 3.6], [0, 0, 1.3], posters=0)
    for x in (1.5, 2.4, 5.6, 6.5):                                  # door reveals
        f.rect([x, 0, 3.5], [0, 0, 0.1], [0, 2.1, 0], "blank")
    f.box([2.6, 0, 0.3], [1.2, 0.75, 0.7])
    f.box([6.9, 0, 0.3], [1.0, 2.0, 0.6])
    f.box([4.5, 0, 2.3], [0.9, 0.5, 0.9])


def path_corridor():
    p = spin(2.0, 1.7, .6, 1.1, 75)
    p += glide([p[-1], ([1.95, 1.4, 2.4], [1.95, 1.3, 6]), ([1.95, 1.4, 3.55], [2.2, 1.3, 7]),
                ([2.2, 1.4, 4.25], [6, 1.3, 4.3]), ([4.0, 1.4, 4.25], [8, 1.3, 4.25]),
                ([5.7, 1.4, 4.25], [6.2, 1.3, 2.0]), ([6.05, 1.4, 3.55], [6.1, 1.3, 0]),
                ([6.1, 1.4, 2.4], [6.1, 1.3, 0])], 75)
    p += spin(6.1, 1.7, .6, 1.1, 75, -1.6)
    p += glide([p[-1], ([6.05, 1.4, 2.4], [6.0, 1.3, 6]), ([6.05, 1.4, 3.55], [5.5, 1.3, 7]),
                ([5.6, 1.4, 4.25], [2, 1.3, 4.3]), ([3.5, 1.4, 4.25], [0, 1.3, 4.25]),
                ([2.3, 1.4, 4.25], [1.9, 1.3, 2.0]), ([1.95, 1.4, 3.55], [1.9, 1.3, 0]),
                ([1.95, 1.4, 2.4], [2.6, 1.3, 0])], 75)
    return p


# --- room with one wall at 45 degrees -------------------------------------------
def build_slant(f):
    slab(f, 0, 0, 5, 4.5)
    f.wall([0, 0, 0], [5, 0, 0], hole=(1.6, 0.9, 1.5, 1.2), posters=1)
    f.wall([5, 0, 0], [0, 0, 3], posters=1)
    f.wall([5, 0, 3], [-1.5, 0, 1.5], posters=1)
    f.wall([0, 0, 4.5], [3.5, 0, 0], posters=2)
    f.wall([0, 0, 0], [0, 0, 4.5], posters=2)
    f.box([0.4, 0, 3.3], [1.6, 0.75, 0.8])
    f.box([3.6, 0, 0.3], [1.0, 0.45, 0.6])


def path_slant():
    p = spin(2.3, 2.1, .7, 1.1, 110)
    p += glide([p[-1], ([3.0, 1.4, 2.4], [5, 1.3, 4.5]), ([2.6, 1.4, 2.6], [1, 1.3, 5])], 25)
    p += spin(2.5, 2.4, .4, 1.05, 70, 2.0)
    return p


# --- small flat: 1.1 m corridor, doors 15 cm from a corner, a toilet at its end --
def build_small(f):
    slab(f, 0, 0, 3.5, 3)                                           # first room
    slab(f, 3.6, 0, 6, 3)                                           # second room
    slab(f, 0, 3.1, 6, 4.2)                                         # corridor
    slab(f, 6.1, 2.8, 7.9, 4.2)                                     # toilet
    f.wall([0, 0, 0], [3.5, 0, 0], hole=(1.0, 0.9, 1.4, 1.2), posters=1)
    f.wall([0, 0, 0], [0, 0, 3], posters=2)
    f.wall([3.5, 0, 0], [0, 0, 3], posters=1)
    f.wall([0, 0, 3], [3.5, 0, 0], hole=(0.15, 0, 0.9, 2.1), posters=1)
    f.wall([0, 0, 3.1], [3.5, 0, 0], hole=(0.15, 0, 0.9, 2.1), posters=1)
    f.wall([3.6, 0, 0], [2.4, 0, 0], posters=2)
    f.wall([3.6, 0, 0], [0, 0, 3], posters=1)
    f.wall([6, 0, 0], [0, 0, 3], posters=1)
    f.wall([3.6, 0, 3], [2.4, 0, 0], hole=(1.3, 0, 0.9, 2.1), posters=0)
    f.wall([3.6, 0, 3.1], [2.4, 0, 0], hole=(1.3, 0, 0.9, 2.1), posters=0)
    f.rect([3.5, 0, 3.1], [0.1, 0, 0], [0, H, 0], "blank")
    f.wall([0, 0, 4.2], [6, 0, 0], posters=3)
    f.wall([0, 0, 3.1], [0, 0, 1.1], posters=0)
    f.wall([6, 0, 3.1], [0, 0, 1.1], hole=(0.15, 0, 0.8, 2.0), posters=0)
    f.wall([6.1, 0, 2.8], [0, 0, 1.4], hole=(0.45, 0, 0.8, 2.0), posters=0)
    f.wall([6.1, 0, 2.8], [1.8, 0, 0], posters=1)
    f.wall([7.9, 0, 2.8], [0, 0, 1.4], posters=1)
    f.wall([6.1, 0, 4.2], [1.8, 0, 0], posters=1)
    for x in (0.15, 1.05, 4.9, 5.8):                                # door reveals of the rooms
        f.rect([x, 0, 3.0], [0, 0, 0.1], [0, 2.1, 0], "blank")
    for z in (3.25, 4.05):                                          # and of the toilet
        f.rect([6, 0, z], [0.1, 0, 0], [0, 2.0, 0], "blank")
    f.box([2.2, 0, 0.3], [1.1, 0.75, 0.7])
    f.box([3.9, 0, 0.3], [0.9, 2.0, 0.6])                           # a wardrobe that hides its corner
    f.box([7.3, 0, 2.9], [0.5, 0.45, 0.6])


def nod(cx, cz, r, turns, n, start=0.0):
    """Turn on the spot in a tiny room, tilting far up and down."""
    a = start + np.linspace(0, 2 * np.pi * turns, n)
    return [([cx - r * np.cos(x), 1.4, cz - r * np.sin(x)],
             [cx + 1.2 * np.cos(x), 1.35 + 1.1 * np.sin(i / 2.5), cz + 1.2 * np.sin(x)]) for i, x in enumerate(a)]


def path_small():
    p = spin(1.9, 1.5, .6, 1.1, 70)
    p += glide([p[-1], ([0.9, 1.4, 2.2], [0.6, 1.3, 6]), ([0.6, 1.4, 3.05], [1.2, 1.3, 6]),
                ([0.8, 1.4, 3.65], [5, 1.3, 3.65]), ([2.5, 1.4, 3.65], [6, 1.5, 3.65]),
                ([4.4, 1.4, 3.65], [8, 1.3, 3.6]), ([5.3, 1.4, 3.6], [5.35, 1.3, 0]),
                ([5.35, 1.4, 3.05], [5.3, 1.3, 0]), ([5.2, 1.4, 2.2], [4.8, 1.3, 0])], 80)
    p += spin(4.8, 1.5, .5, 1.1, 65, -1.6)
    p += glide([p[-1], ([5.3, 1.4, 2.3], [5.35, 1.3, 6]), ([5.35, 1.4, 3.05], [5.6, 1.3, 6]),
                ([5.2, 1.4, 3.65], [8, 1.3, 3.65]), ([5.9, 1.4, 3.65], [9, 1.3, 3.6]),
                ([6.6, 1.4, 3.6], [9, 1.3, 3.5])], 45)
    p += nod(7.0, 3.5, .2, 1.15, 60)
    p += glide([p[-1], ([6.6, 1.4, 3.6], [3, 1.3, 3.65]), ([5.5, 1.4, 3.65], [0, 1.5, 3.65]),
                ([3.0, 1.4, 3.65], [0, 1.3, 3.65]), ([1.2, 1.4, 3.65], [0.6, 1.3, 1.0]),
                ([0.6, 1.4, 3.05], [1.5, 1.3, 0]), ([1.2, 1.4, 2.2], [2.5, 1.3, 0])], 70)
    return p


# --- one room, scanned the way most people do it: standing in the middle and
# --- turning round with the phone held out in front -----------------------------
def build_spot(f):
    slab(f, 0, 0, 5, 4)
    f.wall([0, 0, 0], [5, 0, 0], hole=(1.8, 0.9, 1.4, 1.2), posters=1)
    f.wall([5, 0, 0], [0, 0, 4], posters=1)
    f.wall([0, 0, 4], [5, 0, 0], posters=2)
    f.wall([0, 0, 0], [0, 0, 4], posters=1)
    f.box([3.4, 0, 3.1], [1.4, 0.75, 0.8])
    f.box([0.3, 0, 0.4], [0.9, 0.45, 0.6])


def path_spot():
    """The phone 40 cm ahead of the turning body: it never sees where it has
    been. (`spin` with a positive radius looks across the turning centre.)"""
    return spin(2.5, 2.0, -.4, 2.1, 150)


# name: (home, walk, true wall lengths of every room, true floor areas)
CASES = {
    "spot": (build_spot, path_spot, [[5, 4] * 2], [20.0]),
    "L": (build_L, path_L, [[6, 3, 2.5, 2, 3.5, 5]], [25.0]),
    "slant": (build_slant, path_slant, [[5, 3, 1.5 * 2 ** .5, 3.5, 4.5]], [21.375]),
    "corridor": (build_corridor, path_corridor, [[4, 3.5] * 2, [4, 3.5] * 2, [8.1, 1.3] * 2], [14.0, 14.0, 10.53]),
    "small": (build_small, path_small, [[3.5, 3] * 2, [2.4, 3] * 2, [6, 1.1] * 2, [1.8, 1.4] * 2],
              [10.5, 7.2, 6.6, 2.52]),
}


@lru_cache(None)
def scanned(name):
    """(SLAM path error in metres, the rooms of the plan)"""
    build, path, _, _ = CASES[name]
    P = np.array([np.concatenate([np.array(p, float), np.array(t, float)]) for p, t in path()])
    k = np.ones(5) / 5                                  # hand shake is smooth
    P = np.stack([np.convolve(np.pad(c, 2, mode="edge"), k, "valid") for c in P.T], 1)
    true = [syn.look(q[:3], q[3:]) for q in P]
    frames = syn.render(Home(build), true, syn.drift(true, np.random.default_rng(1)), 1)
    m = slam.run(frames)
    world = np.array([syn.FLAT_TO_WORLD @ p for p in true])[:, :3, 3]
    error = slam.ate_rmse(np.array([p[:3, 3] for _, p in m.trajectory]), world)
    p = plan.extract(tsdf.fuse(m.keyframes, m.poses), m.keyframes, m.poses)
    return error, plan.to_room_models(p)


def sides(room):
    return [float(np.hypot(w["end"]["x"] - w["start"]["x"], w["end"]["z"] - w["start"]["z"])) for w in room["walls"]]


@pytest.mark.parametrize("name", list(CASES))
def test_plan_shows_the_true_rooms(name):
    error, rooms = scanned(name)
    assert error < .02
    left = list(zip(CASES[name][2], CASES[name][3]))
    assert len(rooms) == len(left)
    for room in rooms:
        have = sorted(sides(room))
        k = next((i for i, (w, _) in enumerate(left) if len(w) == len(have) and np.allclose(have, sorted(w), atol=.03)),
                 None)
        assert k is not None, f"no true room has the sides {np.round(have, 2)}"
        assert abs(plan.area(room) - left.pop(k)[1]) < .25


def test_doors_seen_from_the_corridor_are_doors():
    """In a narrow corridor no depth ray passes the foot of a doorway; it must
    still come out as a door, not as a window."""
    _, rooms = scanned("corridor")
    corridor = max(rooms, key=lambda r: max(sides(r)))
    assert sorted(o["type"] for o in corridor["openings"]) == ["door", "door"]
    for o in corridor["openings"]:
        assert abs(o["width"] - .9) < .05 and abs(o["height"] - 2.1) < .1 and "sillHeight" not in o
    others = [sorted(o["type"] for o in r["openings"]) for r in rooms if r is not corridor]
    assert sorted(others) == [["door"], ["door", "window"]]


def test_doors_keep_their_width_in_a_small_flat():
    """Doors 15 cm from a corner, looked at along a 1.1 m corridor: rays alone
    made them up to 40 cm too narrow. Every doorway is seen from both its sides."""
    _, rooms = scanned("small")
    doors = sorted(o["width"] for r in rooms for o in r["openings"] if o["type"] == "door")
    assert len(doors) == 6 and np.allclose(doors, [.8, .8, .9, .9, .9, .9], atol=.06)
    assert sum(o["type"] == "window" for r in rooms for o in r["openings"]) == 1
