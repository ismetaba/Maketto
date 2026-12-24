"""Writes a synthetic recording for the app's LiveServerTests (see README)."""
import json
import sys
import uuid
from pathlib import Path

import cv2
import numpy as np

sys.path[:0] = [str(Path(__file__).parent), str(Path(__file__).parent.parent)]
import synthetic as syn                                             # noqa: E402
from maketto_server import geometry as geo                          # noqa: E402

out, address, code = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
flat, frames, _ = syn.scan(220)
syn.write_scan(out / "scan", frames)
pose = syn.look([2.6, 1.45, 1.4], [1.5, 1.2, 4])
# The photo is the camera's full picture, twice the size of the scan's, as in the app.
f = syn.render(flat, [pose], [pose], 9, scale=2)[0]
cv2.imwrite(str(out / "photo.jpg"), f.gray)
f.depth.astype("<f4").tofile(out / "photo.f32")
(out / "photo.json").write_text(json.dumps({
    "i": 0, "t": 0, "K": f.K.tolist(), "size": [syn.W * 2, syn.H * 2], "depthSize": [syn.DW, syn.DH],
    "pose": geo.to_arkit(f.prior).T.ravel().tolist()}))
# The map starts at the first ARKit pose, which here is the true one.
at = (syn.FLAT_TO_WORLD @ pose)[:3, 3]
(out / "setup.json").write_text(json.dumps({"address": address, "code": code, "scan": str(uuid.uuid4()).upper(),
                                            "x": at[0], "z": at[2]}))
