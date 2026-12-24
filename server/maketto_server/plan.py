"""From the fused map to a measured floor plan.

1. floor and ceiling heights (lower than 2.2 m a ceiling counts only once a
   square metre of it was seen: door heads are not one), dominant wall direction
2. wall planes by RANSAC on near-vertical surface points; near-square ones are
   snapped to 90 degrees; their common direction is then put right from where
   the wall points lie, and the planes are found again
3. rooms: connected free space once wall lines (doorways included) are drawn in.
   Where the phone itself was counts as free: someone turning on the spot never
   looks at the place they stand on. A wall line is not drawn past an end
   that is a corner sticking out into the room, or it would cut the inner
   corner off an L-shaped room
4. each room outline is rebuilt from the wall planes, so its sides are the
   face-to-face lengths a tape measure gives; a side with no wall plane is put
   on the surface the map itself holds there; a corner nobody saw (behind
   furniture) is put where the walls on its two sides meet
5. doors and windows: places on a wall that depth rays pass through; a hole
   whose foot the map saw open is a door, and a door's width is read off the
   map, because slanting rays stop at the reveal and make it look narrower"""
import json
import uuid
from dataclasses import dataclass, field

import cv2
import numpy as np

from . import geometry as geo

SNAP = np.radians(8)
# The map weighs a reading by how sure it is (tsdf.py): one from 1 m counts 1,
# one from 3 m under a tenth. A wall seen only from across a large room gathers
# little, so the plan takes surface from 0.3 on: a handful of readings from 3 m.
SEEN = 0.3


@dataclass
class Line:
    """Wall face: points p with n.p = d; n points into the room (floor x, z)."""
    n: np.ndarray
    d: float
    spans: list              # [(from, to)] along `along`

    @property
    def along(self):
        return np.array([-self.n[1], self.n[0]])


@dataclass
class Plan:
    rooms: list                      # [{"corners": Nx2, "openings": [...]}]
    floor: float
    ceiling: float
    angle: float                     # dominant wall direction, radians
    lines: list = field(default_factory=list)
    ceiling_seen: bool = True        # False: 2.5 m is assumed


def _peak(values, weights_from, lowest):
    """Height of the lowest (or highest) strong peak."""
    if len(values) < 200:
        return None
    lo = values.min() - .05
    hist = np.bincount(((values - lo) / 0.02).astype(int)).astype(float)
    hist = np.convolve(hist, [1, 1, 1], "same")
    strong = np.flatnonzero(hist > weights_from * hist.max())
    k = strong[0] if lowest else strong[-1]
    while 0 < k < len(hist) - 1:                     # climb to the local top
        step = np.argmax(hist[k - 1:k + 2]) - 1
        if step == 0:
            break
        k += step
    centre = lo + (k + .5) * 0.02
    return float(np.median(values[np.abs(values - centre) < 0.04]))


def heights(points, normals, cell=.03):
    """Floor and ceiling height; `cell`: the map's grid, one surface point per cell."""
    floor = _peak(points[normals[:, 1] > .9, 1], 0.3, True)
    if floor is None:
        raise ValueError("Zemin bulunamadı: tararken telefonu zemine de çevirin.")
    top = points[(normals[:, 1] < -.9) & (points[:, 1] > floor + 1.9), 1]
    ceiling = _peak(top, 0.3, False)
    # The heads of doorways, some 2.1 m up, face down too. Below 2.2 m a
    # ceiling is believed only once a square metre of it was seen.
    if ceiling is not None and ceiling - floor < 2.2 and (np.abs(top - ceiling) < .04).sum() * cell ** 2 < 1.0:
        ceiling = None
    return floor, ceiling


def dominant_angle(n):
    a = np.degrees(np.arctan2(n[:, 1], n[:, 0])) % 90
    hist = np.bincount((a * 2).astype(int) % 180, minlength=180).astype(float)
    hist = sum(np.roll(hist, k) for k in (-2, -1, 0, 1, 2))
    peak = (hist.argmax() + .5) / 2
    off = (a - peak + 45) % 90 - 45
    near = np.abs(off) < 5
    return float(np.radians(peak + off[near].mean()))


