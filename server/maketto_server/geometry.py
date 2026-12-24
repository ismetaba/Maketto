"""Rigid transforms. A 4x4 matrix `T_ab` maps points from frame b to frame a.

World frame: ARKit's (metres, +Y up). Camera frame: OpenCV's (x right, y down,
z forward). ARKit cameras look along -z with y up; `from_arkit` converts.
Small motions are 6-vectors (rotation xyz, translation xyz), applied on the left.
"""
import cv2
import numpy as np

ARKIT_TO_CV = np.diag([1.0, -1.0, -1.0, 1.0])


def from_arkit(pose):
    return np.asarray(pose, float) @ ARKIT_TO_CV


def to_arkit(pose):
    return np.asarray(pose, float) @ ARKIT_TO_CV


def rigid(T):
    """Nearest true rotation; rounded numbers would otherwise add up over a scan."""
    if not np.isfinite(T).all():
        raise ValueError("bad pose")
    out = np.eye(4)
    U, _, Vt = np.linalg.svd(T[:3, :3])
    out[:3, :3], out[:3, 3] = U @ Vt, T[:3, 3]
    return out


def inverse(T):
    out = np.eye(4)
    out[:3, :3] = T[:3, :3].T
    out[:3, 3] = -T[:3, :3].T @ T[:3, 3]
    return out


def skew(v):
    x, y, z = v
    return np.array([[0, -z, y], [z, 0, -x], [-y, x, 0]], float)


def exp(d):
    T = np.eye(4)
    T[:3, :3] = cv2.Rodrigues(np.asarray(d[:3], float))[0]
    T[:3, 3] = d[3:]
    return T


def log(T):
    return np.concatenate([cv2.Rodrigues(T[:3, :3])[0].ravel(), T[:3, 3]])


def adjoint(T):
    R = T[:3, :3]
    A = np.zeros((6, 6))
    A[:3, :3] = A[3:, 3:] = R
    A[3:, :3] = skew(T[:3, 3]) @ R
    return A


def apply(T, p):
    return p @ T[:3, :3].T + T[:3, 3]


def angle_deg(T):
    return float(np.degrees(np.linalg.norm(cv2.Rodrigues(T[:3, :3])[0])))


def distance(T):
    return float(np.linalg.norm(T[:3, 3]))


def align(src, dst):
    """Rigid transform (no scale) that best maps points src onto dst (Horn)."""
    a, b = src.mean(0), dst.mean(0)
    U, _, Vt = np.linalg.svd((src - a).T @ (dst - b))
    D = np.diag([1, 1, np.sign(np.linalg.det(Vt.T @ U.T))])
    T = np.eye(4)
    T[:3, :3] = Vt.T @ D @ U.T
    T[:3, 3] = b - T[:3, :3] @ a
    return T
