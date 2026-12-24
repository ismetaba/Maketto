"""One RGB-D frame, and the on-disk scan format the phone uploads.

scan folder:
  meta.json          {"version": 1, "device": ..., "frames": [{"i", "t", "pose", "K",
                      "size", "depthSize"}]}; `pose` is ARKit's camera-to-world matrix,
                      column by column; `K` is [fx, fy, cx, cy] in pixels of the JPEG;
                      "gap": true when the phone lost its position just before.
  00001.jpg          colour image
  00001.depth        depth, uint16 millimetres, row by row, raw DEFLATE
  00001.conf         ARKit confidence (0 low, 1 medium, 2 high), uint8, raw DEFLATE
  imu.csv            t,ax,ay,az,gx,gy,gz  (g, rad/s)
"""
import json
import warnings
import zlib
from dataclasses import dataclass, field
from pathlib import Path

import cv2
import numpy as np

from . import geometry as geo

MIN_RANGE, MAX_RANGE = 0.2, 5.0     # metres; phone LiDAR degrades past 4-5 m


def range_sigma(z):
    """Expected depth noise in metres, growing with distance."""
    return 0.005 + 0.002 * z * z


@dataclass
class Frame:
    index: int
    time: float
    gray: np.ndarray                 # HxW uint8
    depth: np.ndarray                # hxw float32 metres, 0 = no reading
    K: np.ndarray                    # fx, fy, cx, cy of `gray`
    prior: np.ndarray | None = None  # ARKit pose (camera to world), if known
    conf: np.ndarray | None = None
    gap: bool = False                # `prior` may have jumped since the frame before
    points: np.ndarray = field(init=False, repr=False)    # hxwx3 camera frame
    normals: np.ndarray = field(init=False, repr=False)   # hxwx3, zero where unknown
    kp: np.ndarray = field(init=False, repr=False, default=None)
    desc: np.ndarray = field(init=False, repr=False, default=None)
    kp3d: np.ndarray = field(init=False, repr=False, default=None)  # NaN if no depth

    def __post_init__(self):
        h, w = self.depth.shape
        sx, sy = w / self.gray.shape[1], h / self.gray.shape[0]
        fx, fy, cx, cy = self.K
        # Pixel centres sit at +0.5, so the principal point needs the half pixel.
        self.Kd = np.array([fx * sx, fy * sy, (cx + .5) * sx - .5, (cy + .5) * sy - .5])
        d = np.where((self.depth > MIN_RANGE) & (self.depth < 8), self.depth, 0).astype(np.float32)
        if self.conf is not None:
            d = np.where(self.conf >= 1, d, 0).astype(np.float32)
        self.valid_depth = d
        self.points = backproject(d, self.Kd)
        self.normals = normal_map(d, self.Kd)

    def sample_points(self, count=3000):
        """Evenly spread depth points with known normals, camera frame."""
        ok = np.any(self.normals != 0, axis=2) & (self.valid_depth < MAX_RANGE)
        idx = np.flatnonzero(ok.ravel())
        if len(idx) > count:
            idx = idx[np.linspace(0, len(idx) - 1, count).astype(int)]
        return self.points.reshape(-1, 3)[idx]


def backproject(depth, Kd):
    h, w = depth.shape
    u, v = np.meshgrid(np.arange(w, dtype=np.float32), np.arange(h, dtype=np.float32))
    fx, fy, cx, cy = Kd
    return np.dstack([(u - cx) / fx * depth, (v - cy) / fy * depth, depth]).astype(np.float32)


def normal_map(depth, Kd, step=3):
    """Surface normals facing the camera; zero at depth edges and holes."""
    smooth = cv2.bilateralFilter(depth, 7, 0.05, 3)
    p = backproject(smooth, Kd)
    n = np.zeros_like(p)
    dx = p[step:-step, 2 * step:] - p[step:-step, :-2 * step]
    dy = p[2 * step:, step:-step] - p[:-2 * step, step:-step]
    c = np.cross(dy, dx)
    c /= np.linalg.norm(c, axis=2, keepdims=True) + 1e-12
    z = depth[step:-step, step:-step]
    around = np.stack([depth[step:-step, 2 * step:], depth[step:-step, :-2 * step],
                       depth[2 * step:, step:-step], depth[:-2 * step, step:-step]])
    ok = (z > 0) & np.all(around > 0, axis=0) & (np.abs(around - z).max(0) < 0.04 + 0.08 * z)
    c = np.where((np.einsum("ijk,ijk->ij", c, p[step:-step, step:-step]) > 0)[..., None], -c, c)
    n[step:-step, step:-step] = np.where(ok[..., None], c, 0)
    return n


# --- phone scan folder -------------------------------------------------------

def inflate(data, dtype, shape):
    raw = zlib.decompressobj(-15).decompress(data, int(np.prod(shape)) * np.dtype(dtype).itemsize)
    return np.frombuffer(raw, dtype).reshape(shape)


def deflate(array):
    c = zlib.compressobj(5, zlib.DEFLATED, -15)
    return c.compress(array.tobytes()) + c.flush()


def decode_frame(info, jpeg, depth, conf):
    gray = cv2.imdecode(np.frombuffer(jpeg, np.uint8), cv2.IMREAD_GRAYSCALE)
    if gray is None:
        raise ValueError("image could not be decoded")
    w, h = info["depthSize"]
    if not (0 < w <= 2048 and 0 < h <= 2048):
        raise ValueError("bad depth size")
    mm = inflate(depth, np.uint16, (h, w))
    c = inflate(conf, np.uint8, (h, w)) if conf else None
    pose = info.get("pose")
    prior = geo.from_arkit(geo.rigid(np.array(pose, float).reshape(4, 4).T)) if pose else None
    return Frame(info["i"], info["t"], gray, mm.astype(np.float32) / 1000,
                 np.array(info["K"], float), prior, c, bool(info.get("gap")))


def load_frame(folder: Path, info):
    stem = folder / f"{int(info['i']):05d}"
    conf = stem.with_suffix(".conf")
    return decode_frame(info, stem.with_suffix(".jpg").read_bytes(),
                        stem.with_suffix(".depth").read_bytes(),
                        conf.read_bytes() if conf.exists() else None)


def load_meta(folder: Path):
    return json.loads((folder / "meta.json").read_text())


def turn_rate(folder: Path, times):
    """Rotation speed (rad/s) from the gyro at each frame time; None without IMU."""
    path = folder / "imu.csv"
    if not path.exists():
        return None
    with warnings.catch_warnings():
        # A last line cut short when the app was stopped is left out, not fatal.
        warnings.simplefilter("ignore")
        imu = np.genfromtxt(path, delimiter=",", skip_header=1, usecols=range(7), invalid_raise=False)
    if imu.ndim != 2 or imu.shape[1] < 7:
        return None
    imu = imu[np.isfinite(imu).all(1)]
    if len(imu) < 10:
        return None
    return np.interp(times, imu[:, 0], np.linalg.norm(imu[:, 4:7], axis=1))