def straighten(points, normals, floor, lines, angle):
    """How far (radians) to turn `angle` so that the square walls lie along
    their own points. Surface normals give the wall direction only roughly, and
    in a narrow corridor they lean with the direction it was looked at from;
    where the points are does not. One common turn for all walls, each weighted
    by its length: the slope of a wall's points against its line."""
    use = (np.abs(normals[:, 1]) < .25) & (points[:, 1] > floor + .1)
    p = points[use][:, [0, 2]]
    n = normals[use][:, [0, 2]]
    n /= np.linalg.norm(n, axis=1, keepdims=True)
    num = den = 0.0
    for ln in lines:
        quarter = (np.arctan2(ln.n[1], ln.n[0]) - angle) / (np.pi / 2)
        if abs(quarter - round(quarter)) > 1e-3:     # slanted: fitted on its own
            continue
        on = (np.abs(p @ ln.n - ln.d) < .10) & (n @ ln.n > .85)
        along, across = p[on] @ ln.along, p[on] @ ln.n - ln.d
        for a, b in ln.spans:                        # each stretch on its own: another wall
            part = (along > a - .5) & (along < b + .5)   # further along may sit a few cm off
            if part.sum() < 200:
                continue
            s, r = along[part] - along[part].mean(), across[part]
            slope = (s * (r - r.mean())).sum() / (s * s).sum()
            rest = r - slope * s
            keep = np.abs(rest - np.median(rest)) < .03   # not the radiator or a picture
            s, r = s[keep] - s[keep].mean(), r[keep] - r[keep].mean()
            num, den = num + (s * r).sum(), den + (s * s).sum()
    return float(-num / den) if den > 0 else 0.0


def snap(n, angle, tolerance=SNAP):
    a = np.arctan2(n[1], n[0]) - angle
    square = np.round(a / (np.pi / 2)) * np.pi / 2
    if abs(a - square) < tolerance:
        a = square
    return np.array([np.cos(a + angle), np.sin(a + angle)])


def wall_lines(points, normals, floor, ceiling, angle, seed=0):
    rng = np.random.default_rng(seed)
    y = points[:, 1] - floor
    top = (ceiling - floor) if ceiling else 2.6
    use = (np.abs(normals[:, 1]) < .25) & (y > .1) & (y < top - .06)
    p, y = points[use][:, [0, 2]], y[use]
    n = normals[use][:, [0, 2]]
    n /= np.linalg.norm(n, axis=1, keepdims=True)
    high = top - .5                              # above doors and most furniture
    tall = ceiling is not None and (y > high).mean() > .05
    lines = []
    for _ in range(120):
        if len(p) < 150:
            break
        # High points first: furniture rarely gets there.
        w = np.where(y > high, 4.0, 1.0)
        best, best_score = None, 0
        for i in rng.choice(len(p), 60, p=w / w.sum()):
            m = snap(n[i], angle)
            d = m @ p[i]
            inl = (np.abs(p @ m - d) < .035) & (n @ m > .9)
            score = w[inl].sum()
            if score > best_score:
                best, best_score = (m, d, inl), score
        m, d, inl = best
        free = abs((np.arctan2(m[1], m[0]) - angle) / (np.pi / 2) % 1 - .5) < .499
        if free:                                 # slanted wall: fit the direction too
            q = p[inl]
            vec = np.linalg.svd(q - q.mean(0), full_matrices=False)[2][1]
            m = snap(vec * np.sign(vec @ m), angle)
        inl = (np.abs(p @ m - np.median(p[inl] @ m)) < .035) & (n @ m > .9)
        d = float(np.median(p[inl] @ m)) if inl.any() else d
        near = (np.abs(p @ m - d) < .07) & (n @ m > .85)
        s = p[inl] @ np.array([-m[1], m[0]])
        spans = _spans(s, y[inl], high, tall)
        if spans:
            lines.append(Line(m, d, spans))
        elif near.sum() < 150:
            break
        p, n, y = p[~near], n[~near], y[~near]
    return lines


