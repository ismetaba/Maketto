"""Offline RGB-D SLAM: tracking, loop closure, pose-graph optimisation."""
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field

import numpy as np

from . import features
from . import geometry as geo
from .registration import Registration, info, pnp, refine


@dataclass
class Edge:
    src: int                 # keyframe numbers
    dst: int
    T: np.ndarray            # source camera -> target camera
    H: np.ndarray
    loop: bool = False
    weight: float = 1.0      # after robust weighting; near 0 = rejected


@dataclass
class Map:
    keyframes: list
    poses: np.ndarray                     # Nx4x4 camera -> world
    edges: list
    places: features.PlaceIndex
    trajectory: list = field(default_factory=list)   # (time, pose) of tracked frames
    stats: dict = field(default_factory=dict)


LOOSE = info(20, 1.0)
TORN = info(5, .25)      # the phone lost itself and nothing in view says how far it went


def track_edge(src, dst, guess, has_prior, icp=True):
    """Relative pose of neighbouring frames. `guess`: source -> target."""
    found = pnp(src, dst)
    if has_prior and dst.gap:
        return refine(src, dst, found[0], LOOSE, found[1], icp) if found else Registration(guess, TORN, 0, 0.0, float("nan"))
    if has_prior:
        H0 = info(0.2 + 0.01 * geo.angle_deg(guess), 0.004 + 0.02 * geo.distance(guess))
        if found:
            off = found[0] @ geo.inverse(guess)
            strong = len(found[1]) >= 60 and (geo.distance(off) > 0.1 or geo.angle_deg(off) > 4)
            if strong:                      # the phone's own tracking jumped
                return refine(src, dst, found[0], LOOSE, found[1], icp)
            if geo.distance(off) > 0.1 or geo.angle_deg(off) > 4:
                found = None
        return refine(src, dst, guess, H0, found[1] if found else None, icp)
    if found:
        return refine(src, dst, found[0], LOOSE, found[1], icp, reach=0.08)
    return refine(src, dst, guess, info(3, 0.05), None, icp)


def close_loops(keyframes, poses, places, gap=12, per_frame=3, min_inliers=25, icp=True, pool=None):
    """Revisited places: look alike or lie close by, then checked geometrically."""
    n = len(keyframes)
    pos, fwd = poses[:, :3, 3], poses[:, :3, 2]
    jobs = []
    for i in range(gap, n):
        old = np.arange(0, i - gap + 1)
        looks = places.vectors[old] @ places.vectors[i]
        close = (np.linalg.norm(pos[old] - pos[i], axis=1) < 1.5) & (fwd[old] @ fwd[i] > 0.7)
        order = old[np.argsort(-(looks + 0.15 * close))]
        picked = []
        for j in order:                     # spread picks over different places
            if looks[j] < 0.1 or len(picked) == per_frame:
                break
            if all(abs(j - k) > 4 for k in picked):
                picked.append(int(j))
        jobs += [(j, i) for j in picked]

    def check(job):
        j, i = job
        found = pnp(keyframes[j], keyframes[i], min_inliers=min_inliers)
        if not found:
            return None
        reg = refine(keyframes[j], keyframes[i], found[0], LOOSE, found[1], icp, reach=0.08)
        moved = reg.T @ geo.inverse(found[0])
        if reg.inliers < min_inliers or geo.distance(moved) > 0.15:
            return None
        return Edge(j, i, reg.T, reg.H, loop=True)

    return [e for e in (pool.map(check, jobs) if pool else map(check, jobs)) if e]


