"""Hybrid front end: where two frames sit relative to each other.

ORB matches with PnP/RANSAC carry textured views; point-to-plane ICP on LiDAR
depth carries bare walls. Both go into ONE least-squares problem together with
the starting guess, so a direction neither of them sees (sliding along a blank
wall) stays at the guess instead of drifting."""
from dataclasses import dataclass

import cv2
import numpy as np

from . import features
from . import geometry as geo
from .frames import MAX_RANGE, range_sigma

PIXEL_SIGMA = 2.0
ICP_WEIGHT = 0.05       # neighbouring depth pixels are not independent readings


def info(deg, metres):
    r = 1 / np.radians(deg) ** 2
    t = 1 / metres ** 2
    return np.diag([r, r, r, t, t, t])


@dataclass
class Registration:
    T: np.ndarray            # source camera -> target camera
    H: np.ndarray            # information (inverse covariance) of T
    inliers: int             # feature matches that agree
    overlap: float           # share of source depth points that landed on the target
    rmse: float              # point-to-plane distance of those, metres


def pnp(src, dst, guess=None, min_inliers=12):
    """Pose from features alone. Returns (T, matches of the inliers) or None."""
    m = features.match(src.desc, dst.desc)
    if len(m):
        m = m[np.isfinite(src.kp3d[m[:, 0], 0])]
    if len(m) < min_inliers:
        return None
    X, u = src.kp3d[m[:, 0]], dst.kp[m[:, 1]]
    fx, fy, cx, cy = dst.K
    K = np.array([[fx, 0, cx], [0, fy, cy], [0, 0, 1]])
    cv2.setRNGSeed(1)
    ok, r, t, inl = cv2.solvePnPRansac(X, u, K, None, iterationsCount=300,
                                       reprojectionError=4.0, confidence=0.999,
                                       flags=cv2.SOLVEPNP_AP3P)
    if not ok or inl is None or len(inl) < min_inliers:
        return None
    inl = inl.ravel()
    r, t = cv2.solvePnPRefineLM(X[inl], u[inl], K, None, r, t)
    T = geo.exp(np.concatenate([r.ravel(), t.ravel()]))
    return T, m[inl]


def refine(src, dst, T0, H0, matches=None, icp=True, iterations=15, reach=0.15):
    """Gauss-Newton over guess + reprojection + point-to-plane residuals."""
    T = T0.copy()
    P = src.sample_points()
    fx, fy, cx, cy = dst.K
    gx, gy, hx, hy = dst.Kd
    h, w = dst.depth.shape
    X = src.kp3d[matches[:, 0]] if matches is not None and len(matches) else None
    H = H0
    overlap, rmse, good = 0.0, float("nan"), 0
    for it in range(iterations):
        e = geo.log(T @ geo.inverse(T0))
        H, b = H0.copy(), H0 @ e
        if X is not None:
            p = geo.apply(T, X)
            z = np.maximum(p[:, 2], 0.05)
            r = np.stack([fx * p[:, 0] / z + cx, fy * p[:, 1] / z + cy], 1) - dst.kp[matches[:, 1]]
            J = np.zeros((len(p), 2, 6))
            dp = np.zeros((len(p), 2, 3))
            dp[:, 0, 0], dp[:, 0, 2] = fx / z, -fx * p[:, 0] / z ** 2
            dp[:, 1, 1], dp[:, 1, 2] = fy / z, -fy * p[:, 1] / z ** 2
            J[:, :, 3:] = dp
            J[:, 0, :3], J[:, 1, :3] = np.cross(p, dp[:, 0]), np.cross(p, dp[:, 1])
            n = np.linalg.norm(r, axis=1) / PIXEL_SIGMA
            wt = 1 / np.maximum(n, 1) / PIXEL_SIGMA ** 2        # Huber
            H += np.einsum("n,nki,nkj->ij", wt, J, J)
            b += np.einsum("n,nki,nk->i", wt, J, r)
            good = int((n < 2).sum())
        if icp and len(P):
            p = geo.apply(T, P)
            z = np.maximum(p[:, 2], 0.05)
            u = np.rint(gx * p[:, 0] / z + hx).astype(int)
            v = np.rint(gy * p[:, 1] / z + hy).astype(int)
            ok = (p[:, 2] > 0.1) & (u >= 0) & (u < w) & (v >= 0) & (v < h)
            p, u, v = p[ok], u[ok], v[ok]
            q, nrm = dst.points[v, u], dst.normals[v, u]
            gate = max(reach * 0.7 ** it, 0.04)
            hit = np.any(nrm != 0, 1) & (np.linalg.norm(p - q, axis=1) < gate * 2) & (q[:, 2] < MAX_RANGE)
            p, q, nrm = p[hit], q[hit], nrm[hit]
            d = np.einsum("ij,ij->i", nrm, p - q)
            near = np.abs(d) < gate
            p, q, nrm, d = p[near], q[near], nrm[near], d[near]
            overlap = len(p) / len(P)
            rmse = float(np.sqrt(np.mean(d ** 2))) if len(d) else float("nan")
            s = range_sigma(q[:, 2]) * 1.5
            wt = ICP_WEIGHT / np.maximum(np.abs(d) / s, 1) / s ** 2
            J = np.hstack([np.cross(p, nrm), nrm])
            H += (J * wt[:, None]).T @ J
            b += J.T @ (wt * d)
        step = -np.linalg.solve(H, b)
        T = geo.exp(step) @ T
        if it >= 5 and np.linalg.norm(step[:3]) < 1e-5 and np.linalg.norm(step[3:]) < 1e-5:
            break
    # Never claim better than 0.1 deg / 3 mm: calibration and timing errors.
    H = np.linalg.inv(np.linalg.inv(H) + np.linalg.inv(info(0.1, 0.003)))
    return Registration(T, (H + H.T) / 2, good, overlap, rmse)