def _spans(s, y, high, tall, step=.05):
    """Stretches of a line that really are wall, not furniture."""
    if not len(s):
        return []
    lo = s.min()
    k, r = ((s - lo) / step).astype(int), np.clip(y / .1, 0, 60).astype(int)
    grid = np.zeros((k.max() + 1, 61), bool)
    grid[k, r] = True
    wall = grid[:, int(high / .1):].sum(1) >= 2 if tall else grid.sum(1) >= 12
    wall = np.convolve(wall, np.ones(3), "same") >= 2
    runs, start = [], None
    for i, on in enumerate([*wall, False]):
        if on and start is None:
            start = i
        elif not on and start is not None:
            runs.append([lo + start * step, lo + i * step])
            start = None
    out = []
    for a, b in runs:
        if out and a - out[-1][1] < 1.3 and b - a > .1:     # a doorway up to the ceiling
            out[-1][1] = b
        elif b - a > .1:
            out.append([a, b])
    return [(a, b) for a, b in out if b - a > .3]


def rooms_mask(volume, lines, floor, ceiling, cameras):
    """Label image (x, z cells) of separate rooms."""
    top = ceiling or floor + 2.5
    y = volume.origin[1] + volume.voxel * np.arange(volume.sdf.shape[1])
    band = (y > floor + .3) & (y < top - .1)
    open_ = (volume.sdf[:, band] > .5) & (volume.weight[:, band] > 0)
    free = open_.sum(1) >= 5
    x0, z0 = volume.origin[0], volume.origin[2]
    img = free.astype(np.uint8)

    def cell(q):
        return tuple(int(round(v)) for v in ((q[1] - z0) / volume.voxel * 8, (q[0] - x0) / volume.voxel * 8))

    # No camera sees the place it is in: whoever scans by turning on the spot
    # leaves a hole in the seen floor right where they stood. Where the phone
    # was is empty too.
    for q in cameras[:, [0, 2]]:
        cv2.circle(img, cell(q), round(.2 / volume.voxel * 8), 1, -1, cv2.LINE_8, 3)

    def sticks_out(ln, u, way):
        """Whether the wall's end `u` is a corner that sticks out into the room
        (the inner corner of an L): the nearest wall crossing there faces the
        way this wall would go on, so going on would cut into the room."""
        step, nearest = ln.along * way, None
        for o in lines:
            k = o.n @ ln.along
            if o is ln or abs(k) < .5:
                continue
            at = (o.d - (o.n @ ln.n) * ln.d) / k          # where the two wall lines cross
            v = o.along @ (ln.n * ln.d + ln.along * at)
            ahead = (at - u) * way
            if -.08 <= ahead <= .15 and any(c - .3 <= v <= d + .3 for c, d in o.spans):
                if nearest is None or ahead < nearest[0]:
                    nearest = (ahead, o.n @ step > 0)
        return nearest is not None and nearest[1]
    for ln in lines:
        for a, b in ln.spans:
            for back in (.03, .06):                # just inside the wall
                base = ln.n * (ln.d - back)
                # 12 cm past each end closes the corner with the next wall. At
                # an inner corner (an L-shaped room) that end would cut into
                # the room instead, so there the line stops where the wall does.
                lo = a if sticks_out(ln, a, -1) else a - .12
                hi = b if sticks_out(ln, b, 1) else b + .12
                cv2.line(img, cell(base + ln.along * lo), cell(base + ln.along * hi), 0, 2, cv2.LINE_8, 3)
    img = cv2.morphologyEx(img, cv2.MORPH_OPEN, np.ones((5, 5), np.uint8))
    count, labels, stats, _ = cv2.connectedComponentsWithStats(img, connectivity=4)
    ij = np.rint((cameras[:, [0, 2]] - [x0, z0]) / volume.voxel).astype(int)
    ij = np.clip(ij, 0, np.array(labels.shape) - 1)
    visited = np.bincount(labels[ij[:, 0], ij[:, 1]], minlength=count)
    masks = []
    for k in range(1, count):
        area = stats[k, cv2.CC_STAT_AREA] * volume.voxel ** 2
        if visited[k] >= 2 and area > 1.0:         # the phone was in there
            masks.append((labels == k).astype(np.uint8))
    return masks


