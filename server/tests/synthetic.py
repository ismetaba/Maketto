"""A made-up two-room flat, rendered the way the phone would record it: colour,
noisy LiDAR depth, and a drifting ARKit pose. Its true sizes are known, so every
stage can be measured without a phone."""
import json
from concurrent.futures import ThreadPoolExecutor

import cv2
import numpy as np
import open3d as o3d

from maketto_server import geometry as geo
from maketto_server.frames import Frame, deflate, range_sigma

W, H, DW, DH = 960, 720, 256, 192
K = np.array([725.0, 725.0, 479.5, 359.5])
HEIGHT = 2.6
# Interior sizes in the flat's own frame: x0, z0, x1, z1
LIVING, BEDROOM = (0.0, 0.0, 5.0, 4.0), (5.1, 0.0, 8.6, 4.0)
DOOR = dict(z=1.45, width=0.9, height=2.1)                       # between the rooms
WINDOW = dict(x=2.25, width=1.5, sill=0.9, height=1.2)           # living room, z = 0
TEXEL = 0.004
# The scan's world is turned and shifted against the flat, as in real life.
FLAT_TO_WORLD = geo.exp([0, np.radians(17), 0, 1.3, -1.4, -2.1])


class Flat:
    def __init__(self, seed=3):
        self.rng = np.random.default_rng(seed)
        self.quads, self.textures = [], []
        self.build()
        v, t = [], []
        for o, a, b in self.quads:
            n = len(v)
            v += [o, o + a, o + a + b, o + b]
            t += [[n, n + 1, n + 2], [n, n + 2, n + 3]]
        self.scene = o3d.t.geometry.RaycastingScene()
        self.scene.add_triangles(o3d.core.Tensor(np.array(v, np.float32)),
                                 o3d.core.Tensor(np.array(t, np.uint32)))
        self.o = np.array([q[0] for q in self.quads])
        self.a = np.array([q[1] for q in self.quads])
        self.b = np.array([q[2] for q in self.quads])

    def build(self):
        """The two-room flat; other shapes replace this (tests/test_layouts.py)."""
        for x0, z0, x1, z1 in (LIVING, BEDROOM):
            self.rect([x0, 0, z0], [x1 - x0, 0, 0], [0, 0, z1 - z0], "wood")
            self.rect([x0, HEIGHT, z0], [x1 - x0, 0, 0], [0, 0, z1 - z0], "blank")
        self.wall([0, 0, 0], [5, 0, 0], hole=(1.5, 0.9, 1.5, 1.2))
        self.wall([0, 0, 4], [5, 0, 0], posters=2)
        self.wall([0, 0, 0], [0, 0, 4], posters=1)
        self.wall([5, 0, 0], [0, 0, 4], hole=(1.0, 0, 0.9, 2.1), posters=1)
        self.wall([5.1, 0, 0], [0, 0, 4], hole=(1.0, 0, 0.9, 2.1))
        self.wall([5.1, 0, 0], [3.5, 0, 0], posters=2)
        self.wall([5.1, 0, 4], [3.5, 0, 0])                      # nothing to see here
        self.wall([8.6, 0, 0], [0, 0, 4], posters=1)
        for z in (1.0, 1.9):                                      # door reveal
            self.rect([5, 0, z], [0.1, 0, 0], [0, 2.1, 0], "blank")
        self.rect([5, 2.1, 1.0], [0.1, 0, 0], [0, 0, 0.9], "blank")
        self.box([3.4, 0, 3.1], [1.6, 0.75, 0.8])                 # sofa side
        self.box([1.6, 0, 1.8], [1.1, 0.45, 0.6])                 # coffee table
        self.box([7.0, 0, 3.4], [1.6, 2.0, 0.6])                  # wardrobe

    def rect(self, o, a, b, kind, posters=0):
        a, b = np.array(a, float), np.array(b, float)
        w, h = (max(4, round(np.linalg.norm(e) / TEXEL)) for e in (a, b))
        rng = self.rng
        soft = cv2.resize(rng.normal(0, 3, (6, 6)).astype(np.float32), (w, h), interpolation=cv2.INTER_CUBIC)
        img = 200 + soft
        if kind == "wood":
            planks = rng.uniform(90, 170, (h // 30 + 1, w // 250 + 1)).astype(np.float32)
            img = cv2.resize(planks, (w, h), interpolation=cv2.INTER_NEAREST)
            img += cv2.GaussianBlur(rng.normal(0, 60, (h, w)).astype(np.float32), (0, 0), 3)
        elif kind == "busy":
            img = 120 + cv2.GaussianBlur(rng.normal(0, 700, (h, w)).astype(np.float32), (0, 0), 5)
        for _ in range(posters):
            pw, ph = rng.integers(150, 260, 2)
            x, y = rng.integers(20, max(21, w - pw - 20)), rng.integers(300, max(301, h - ph - 60))
            art = cv2.resize(rng.uniform(0, 255, (14, 14)).astype(np.float32), (int(pw), int(ph)),
                             interpolation=cv2.INTER_NEAREST)
            for _ in range(12):
                c = tuple(int(q) for q in rng.integers(0, [pw, ph]))
                cv2.circle(art, c, int(rng.integers(5, 30)), float(rng.uniform(0, 255)), -1)
            img[y:y + ph, x:x + pw] = art[:img[y:y + ph, x:x + pw].shape[0], :img[y:y + ph, x:x + pw].shape[1]]
        self.quads.append((np.array(o, float), a, b))
        self.textures.append(np.clip(img, 0, 255).astype(np.float32))

    def wall(self, o, along, hole=None, posters=0):
        o, along = np.array(o, float), np.array(along, float)
        L = np.linalg.norm(along)
        d, up = along / L, np.array([0, 1.0, 0])
        if not hole:
            return self.rect(o, along, up * HEIGHT, "blank", posters)
        s, sill, w, h = hole
        self.rect(o, d * s, up * HEIGHT, "blank", posters)
        self.rect(o + d * (s + w), d * (L - s - w), up * HEIGHT, "blank", posters)
        self.rect(o + d * s + up * (sill + h), d * w, up * (HEIGHT - sill - h), "blank")
        if sill:
            self.rect(o + d * s, d * w, up * sill, "blank")

    def box(self, o, size):
        o = np.array(o, float)
        x, y, z = np.diag(np.array(size, float))
        for p, a, b in ((o, x, y), (o + z, x, y), (o, z, y), (o + x, z, y), (o + y, x, z)):
            self.rect(p, a, b, "busy")

    def cast(self, pose, w, h, k):
        """`pose`: camera to flat. Returns z-depth (0 = nothing), quad, hit point."""
        u, v = np.meshgrid(np.arange(w), np.arange(h))
        d = np.stack([(u - k[2]) / k[0], (v - k[3]) / k[1], np.ones_like(u, float)], -1) @ pose[:3, :3].T
        rays = np.concatenate([np.broadcast_to(pose[:3, 3], d.shape), d], -1).astype(np.float32)
        hit = self.scene.cast_rays(o3d.core.Tensor(rays))
        z = hit["t_hit"].numpy()
        ok = np.isfinite(z)
        quad = np.where(ok, hit["primitive_ids"].numpy() // 2, 0).astype(int)
        z = np.where(ok, z, 0)
        return z, quad, pose[:3, 3] + d * z[..., None]

    def image(self, pose, scale=1):
        z, quad, p = self.cast(pose, W * scale, H * scale, larger(K, scale))
        rel = p - self.o[quad]
        s = (rel * self.a[quad]).sum(-1) / (self.a[quad] ** 2).sum(-1)
        t = (rel * self.b[quad]).sum(-1) / (self.b[quad] ** 2).sum(-1)
        out = np.full((H * scale, W * scale), 245, np.float32)
        for q in np.unique(quad):
            m = (quad == q) & (z > 0)
            tex = self.textures[q]
            th, tw = tex.shape
            parts = []
            mx, my = (s[m] * tw - .5).astype(np.float32), (t[m] * th - .5).astype(np.float32)
            for i in range(0, len(mx), 32000):              # OpenCV's size limit
                parts.append(cv2.remap(tex, mx[i:i + 32000, None], my[i:i + 32000, None], cv2.INTER_LINEAR,
                                       borderMode=cv2.BORDER_REPLICATE).ravel())
            if parts:
                out[m] = np.concatenate(parts)
        return out

    def depth(self, pose, rng):
        Kd = np.array([K[0] * DW / W, K[1] * DH / H, (K[2] + .5) * DW / W - .5, (K[3] + .5) * DH / H - .5])
        z, _, _ = self.cast(pose, DW, DH, Kd)
        noise = cv2.GaussianBlur(rng.normal(0, 1, z.shape), (0, 0), 1.0) * 3.5
        z = np.where((z > 0) & (z < 5.5), z + noise * range_sigma(z) * 0.6, 0)
        return np.maximum(z, 0).astype(np.float32)


def larger(k, scale):
    """Camera numbers of the same view in a picture `scale` times the size."""
    return np.array([k[0] * scale, k[1] * scale, (k[2] + .5) * scale - .5, (k[3] + .5) * scale - .5])


def look(position, target):
    """Camera-to-flat pose of a phone held upright (sensor turned 90 degrees)."""
    p, t = np.array(position, float), np.array(target, float)
    z = (t - p) / np.linalg.norm(t - p)
    right = np.cross(z, [0, 1.0, 0])
    right /= np.linalg.norm(right)
    down = np.cross(z, right)
    T = np.eye(4)
    T[:3, :3] = np.stack([down, -right, z], 1)       # image x runs down the body
    T[:3, 3] = p
    return T


def walk(count=220):
    """Round the living room, through the door, round the bedroom, and back."""
    def spin(cx, cz, r, turns, n, start):
        a = start + np.linspace(0, 2 * np.pi * turns, n)
        for i, x in enumerate(a):
            c, s = np.cos(x), np.sin(x)
            yield ([cx - r * c, 1.4 + .08 * np.sin(i / 3), cz - r * s],
                   [cx + 3 * c, 1.35 + .45 * np.sin(i / 4), cz + 3 * s])
    n = count
    path = list(spin(2.2, 2.0, 0.7, 1.15, int(n * .38), 0.0))
    p0, t0 = map(np.array, path[-1])
    mid = [([4.2, 1.4, 1.45], [7.5, 1.3, 1.6]), ([5.05, 1.4, 1.45], [8, 1.3, 1.8]), ([6.2, 1.4, 1.7], [9, 1.3, 2.2])]
    def glide(points, n):
        pts = [np.array(q) for q in points]
        for s in np.linspace(0, len(pts) - 1, n):
            i = min(int(s), len(pts) - 2)
            q = pts[i] * (1 - s + i) + pts[i + 1] * (s - i)
            yield q[0], q[1]
    path += glide([(p0, t0), *mid], int(n * .14))
    path += spin(6.9, 1.8, 0.6, 1.05, int(n * .28), 0.1)
    p1, t1 = map(np.array, path[-1])
    path += glide([(p1, t1), ([6.0, 1.4, 1.5], [3, 1.3, 1.4]), ([4.6, 1.4, 1.45], [0, 1.3, 1.6]),
                   ([2.8, 1.4, 1.8], [-1, 1.35, 2.0])], n - len(path))
    # Hand shake is smooth; hard corners are not walkable.
    P = np.array([np.concatenate(q) for q in path])
    k = np.ones(5) / 5
    P = np.stack([np.convolve(np.pad(c, 2, mode="edge"), k, "valid") for c in P.T], 1)
    return [look(q[:3], q[3:]) for q in P]


def drift(poses, rng, yaw=0.12, scale=0.015):
    """ARKit-like tracking: right step by step, wandering over the walk."""
    out = [poses[0]]
    bias = rng.normal(0, 1, 3)
    for a, b in zip(poses, poses[1:]):
        step = geo.inverse(a) @ b
        up = out[-1][:3, :3].T @ [0, 1, 0]
        wrong = geo.exp(np.concatenate([up * np.radians(yaw + rng.normal(0, yaw)),
                                        scale * geo.distance(step) * (bias + rng.normal(0, .5, 3))]))
        out.append(out[-1] @ step @ wrong)
    return out


def render(flat, poses, priors, seed=0, first=0, scale=1):
    """`scale` 2: pictures twice the size, as the phone's full photos are; the depth stays as it is."""
    def one(i):
        rng = np.random.default_rng([seed, i])
        img = flat.image(poses[i], scale) + rng.normal(0, 2.5, (H * scale, W * scale))
        return Frame(first + i, i / 3, np.clip(img, 0, 255).astype(np.uint8), flat.depth(poses[i], rng),
                     larger(K, scale), None if priors is None else FLAT_TO_WORLD @ priors[i])
    with ThreadPoolExecutor(8) as pool:
        return list(pool.map(one, range(len(poses))))


def scan(count=220, seed=0):
    """(flat, frames, true camera poses in the scan's world)"""
    flat = Flat()
    poses = walk(count)
    priors = drift(poses, np.random.default_rng(seed))
    return flat, render(flat, poses, priors, seed), np.array([FLAT_TO_WORLD @ p for p in poses])


def write_scan(folder, frames):
    """Same files the phone writes."""
    folder.mkdir(parents=True, exist_ok=True)
    infos = []
    for f in frames:
        stem = folder / f"{f.index:05d}"
        cv2.imwrite(str(stem.with_suffix(".jpg")), f.gray, [cv2.IMWRITE_JPEG_QUALITY, 90])
        mm = np.rint(f.depth * 1000).astype(np.uint16)
        stem.with_suffix(".depth").write_bytes(deflate(mm))
        stem.with_suffix(".conf").write_bytes(deflate(np.where(mm > 0, 2, 0).astype(np.uint8)))
        infos.append({"i": f.index, "t": f.time, "K": f.K.tolist(), "size": [W, H], "depthSize": [DW, DH],
                      "pose": geo.to_arkit(f.prior).T.ravel().tolist()})
    (folder / "meta.json").write_text(json.dumps({"version": 1, "device": "synthetic", "frames": infos}))
