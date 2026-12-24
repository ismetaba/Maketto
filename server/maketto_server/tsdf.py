"""Range-weighted TSDF fusion.

Open3D's volumes give every depth pixel the same weight. Phone LiDAR gets worse
with distance, so here a reading counts with 1/variance at its range, and
readings past MAX_RANGE are left out."""
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass

import numpy as np

from . import geometry as geo
from .frames import MAX_RANGE, range_sigma

FULL_WEIGHT = 1 / range_sigma(1.0) ** 2


@dataclass
class Volume:
    origin: np.ndarray      # centre of voxel (0, 0, 0), world metres
    voxel: float
    sdf: np.ndarray         # -1..1 (in truncation units), + is free space
    weight: np.ndarray      # 0 = never seen

    def surface(self, min_weight=0.6):
        """Points where the field crosses zero, with normals into free space."""
        seen = self.weight > min_weight
        g = np.stack(np.gradient(self.sdf), -1)
        points, normals = [], []
        for ax in range(3):
            a = [slice(None)] * 3
            b = [slice(None)] * 3
            a[ax], b[ax] = slice(None, -1), slice(1, None)
            a, b = tuple(a), tuple(b)
            s0, s1 = self.sdf[a], self.sdf[b]
            hit = seen[a] & seen[b] & (s0 * s1 < 0) & (np.abs(s0) < .95) & (np.abs(s1) < .95)
            i = np.argwhere(hit)
            t = s0[hit] / (s0[hit] - s1[hit])
            p = i.astype(np.float32)
            p[:, ax] += t
            points.append(p)
            normals.append(g[a][hit] * (1 - t[:, None]) + g[b][hit] * t[:, None])
        p, n = np.concatenate(points), np.concatenate(normals)
        size = np.linalg.norm(n, axis=1)
        ok = size > 1e-6
        return self.origin + p[ok] * self.voxel, n[ok] / size[ok, None]


def fuse(keyframes, poses, voxel=0.03, trunc=0.07, workers=8, progress=lambda s: None):
    clouds = [geo.apply(T, f.sample_points(1500)) for f, T in zip(keyframes, poses)]
    pts = np.concatenate(clouds)
    lo, hi = np.percentile(pts, 0.2, axis=0) - 0.3, np.percentile(pts, 99.8, axis=0) + 0.3
    while np.prod((hi - lo) / voxel) > 6e7:         # very large homes: coarser voxels
        voxel, trunc = voxel * 1.2, trunc * 1.2
    dims = np.ceil((hi - lo) / voxel).astype(int) + 1
    acc = np.zeros(dims, np.float32)
    weight = np.zeros(dims, np.float32)
    axes = [lo[k] + voxel * np.arange(dims[k]) for k in range(3)]
    slabs = np.array_split(np.arange(dims[0]), workers * 2)

    def work(slab):
        for f, T in zip(keyframes, poses):
            integrate(f, T, axes, slab, acc, weight, trunc)

    with ThreadPoolExecutor(workers) as pool:
        for n, _ in enumerate(pool.map(work, slabs)):
            progress((n + 1) / len(slabs))
    sdf = np.where(weight > 0, acc / np.maximum(weight, 1e-9), 1).astype(np.float32)
    return Volume(lo, voxel, sdf, weight)


def integrate(f, T, axes, slab, acc, weight, trunc):
    # Only voxels inside the box around this camera's view.
    h, w = f.depth.shape
    fx, fy, cx, cy = f.Kd
    corners = np.array([[0, 0, 0]] + [[(u - cx) / fx * MAX_RANGE, (v - cy) / fy * MAX_RANGE, MAX_RANGE]
                                     for u in (0, w) for v in (0, h)])
    c = geo.apply(T, corners)
    lo, hi = c.min(0), c.max(0)
    r = [np.flatnonzero((axes[k] >= lo[k]) & (axes[k] <= hi[k])) for k in range(3)]
    r[0] = r[0][(r[0] >= slab[0]) & (r[0] <= slab[-1])]
    if not all(len(q) for q in r):
        return
    R, t = T[:3, :3], T[:3, 3]
    x, y, z = (axes[k][r[k]] - t[k] for k in range(3))
    x, y, z = x[:, None, None], y[None, :, None], z[None, None, :]
    cam = [(R[0, k] * x + R[1, k] * y + R[2, k] * z).astype(np.float32) for k in range(3)]
    front = cam[2] > 0.15
    zc = np.where(front, cam[2], 1)
    u = np.rint(fx * cam[0] / zc + cx)
    v = np.rint(fy * cam[1] / zc + cy)
    ok = front & (u >= 0) & (u < w) & (v >= 0) & (v < h)
    if not ok.any():
        return
    d = f.valid_depth[v[ok].astype(int), u[ok].astype(int)]
    sd = (d - cam[2][ok]) / trunc
    use = (d > 0) & (d < MAX_RANGE) & (sd > -1)
    box = np.zeros(ok.shape, bool)
    box[ok] = use
    sd, d = sd[use], d[use]
    wt = 1 / range_sigma(d) ** 2 / FULL_WEIGHT
    wt *= np.where(sd < 0, 1 + sd, 1)               # fade out behind the surface
    block = np.s_[r[0][0]:r[0][-1] + 1, r[1][0]:r[1][-1] + 1, r[2][0]:r[2][-1] + 1]
    acc[block][box] += np.minimum(sd, 1) * wt
    weight[block][box] += wt
