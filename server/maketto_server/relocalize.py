"""Where was this photo taken, and which part of the room does it show?"""
from dataclasses import dataclass

import cv2
import numpy as np

from . import features
from . import geometry as geo
from .frames import MAX_RANGE
from .registration import info, refine
from .slam import LOOSE

MIN_INLIERS = 20
MIN_CONFIDENCE = 0.5


@dataclass
class Location:
    pose: np.ndarray | None      # camera -> world
    inliers: int
    icp_rmse: float              # metres, nan without depth
    confidence: float            # 0-1
    pnp_pose: np.ndarray | None = None    # before the depth refinement

    @property
    def reliable(self):
        return self.pose is not None and self.confidence >= MIN_CONFIDENCE


NOWHERE = Location(None, 0, float("nan"), 0.0)


def locate(m, photo, hint=None, use_depth=True):
    """`m`: slam.Map, `photo`: Frame from any later moment. `hint`: where the phone
    should be, carried over by ARKit from an earlier reliable fix. A bare wall has
    nothing to match, so there the hint plus LiDAR gives the answer."""
    found = _by_features(m, photo, use_depth)
    if found.reliable or hint is None:
        return found
    return _by_hint(m, photo, hint)


def _by_hint(m, photo, hint):
    near = np.linalg.norm(m.poses[:, :3, 3] - hint[:3, 3], axis=1)
    facing = m.poses[:, :3, 2] @ hint[:3, 2]
    fits = []
    for k in np.argsort(near - 2 * facing)[:12]:
        start = geo.inverse(hint) @ m.poses[k]
        reg = refine(m.keyframes[k], photo, start, info(1.0, .04), None, reach=.12)
        moved = reg.T @ geo.inverse(start)
        if reg.overlap > .12 and geo.distance(moved) < .2 and geo.angle_deg(moved) < 5:
            fits.append((geo.inverse(m.poses[k] @ geo.inverse(reg.T)), reg.H, reg.rmse))
    if not fits:
        return Location(hint, 0, float("nan"), .3)
    pose, rmse = _mean(fits)
    return Location(pose, 0, rmse, .4 + .35 * float(np.clip((.06 - rmse) / .04, 0, 1)), hint)


def _mean(fits):
    """Information-weighted mean of nearby camera-to-world poses."""
    ref = fits[0][0]
    A = sum(H for _, H, _ in fits)
    b = sum(H @ geo.log(T @ geo.inverse(ref)) for T, H, _ in fits)
    return geo.inverse(geo.exp(np.linalg.solve(A, b)) @ ref), float(np.mean([f[2] for f in fits]))


def _by_features(m, photo, use_depth, candidates=10):
    # A photo taken for a design is larger than the pictures the map was made of.
    features.extract(photo, max(m.keyframes[0].gray.shape))
    look = m.places.similar(photo.desc)
    best = np.argsort(-look)[:candidates]
    X, u, owner = [], [], []
    for k in best:
        kf = m.keyframes[k]
        pairs = features.match(kf.desc, photo.desc)
        pairs = pairs[np.isfinite(kf.kp3d[pairs[:, 0], 0])] if len(pairs) else pairs
        if len(pairs) >= 6:
            X.append(geo.apply(m.poses[k], kf.kp3d[pairs[:, 0]]))
            u.append(photo.kp[pairs[:, 1]])
            owner += [(k, a, b) for a, b in pairs]
    if not X:
        return NOWHERE
    X, u, owner = np.concatenate(X), np.concatenate(u), np.array(owner)
    fx, fy, cx, cy = photo.K
    K = np.array([[fx, 0, cx], [0, fy, cy], [0, 0, 1]])
    cv2.setRNGSeed(1)
    ok, r, t, inl = cv2.solvePnPRansac(X, u, K, None, iterationsCount=1000, reprojectionError=6.0,
                                       confidence=0.9999, flags=cv2.SOLVEPNP_AP3P)
    if not ok or inl is None or len(inl) < 8:
        return NOWHERE
    inl = inl.ravel()
    r, t = cv2.solvePnPRefineLM(X[inl], u[inl], K, None, r, t)
    pnp_pose = geo.inverse(geo.exp(np.concatenate([r.ravel(), t.ravel()])))
    # The same photo feature seen in several keyframes counts once.
    inliers = len(np.unique(owner[inl, 2]))

    pose, rmse = pnp_pose, float("nan")
    if use_depth and (photo.valid_depth > 0).mean() > .1:
        ks, n = np.unique(owner[inl, 0], return_counts=True)
        fits = []
        for k in ks[np.argsort(-n)][:4]:
            mine = owner[inl][owner[inl, 0] == k][:, 1:]
            start = geo.inverse(pnp_pose) @ m.poses[k]
            reg = refine(m.keyframes[k], photo, start, LOOSE, mine, reach=0.1)
            moved = reg.T @ geo.inverse(start)
            if reg.overlap > .25 and geo.distance(moved) < .25 and geo.angle_deg(moved) < 8:
                fits.append((geo.inverse(m.poses[k] @ geo.inverse(reg.T)), reg.H, reg.rmse))
        if fits:
            pose, rmse = _mean(fits)
    score = .65 * min(1, inliers / 60)
    score += .35 * (float(np.clip((.06 - rmse) / .04, 0, 1)) if np.isfinite(rmse) else .3)
    if inliers < MIN_INLIERS:
        score = min(score, .4)
    if photo.prior is not None:                   # both sessions know where up is
        up = photo.prior[1, :3] @ pose[1, :3]
        if up < np.cos(np.radians(6)):
            score = min(score, .2)
    return Location(pose, inliers, rmse, float(score), pnp_pose)