def join(poses, edges, loops):
    """Where the phone lost itself (a TORN step) the rest of the scan hangs on
    a guess, and may sit metres and half a turn away from where it belongs. The
    robust weights below would then take every loop closure across that step
    for a wrong match and leave the map in two pieces. So the later part is
    first moved to where its loop closures say it is: each one names a place,
    and the place most of them agree on is taken, if at least two do. If
    even one of them finds the part where the phone said it was, it stays
    there: look-alike places must not move a part that was put right."""
    poses = np.array(poses, float)
    torn = sorted(e.dst for e in edges if e.H is TORN)
    for g, end in zip(torn, torn[1:] + [len(poses)]):
        across = [e for e in loops if e.src < g <= e.dst < end]
        moves = [poses[e.src] @ geo.inverse(e.T) @ geo.inverse(poses[e.dst]) for e in across]
        middle = poses[g:end, :3, 3].mean(0)
        lands = [geo.apply(M, middle[None])[0] for M in moves]
        if any(np.linalg.norm(p - middle) < .5 and geo.angle_deg(M) < 10 for p, M in zip(lands, moves)):
            continue
        votes = [sum(np.linalg.norm(a - b) < .3 and geo.angle_deg(geo.inverse(A) @ B) < 10
                     for b, B in zip(lands, moves)) for a, A in zip(lands, moves)]
        if votes and max(votes) >= 2:
            poses[g:] = moves[int(np.argmax(votes))] @ poses[g:]
    return poses


def optimise(poses, edges, priors=None, iterations=20, progress=lambda share: None):
    """Pose graph, first pose fixed. Loop edges get a robust weight so a wrong
    match cannot bend the map; ARKit's gravity keeps every camera level."""
    n = len(poses)
    P = np.array(poses, float)
    up = None
    if priors is not None:
        up = np.array([p[1, :3] for p in priors])        # world +Y seen from the camera
    H_up = 1 / np.radians(0.3) ** 2
    for it in range(iterations):
        progress(it / iterations)                # a long scan spends minutes here
        A, b = np.zeros((6 * n, 6 * n)), np.zeros(6 * n)
        soft = max(100.0, 1e4 * 0.4 ** it)
        for e in edges:
            T = geo.inverse(P[e.dst]) @ P[e.src]
            r = geo.log(T @ geo.inverse(e.T))
            if e.loop:
                e.weight = (soft / (soft + r @ e.H @ r)) ** 2
            H = e.H * e.weight
            Js = geo.adjoint(T)                          # J_dst = -I
            s, d = slice(6 * e.src, 6 * e.src + 6), slice(6 * e.dst, 6 * e.dst + 6)
            HJ = H @ Js
            A[s, s] += Js.T @ HJ
            A[d, d] += H
            A[d, s] -= HJ
            A[s, d] -= HJ.T
            b[s] += HJ.T @ r
            b[d] -= H @ r
        if up is not None:
            for i in range(1, n):
                R = P[i, :3, :3]
                r = (R @ up[i])[[0, 2]]
                J = (-R @ geo.skew(up[i]))[[0, 2]]
                k = slice(6 * i, 6 * i + 3)
                A[k, k] += H_up * J.T @ J
                b[k] += H_up * J.T @ r
        A[np.diag_indices(6 * n)] += 1e-6
        step = np.zeros(6 * n)
        step[6:] = -np.linalg.solve(A[6:, 6:], b[6:])
        for i in range(1, n):
            P[i] = P[i] @ geo.exp(step[6 * i:6 * i + 6])
        if it > 5 and np.abs(step).max() < 1e-5:
            break
    # Rounding drifts rotations off orthogonal; pull them back.
    U, _, Vt = np.linalg.svd(P[:, :3, :3])
    P[:, :3, :3] = U @ Vt
    return P