def _face(volume, floor, top, mid, m, L, reach=.15):
    """How far (metres) the surface stands behind a side that was drawn from the
    empty space alone (`mid`: its middle, `m`: its normal into the room). The
    map calls a place empty only from half the truncation distance off a
    surface, so such a side sits a few cm inside the room; the surface itself is
    where the map's field passes through zero. 0 where the map shows no surface
    close behind: the scan simply ended there."""
    along = np.array([m[1], -m[0]])
    S, Y, O = np.meshgrid(np.arange(-L / 2 + .1, L / 2 - .1 + 1e-6, volume.voxel),
                          np.arange(floor + .3, top - .1, volume.voxel),
                          np.arange(0, reach + 1e-6, volume.voxel), indexing="ij")
    P = np.stack([mid[0] + along[0] * S - m[0] * O, Y, mid[1] + along[1] * S - m[1] * O], -1)
    i = np.rint((P - volume.origin) / volume.voxel).astype(int)
    ok = np.all((i >= 0) & (i < volume.sdf.shape), axis=-1)
    i, j, k = np.where(ok[..., None], i, 0).transpose(3, 0, 1, 2)
    sdf = np.where(ok & (volume.weight[i, j, k] > 0), volume.sdf[i, j, k], np.nan)
    # Each cell's own distance behind the side, not that of the place asked for.
    off = -(m[0] * (volume.origin[0] + i * volume.voxel - mid[0]) + m[1] * (volume.origin[2] + k * volume.voxel - mid[1]))
    with np.errstate(invalid="ignore"):
        cross = (sdf[..., :-1] > 0) & (sdf[..., 1:] <= 0)
    found = cross.any(-1)
    if not found.size or found.sum() < .3 * found.size:
        return 0.0
    first = cross.argmax(-1)[found][:, None]
    pick = lambda a, step: np.take_along_axis(a[found], first + step, 1)[:, 0]
    s0, s1, o0, o1 = pick(sdf, 0), pick(sdf, 1), pick(off, 0), pick(off, 1)
    return float(np.median(o0 + (o1 - o0) * s0 / (s0 - s1)))