# --- from pose to the area in view -------------------------------------------

@dataclass
class Area:
    wall_id: str
    room_id: str
    a: np.ndarray            # floor points on the wall, left to right along the wall
    b: np.ndarray
    n: np.ndarray            # from the wall towards the camera
    depth: float             # how far the area reaches into the room
    floor: float
    height: float
    free: tuple              # longest stretch with nothing in front, metres from a
    window: dict | None      # {"from", "to", "sill"} along a-b, and "each" window by itself
    hit: np.ndarray          # where the view axis meets the wall
    distance: float          # camera to wall, along the floor

    @property
    def width(self):
        return float(np.linalg.norm(self.b - self.a))


def _xy(p):
    return np.array([p["x"], p["z"]], float)


def viewed_wall(pose, rooms):
    """First wall the view axis meets, looking through open doorways."""
    p, d = pose[[0, 2], 3], pose[[0, 2], 2]
    if np.linalg.norm(d) < .25:                   # looking at the floor or ceiling
        return None
    d = d / np.linalg.norm(d)
    hits = []
    for room in rooms:
        for w in room["walls"]:
            a, b = _xy(w["start"]), _xy(w["end"])
            e = b - a
            det = d[0] * -e[1] + e[0] * d[1]
            if abs(det) < 1e-6:
                continue
            s, t = np.linalg.solve(np.array([[d[0], -e[0]], [d[1], -e[1]]]), a - p)
            if s > .1 and 0 <= t <= 1:
                at = t * np.linalg.norm(e)
                gap = any(o["onWallId"] == w["id"] and o["type"] in ("door", "opening")
                          and abs(at - o["offset"]) < o["width"] / 2 for o in room["openings"])
                hits.append((s, gap, room, w, p + d * s))
    hits.sort(key=lambda h: h[0])
    return next((h for h in hits if not h[1]), hits[0] if hits else None)