def run(frames, use_prior=True, min_move=0.08, min_turn=6.0, loops=True, icp=True,
        progress=lambda stage, share: None, total=None, workers=8):
    """`frames`: iterable of Frame in time order."""
    kfs, poses, edges = [], [], []
    every = []                        # (time, keyframe number, keyframe -> frame)
    motion = np.eye(4)                # last frame-to-frame motion, for no-prior scans
    last_T = np.eye(4)
    weak = 0
    pool = ThreadPoolExecutor(workers)
    for count, f in enumerate(frames):
        if total:
            progress("Kareler hizalanıyor", count / total)
        features.extract(f)
        prior = use_prior and f.prior is not None
        if not kfs:
            kfs.append(f)
            poses.append(f.prior if prior else np.eye(4))
            every.append((f.time, 0, np.eye(4)))
            continue
        ref = kfs[-1]
        guess = geo.inverse(f.prior) @ ref.prior if prior else motion @ last_T
        if prior and not f.gap and geo.distance(guess) < min_move and geo.angle_deg(guess) < min_turn:
            every.append((f.time, len(kfs) - 1, guess))
            continue
        reg = track_edge(ref, f, guess, prior, icp)
        lost = reg.inliers < 12 and (reg.overlap < 0.3 or not icp)
        if not prior and lost:
            # Lost without ARKit: look for a slightly older keyframe we still see.
            back = next(((k, found) for k in range(len(kfs) - 2, max(-1, len(kfs) - 40), -1)
                         if (found := pnp(kfs[k], f, min_inliers=25))), None)
            weak += 1
            if not back:
                continue                    # no pose is better than a made-up one
            k0, found = back
            reg = refine(kfs[k0], f, found[0], LOOSE, found[1], icp, reach=0.08)
            k = len(kfs)
            kfs.append(f)
            poses.append(poses[k0] @ geo.inverse(reg.T))
            edges.append(Edge(k0, k, reg.T, reg.H))
            every.append((f.time, k, np.eye(4)))
            last_T, motion = np.eye(4), np.eye(4)
            continue
        motion = reg.T @ geo.inverse(last_T)
        last_T = reg.T
        every.append((f.time, len(kfs) - 1, reg.T))
        far = geo.distance(reg.T) >= min_move or geo.angle_deg(reg.T) >= min_turn
        if not (prior or far or reg.inliers < 80):
            continue
        weak += lost
        k = len(kfs)
        kfs.append(f)
        poses.append(poses[-1] @ geo.inverse(reg.T))
        # A step nothing confirms may be a jump: loops are allowed to overrule it.
        edges.append(Edge(k - 1, k, reg.T, reg.H, loop=prior and lost))
        every[-1] = (f.time, k, np.eye(4))
        last_T = np.eye(4)
    if len(kfs) < 2:
        raise ValueError("Tarama çok kısa: hizalanacak yeterli kare yok.")
    poses = np.array(poses)
    odometry = poses.copy()

    # Second and third neighbours stiffen the chain.
    progress("Kareler hizalanıyor", 1.0)

    def skip(job):
        a, b = job
        guess = geo.inverse(poses[b]) @ poses[a]
        found = pnp(kfs[a], kfs[b], min_inliers=20)
        if not found:
            return None
        off = found[0] @ geo.inverse(guess)
        if geo.distance(off) > 0.15 or geo.angle_deg(off) > 6:
            return None
        reg = refine(kfs[a], kfs[b], found[0], LOOSE, found[1], icp, reach=0.08)
        return Edge(a, b, reg.T, reg.H, loop=True)

    jobs = [(k - s, k) for s in (2, 3) for k in range(s, len(kfs))]
    edges += [e for e in pool.map(skip, jobs) if e]

    progress("Döngüler kapatılıyor", 0.0)
    places = features.PlaceIndex([f.desc for f in kfs])
    found = close_loops(kfs, poses, places, icp=icp, pool=pool) if loops else []
    pool.shutdown()
    progress("Harita en iyileniyor", 0.0)
    priors = [f.prior for f in kfs] if use_prior and all(f.prior is not None for f in kfs) else None
    poses = optimise(join(poses, edges, found), edges + found, priors,
                     progress=lambda share: progress("Harita en iyileniyor", share))
    kept = [e for e in found if e.weight > 0.25]
    trajectory = [(t, poses[k] @ geo.inverse(T)) for t, k, T in every]
    stats = {
        "keyframes": len(kfs), "frames": count + 1, "tracked": len(every), "loops": len(kept),
        "loopsRejected": len(found) - len(kept), "weakFrames": weak,
        "driftCorrectedCm": round(100 * float(np.linalg.norm(
            poses[:, :3, 3] - odometry[:, :3, 3], axis=1).max()), 1),
    }
    m = Map(kfs, poses, edges + kept, places, trajectory, stats)
    m.odometry = odometry
    return m


def ate_rmse(estimated, truth, align=True):
    """Absolute trajectory error in metres (TUM definition). Nx3 positions."""
    if align:
        estimated = geo.apply(geo.align(estimated, truth), estimated)
    return float(np.sqrt(np.mean(np.sum((estimated - truth) ** 2, axis=1))))