def outline(mask, volume, lines, angle, floor, top):
    """Room corners from its free-space contour, sides moved onto wall planes."""
    pad = cv2.copyMakeBorder(mask, 1, 1, 1, 1, cv2.BORDER_CONSTANT)
    contours, _ = cv2.findContours(pad, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_NONE)
    c = max(contours, key=cv2.contourArea)
    c = cv2.approxPolyDP(c, .10 / volume.voxel, True)[:, 0, ::-1] - 1       # -> (x, z) cells
    c = c * volume.voxel + volume.origin[[0, 2]]
    if _area(c) < 0:
        c = c[::-1]
    # Counter-clockwise in (x, z): the room is on the left of every side.
    sides, walled = [], []
    for a, b in zip(c, np.roll(c, -1, 0)):
        L = np.linalg.norm(b - a)
        if L < 1e-6:
            continue
        t = (b - a) / L
        n = np.array([-t[1], t[0]])
        best, cover = None, 0
        for ln in lines:
            if ln.n @ n < .94 or abs(ln.n @ (a + b) / 2 - ln.d) > .2:
                continue
            s0, s1 = sorted((ln.along @ a, ln.along @ b))
            o = sum(max(0, min(s1, q) - max(s0, p)) for p, q in ln.spans)
            if o > cover:
                best, cover = ln, o
        if best is not None and cover > min(.3 * L, .5):
            sides.append((best.n, best.d, L, a, b))
            walled.append(True)
        elif L > .25:                               # no wall plane found: the empty space ends here
            m = snap(n, angle, np.radians(20))
            mid = (a + b) / 2
            sides.append((m, float(m @ mid) - _face(volume, floor, top, mid, m, L), L, a, b))
            walled.append(False)
    # A corner hidden behind furniture, or right beside a door: the free space
    # cuts it off with a short side that no wall stands on. When the walls on
    # both sides of that side meet close by, their meeting point is the corner.
    hidden = set()
    for i, (_, _, _, a, b) in enumerate(sides):
        before, after = i - 1, (i + 1) % len(sides)
        if walled[i] or not (walled[before] and walled[after]):
            continue
        (n0, d0, *_), (n1, d1, *_) = sides[before], sides[after]
        if abs(n0[0] * n1[1] - n0[1] * n1[0]) > .25:
            corner = np.linalg.solve(np.array([n0, n1]), [d0, d1])
            if max(np.linalg.norm(corner - a), np.linalg.norm(corner - b)) < .8:
                hidden.add(i)
    sides = [s for i, s in enumerate(sides) if i not in hidden]
    merged = []
    for s in sides:
        if merged and merged[-1][0] @ s[0] > .985 and abs(merged[-1][1] - s[1]) < .06:
            k = merged[-1] if merged[-1][2] >= s[2] else s
            merged[-1] = (k[0], k[1], merged[-1][2] + s[2], merged[-1][3], s[4])
        else:
            merged.append(s)
    if len(merged) > 1 and merged[0][0] @ merged[-1][0] > .985 and abs(merged[0][1] - merged[-1][1]) < .06:
        k = merged[0] if merged[0][2] >= merged[-1][2] else merged[-1]
        merged[0] = (k[0], k[1], merged[0][2] + merged[-1][2], merged[-1][3], merged[0][4])
        merged.pop()
    if len(merged) < 3:
        return None
    corners = []
    for s, q in zip(merged, merged[1:] + merged[:1]):
        cross = s[0][0] * q[0][1] - s[0][1] * q[0][0]
        if abs(cross) > .25:
            corners.append(np.linalg.solve(np.array([s[0], q[0]]), [s[1], q[1]]))
        else:                                       # a step between parallel sides
            m = (s[4] + q[3]) / 2
            corners += [m + s[0] * (s[1] - s[0] @ m), m + q[0] * (q[1] - q[0] @ m)]
    out = []
    for p in corners:
        if not out or np.linalg.norm(p - out[-1]) > .05:
            out.append(p)
    if len(out) > 1 and np.linalg.norm(out[0] - out[-1]) < .05:
        out.pop()
    out = np.array(out)
    return out if len(out) >= 3 and _area(out) > 1 else None


def _area(c):
    x, z = c[:, 0], c[:, 1]
    return float((x * np.roll(z, -1) - np.roll(x, -1) * z).sum() / 2)


def _air(volume, start, t, n, floor, s, y):
    """For every place `s` along a wall and height `y` above the floor: did the
    map see empty air there, inside the wall's thickness? (len(s), len(y)) bools."""
    S, Y = np.meshgrid(s, y, indexing="ij")
    at = start - .04 * n                            # inside the wall, not on its face
    P = np.stack([at[0] + t[0] * S, floor + Y, at[1] + t[1] * S], -1).reshape(-1, 3)
    i = np.rint((P - volume.origin) / volume.voxel).astype(int)
    ok = np.all((i >= 0) & (i < volume.sdf.shape), axis=1)
    i, j, k = i[ok].T
    air = np.zeros(len(P), bool)
    air[ok] = (volume.sdf[i, j, k] > .5) & (volume.weight[i, j, k] > 0)
    return air.reshape(S.shape)


def _open_below(volume, start, t, n, floor, a, b, lo):
    """Share of the wall under a hole (from a to b along the wall, up to height
    lo) that the map saw as empty air."""
    s = np.arange(a + .08, b - .08 + 1e-6, volume.voxel)
    y = np.arange(.09, lo - .02, volume.voxel)
    return float(_air(volume, start, t, n, floor, s, y).mean()) if len(s) and len(y) else 0.0