def viewed_area(pose, photo, rooms, floor, reach=1.0):
    found = viewed_wall(pose, rooms)
    if not found:
        return None
    dist, _, room, wall, hit = found
    a, b = _xy(wall["start"]), _xy(wall["end"])
    L = np.linalg.norm(b - a)
    t = (b - a) / L
    n = np.array([-t[1], t[0]])
    if n @ (pose[[0, 2], 3] - a) < 0:
        n = -n
    away = float(n @ (pose[[0, 2], 3] - a))
    height = wall["height"]
    # Stretch of this wall inside the picture, without doorways.
    s = np.arange(.01, L, .02)
    seen = np.zeros(len(s), bool)
    for y in np.linspace(.1, height - .1, 7):
        world = np.stack([a[0] + t[0] * s, np.full(len(s), floor + y), a[1] + t[1] * s], 1)
        u, front = project(pose, photo.K, world)
        h, w = photo.gray.shape
        at = front & (u[:, 0] >= 0) & (u[:, 0] < w) & (u[:, 1] >= 0) & (u[:, 1] < h)
        # Hidden behind another wall (seen through a doorway)? Things standing
        # inside the area itself do not count as hiding it.
        dh, dw = photo.depth.shape
        i, j = np.where(at, u[:, 1] * dh / h, 0).astype(int), np.where(at, u[:, 0] * dw / w, 0).astype(int)
        near = photo.valid_depth[i, j]
        z = (world - pose[:3, 3]) @ pose[:3, 2]
        seen |= at & ((near == 0) | (near > z - reach - .2))
    windows = []
    for o in room["openings"]:
        if o["onWallId"] != wall["id"]:
            continue
        lo, hi = o["offset"] - o["width"] / 2, o["offset"] + o["width"] / 2
        if o["type"] == "window":
            windows.append((lo, hi, o.get("sillHeight") or 0))
        else:
            seen &= (s < lo - .08) | (s > hi + .08)
    runs = _runs(seen)
    if not runs:
        return None
    at = (hit - a) @ t
    run = min(runs, key=lambda r: (0 if s[r[0]] <= at <= s[r[1] - 1] else
                                   min(abs(s[r[0]] - at), abs(s[r[1] - 1] - at)), -(r[1] - r[0])))
    s0, s1 = s[run[0]] - .01, s[run[1] - 1] + .01
    if s1 - s0 < .4:
        return None
    depth = float(np.clip(away - .4, .3, reach))
    # What already stands there, from the photo's own depth.
    pts = photo.points[(photo.valid_depth > 0) & (photo.valid_depth < MAX_RANGE)]
    world = geo.apply(pose, pts)
    y = world[:, 1] - floor
    q = world[:, [0, 2]] - a
    inside = (y > .10) & (y < 1.8) & (q @ n > .12) & (q @ n < depth)
    k = ((q[inside] @ t - s0) / .05).astype(int)
    cells = int(np.ceil((s1 - s0) / .05))
    busy = np.bincount(k[(k >= 0) & (k < cells)], minlength=cells) >= 4
    gaps = _runs(~busy)
    free = max(gaps, key=lambda r: r[1] - r[0]) if gaps else (0, 0)
    win = None
    inside = [w for w in windows if w[1] > s0 and w[0] < s1]
    if inside:                  # the stretch they take up together, and each one by itself
        each = [{"from": max(w[0], s0) - s0, "to": min(w[1], s1) - s0, "sill": w[2]} for w in sorted(inside)]
        win = {"from": each[0]["from"], "to": max(w["to"] for w in each), "sill": min(w["sill"] for w in each),
               "each": each}
    return Area(wall["id"], room["id"], a + t * s0, a + t * s1, n, depth, floor, height,
                (free[0] * .05, min(free[1] * .05, s1 - s0)), win, hit, dist)


def _runs(on):
    edge = np.diff(np.concatenate([[0], on.astype(int), [0]]))
    return list(zip(np.flatnonzero(edge == 1), np.flatnonzero(edge == -1)))


def project(pose, K, world):
    p = (world - pose[:3, 3]) @ pose[:3, :3]
    z = np.maximum(p[:, 2], 1e-3)
    return np.stack([K[0] * p[:, 0] / z + K[2], K[1] * p[:, 1] / z + K[3]], 1), p[:, 2] > .1


def area_mask(area, pose, photo):
    """The area's 3D box projected into the photo, minus things standing closer
    to the camera. uint8, 255 = may change."""
    s, y = np.linspace(0, area.width, 60), np.linspace(0, area.height, 40)
    d = np.linspace(0, area.depth, 20)
    t = (area.b - area.a) / area.width
    def grid(i, j, k):
        i, j, k = (g.ravel() for g in np.meshgrid(i, j, k, indexing="ij"))
        f = area.a + t * i[:, None] + area.n * k[:, None]
        return np.stack([f[:, 0], area.floor + j, f[:, 1]], 1)
    # The wall itself, and the floor strip in front of it up to furniture height.
    h, w = photo.gray.shape
    mask = np.zeros((h, w), np.uint8)
    for box in (grid(s, y, [0.0]), grid(s, np.linspace(0, min(1.0, area.height), 8), d)):
        u, front = project(pose, photo.K, box)
        if front.sum() < 3:
            continue
        hull = cv2.convexHull(np.clip(u[front], -1e4, 1e4).astype(np.float32))
        cv2.fillConvexPoly(mask, np.rint(hull).astype(np.int32), 255)
    world = geo.apply(pose, photo.points.reshape(-1, 3)).reshape(photo.points.shape)
    off = (world[..., [0, 2]] - area.a) @ area.n
    fg = (photo.valid_depth > 0) & (off > area.depth + .1) & (world[..., 1] > area.floor + .10)
    fg = cv2.morphologyEx(fg.astype(np.uint8), cv2.MORPH_OPEN, np.ones((3, 3), np.uint8))
    fg = cv2.dilate(fg, np.ones((3, 3), np.uint8))
    mask[cv2.resize(fg, (w, h), interpolation=cv2.INTER_NEAREST) > 0] = 0
    return mask
