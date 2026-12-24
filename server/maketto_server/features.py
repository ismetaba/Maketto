"""ORB features, matching, and bag-of-words place recognition."""
import cv2
import numpy as np

MAX_FEATURES = 1500


def extract(frame, longest=None):
    """Fill frame.kp / desc / kp3d. Features are spread with a grid of cells so
    one busy poster does not take them all. `longest`: look for them in a copy
    of the picture shrunk to this many pixels on its longer side; ORB picks
    other details in a picture twice the size, and few of those match."""
    if frame.kp is not None:
        return frame
    gray = frame.gray
    if longest and max(gray.shape) > 1.25 * longest:
        k = longest / max(gray.shape)
        gray = cv2.resize(gray, (round(gray.shape[1] * k), round(gray.shape[0] * k)), interpolation=cv2.INTER_AREA)
    orb = cv2.ORB_create(MAX_FEATURES * 3, 1.2, 8, fastThreshold=7)
    kps, desc = orb.detectAndCompute(gray, None)
    if desc is None:
        frame.kp, frame.desc = np.zeros((0, 2)), np.zeros((0, 32), np.uint8)
        frame.kp3d = np.zeros((0, 3))
        return frame
    h, w = gray.shape
    xy = np.array([k.pt for k in kps])
    response = np.array([k.response for k in kps])
    cell = (xy[:, 0] * 8 / w).astype(int) + 8 * (xy[:, 1] * 6 / h).astype(int)
    order = np.argsort(-response)
    rank = np.empty(len(kps), int)          # place of each feature inside its cell
    seen = {}
    for i in order:
        rank[i] = seen.get(cell[i], 0)
        seen[cell[i]] = rank[i] + 1
    keep = np.lexsort((-response, rank))[:MAX_FEATURES]
    # Back to the frame's own pixels; pixel centres sit at +0.5.
    grow = np.array(frame.gray.shape[::-1]) / [w, h]
    frame.kp, frame.desc = (xy[keep] + .5) * grow - .5, desc[keep]
    frame.kp3d = lift(frame, frame.kp)
    return frame


def lift(frame, uv):
    """3D camera-frame points under pixels; NaN at holes and depth edges."""
    h, w = frame.depth.shape
    sx, sy = w / frame.gray.shape[1], h / frame.gray.shape[0]
    u, v = (uv[:, 0] + .5) * sx - .5, (uv[:, 1] + .5) * sy - .5
    u0 = np.clip(np.floor(u).astype(int), 0, w - 2)
    v0 = np.clip(np.floor(v).astype(int), 0, h - 2)
    d = frame.valid_depth
    q = np.stack([d[v0, u0], d[v0, u0 + 1], d[v0 + 1, u0], d[v0 + 1, u0 + 1]])
    a, b = np.clip(u - u0, 0, 1), np.clip(v - v0, 0, 1)
    z = q[0] * (1 - a) * (1 - b) + q[1] * a * (1 - b) + q[2] * (1 - a) * b + q[3] * a * b
    ok = (q.min(0) > 0) & (q.max(0) - q.min(0) < 0.03 + 0.03 * z) & (z < 6)
    fx, fy, cx, cy = frame.K
    p = np.stack([(uv[:, 0] - cx) / fx * z, (uv[:, 1] - cy) / fy * z, z], 1)
    p[~ok] = np.nan
    return p


def match(a, b, ratio=0.8):
    """Index pairs (into a, into b): ratio test plus mutual best."""
    if len(a) < 2 or len(b) < 2:
        return np.zeros((0, 2), int)
    m = cv2.BFMatcher(cv2.NORM_HAMMING)
    back = {x.queryIdx: x.trainIdx for x in m.match(b, a)}
    out = [(x.queryIdx, x.trainIdx) for x, y in m.knnMatch(a, b, k=2)
           if x.distance < ratio * y.distance and x.distance < 64 and back.get(x.trainIdx) == x.queryIdx]
    return np.array(out, int).reshape(-1, 2)


class PlaceIndex:
    """Bag of words over a scan's own ORB descriptors (vocabulary is learnt from
    the scan, so nothing has to be trained or downloaded)."""

    def __init__(self, descriptors, words=400, seed=0):
        rng = np.random.default_rng(seed)
        stack = np.concatenate([d for d in descriptors if len(d)] or [np.zeros((1, 32), np.uint8)])
        sample = stack[rng.choice(len(stack), min(len(stack), 20000), replace=False)]
        bits = self._bits(sample)
        k = min(words, max(1, len(bits) // 10))
        cv2.setRNGSeed(seed)
        _, _, self.centres = cv2.kmeans(bits, k, None, (3, 12, 0.1), 1, cv2.KMEANS_PP_CENTERS)
        raw = np.stack([self._histogram(d) for d in descriptors])
        self.idf = np.log((1 + len(raw)) / (1 + (raw > 0).sum(0)))
        self.vectors = self._weigh(raw)

    @staticmethod
    def _bits(desc):
        return np.unpackbits(desc, axis=1).astype(np.float32) - 0.5

    def _histogram(self, desc):
        k = len(self.centres)
        if not len(desc):
            return np.zeros(k)
        b = self._bits(desc)
        d = (self.centres ** 2).sum(1) - 2 * b @ self.centres.T
        return np.bincount(d.argmin(1), minlength=k).astype(float)

    def _weigh(self, h):
        v = np.sqrt(h) * self.idf
        return v / (np.linalg.norm(v, axis=-1, keepdims=True) + 1e-12)

    def similar(self, desc):
        """Similarity (0-1) of a descriptor set to every indexed frame."""
        return self.vectors @ self._weigh(self._histogram(desc))