def _doorway(volume, start, t, n, floor, a, b, hi, reach=.45):
    """A doorway's two sides (from, to) as the map has them. Rays that cross a
    doorway at a slant end on its reveal and make it look narrower, most of all
    from a corridor; the map was built from every side. Never narrower than the
    rays said. A side counts only where the map shows the wall going on within
    `reach`: air all the way means the wall is not where we look, not a wider door."""
    step = volume.voxel / 2
    s = np.arange(a - reach, b + reach, step)
    y = np.arange(.3, max(.6, min(hi, 1.9) - .1), volume.voxel)
    clear = _air(volume, start, t, n, floor, s, y).mean(1) > .6
    mid = len(s) // 2
    if not clear[mid]:
        return a, b
    i = j = mid
    while i > 0 and clear[i - 1]:
        i -= 1
    while j < len(s) - 1 and clear[j + 1]:
        j += 1
    # Air counts as seen only from half the truncation distance off a surface;
    # on a 3 cm grid the last clear place is about 2.5 cm short of the reveal.
    edge = .025
    return (min(a, s[i] - edge) if i > 0 else a), (max(b, s[j] + edge) if j < len(s) - 1 else b)


def find_openings(start, end, floor, height, keyframes, poses, volume=None, step=.04):
    """Doors and windows on one wall face, by asking every depth image whether
    its rays stop at the wall or pass through it."""
    L = np.linalg.norm(end - start)
    if L < .5:
        return []
    t = (end - start) / L
    n = np.array([-t[1], t[0]])                     # into the room
    s = np.arange(step / 2, L, step)
    y = np.arange(step / 2, height, step)
    S, Y = np.meshgrid(s, y, indexing="ij")
    P = np.stack([start[0] + t[0] * S, floor + Y, start[1] + t[1] * S], -1).reshape(-1, 3)
    solid, through, blank = np.zeros(len(P)), np.zeros(len(P)), np.zeros(len(P))
    for f, T in zip(keyframes, poses):
        cam = T[[0, 2], 3]
        away = n @ (cam - start)
        if away < .25 or away > 4.5:
            continue
        p = (P - T[:3, 3]) @ T[:3, :3]
        z = p[:, 2]
        ok = z > .2
        zc = np.where(ok, z, 1)
        fx, fy, cx, cy = f.Kd
        u, v = np.rint(fx * p[:, 0] / zc + cx), np.rint(fy * p[:, 1] / zc + cy)
        h, w = f.depth.shape
        dist = np.linalg.norm(p, axis=1)
        ok &= (u >= 0) & (u < w) & (v >= 0) & (v < h) & (dist < 4.5) & (away / np.maximum(dist, .1) > .3)
        k = np.flatnonzero(ok)
        if not len(k):
            continue
        d = f.valid_depth[v[k].astype(int), u[k].astype(int)]
        gap = d - z[k]
        solid[k] += (d > 0) & (np.abs(gap) < .10)
        through[k] += gap > .18
        blank[k] += d == 0
    # Glass often returns nothing, so silence counts, but less than a clear pass.
    votes = through + .5 * blank
    hole = ((votes > 1.2 * solid) & (through + blank >= 3)).reshape(len(s), len(y)).astype(np.uint8)
    hole = cv2.morphologyEx(hole, cv2.MORPH_OPEN, np.ones((5, 5), np.uint8))
    hole = cv2.morphologyEx(hole, cv2.MORPH_CLOSE, np.ones((5, 5), np.uint8))
    count, lab, stats, _ = cv2.connectedComponentsWithStats(hole, connectivity=4)
    out = []
    for k in range(1, count):
        m = lab == k
        cols, rows = m.sum(1), m.sum(0)
        on_s = np.flatnonzero(cols > .5 * np.percentile(cols[cols > 0], 80))
        on_y = np.flatnonzero(rows > .5 * np.percentile(rows[rows > 0], 80))
        a, b = on_s[0] * step, (on_s[-1] + 1) * step
        lo, hi = on_y[0] * step, (on_y[-1] + 1) * step
        filled = m[on_s[0]:on_s[-1] + 1, on_y[0]:on_y[-1] + 1].mean()
        if b - a < .4 or hi - lo < .4 or filled < .65:
            continue
        # The map was built from every side. It knows whether a hole is open
        # down to the floor (from a narrow corridor no ray passes a doorway's
        # foot) and where a doorway's two sides really are.
        if volume is not None:
            if lo >= .25 and _open_below(volume, start, t, n, floor, a, b, lo) > .6:
                lo = 0.0
            if lo < .25:
                a, b = _doorway(volume, start, t, n, floor, a, b, hi)
                a, b = max(a, 0.0), min(b, L)
        if lo < .25:
            kind = "door" if b - a < 1.4 and 1.7 < hi < height - .12 else "opening"
            if hi < 1.6:
                continue                            # a niche, not a way through
            out.append(dict(type=kind, offset=(a + b) / 2, width=b - a, height=hi))
        else:
            out.append(dict(type="window", offset=(a + b) / 2, width=b - a, height=hi - lo, sill=lo))
    return out


def extract(volume, keyframes, poses):
    points, normals = volume.surface(SEEN)
    floor, ceiling = heights(points, normals, volume.voxel)
    vertical = np.abs(normals[:, 1]) < .15
    angle = dominant_angle(normals[vertical][:, [0, 2]])
    for _ in range(2):                              # the normals are only a first guess
        lines = wall_lines(points, normals, floor, ceiling, angle)
        angle += straighten(points, normals, floor, lines, angle)
    lines = wall_lines(points, normals, floor, ceiling, angle)
    height = (ceiling or floor + 2.5) - floor
    rooms = []
    for mask in rooms_mask(volume, lines, floor, ceiling, poses[:, :3, 3]):
        c = outline(mask, volume, lines, angle, floor, ceiling or floor + 2.5)
        if c is None:
            continue
        rooms.append({"corners": c, "openings": [
            find_openings(a, b, floor, height, keyframes, poses, volume) for a, b in zip(c, np.roll(c, -1, 0))]})
    if not rooms:
        raise ValueError("Haritadan kapalı bir oda çıkmadı. Duvarların üst kısmını da göstererek yeniden tarayın.")
    rooms.sort(key=lambda r: -_area(r["corners"]))
    return Plan(rooms, floor, ceiling or floor + 2.5, angle, lines, ceiling is not None)


# --- the app's RoomModel JSON ------------------------------------------------

def _pt(p):
    return {"x": round(float(p[0]), 4), "z": round(float(p[1]), 4)}


def _id():
    return str(uuid.uuid4()).upper()


def to_room_models(plan, created_at=0.0):
    """`created_at`: seconds since 2001-01-01, Swift's default for dates."""
    height = round(plan.ceiling - plan.floor, 3)
    out = []
    for k, room in enumerate(plan.rooms):
        walls, openings = [], []
        c = room["corners"]
        for a, b, holes in zip(c, np.roll(c, -1, 0), room["openings"]):
            wid = _id()
            walls.append({"id": wid, "start": _pt(a), "end": _pt(b), "thickness": 0.1, "height": height})
            for h in holes:
                o = {"id": _id(), "type": h["type"], "onWallId": wid, "offset": round(h["offset"], 3),
                     "width": round(h["width"], 3), "height": round(h["height"], 3)}
                if "sill" in h:
                    o["sillHeight"] = round(h["sill"], 3)
                openings.append(o)
        out.append({"id": _id(), "name": f"Oda {k + 1}", "createdAt": created_at, "unit": "meters",
                    "walls": walls, "openings": openings, "detectedObjects": [],
                    "floorOutline": [_pt(p) for p in c], "source": "slam", "kind": "unidentified"})
    return out


def area(room_model):
    return abs(_area(np.array([[p["x"], p["z"]] for p in room_model["floorOutline"]])))


def save_ply(path, points, normals):
    data = np.hstack([points, normals]).astype("<f4")
    head = ("ply\nformat binary_little_endian 1.0\nelement vertex %d\n" % len(data)
            + "".join(f"property float {p}\n" for p in ("x", "y", "z", "nx", "ny", "nz")) + "end_header\n")
    path.write_bytes(head.encode() + data.tobytes())
