"""Scans on disk and the background job that turns one into a map and a plan."""
import json
import shutil
import threading
import time
import traceback
import zlib
from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import cv2
import numpy as np

from . import features, plan, slam, tsdf
from .design import CONFIG
from .frames import load_frame, load_meta, turn_rate

SWIFT_EPOCH = 978307200          # 2001-01-01, where Swift dates start
BLUR_TURN_RATE = 1.6             # rad/s; faster turns smear the picture


class Store:
    def __init__(self, root: Path):
        self.root = root
        root.mkdir(parents=True, exist_ok=True)
        self.jobs = ThreadPoolExecutor(1)        # one SLAM run at a time
        self.lock = threading.Lock()
        self.live = {}                           # scan id -> status of a running job
        self.maps = OrderedDict()
        self.doomed = set()                      # deleted by the user while being worked on

    def folder(self, scan):
        return self.root / str(scan).upper()

    # --- status

    def status(self, scan):
        if live := self.live.get(str(scan).upper()):
            return dict(live)
        path = self.folder(scan) / "status.json"
        if path.exists():
            try:
                return json.loads(path.read_text())
            except ValueError:                   # cut off while it was written: the phone asks again
                pass
        return {"state": "empty" if not self.folder(scan).exists() else "uploading"}

    def process(self, scan):
        key = str(scan).upper()
        with self.lock:
            if key in self.live:
                self.doomed.discard(key)
                return
            self.live[key] = {"state": "processing", "stage": "Sırada", "share": 0.0}
        self.jobs.submit(self._run, key)

    def _run(self, key):
        live = self.live[key]

        def progress(stage, share):
            live.update(stage=stage, share=round(float(share), 3))
        try:
            stats = build(self.folder(key), progress)
            done = {"state": "ready", "stats": stats}
        except ValueError as e:                  # something the user can act on
            done = {"state": "failed", "error": str(e)}
        except Exception:
            traceback.print_exc()
            done = {"state": "failed", "error": "Harita çıkarılamadı. Evi daha yavaş dolaşarak yeniden tarayın."}
        with self.lock:
            self.maps.pop(key, None)
            try:
                if key in self.doomed:
                    shutil.rmtree(self.folder(key), ignore_errors=True)
                else:
                    (self.folder(key) / "status.json").write_text(json.dumps(done))
            finally:                             # a full disk must not leave it "processing" for ever
                self.doomed.discard(key)
                self.live.pop(key, None)

    # --- results

    def map(self, scan):
        """The finished map, kept in memory for the two scans used last."""
        key = str(scan).upper()
        with self.lock:
            if key not in self.maps:
                self.maps[key] = load_map(self.folder(key))
            self.maps.move_to_end(key)
            while len(self.maps) > 2:
                self.maps.popitem(last=False)
            return self.maps[key]

    def plan(self, scan):
        return json.loads((self.folder(scan) / "plan.json").read_text())

    def save_plan(self, scan, rooms):
        """The user's corrections. The measured plan stays as it was."""
        part = self.folder(scan) / "edited.json.part"
        part.write_text(json.dumps(rooms))
        part.replace(self.folder(scan) / "edited.json")     # never a half-written plan

    def rooms(self, scan):
        edited = self.folder(scan) / "edited.json"
        return json.loads(edited.read_text()) if edited.exists() else self.plan(scan)["rooms"]

    def delete(self, scan):
        key = str(scan).upper()
        with self.lock:
            if key in self.live:
                self.doomed.add(key)             # goes as soon as the job lets go of it
                return
            self.maps.pop(key, None)
            shutil.rmtree(self.folder(scan), ignore_errors=True)


def pick_frames(folder, skip=()):
    """Frame records to use: files complete, not smeared by a fast turn."""
    every = sorted(load_meta(folder)["frames"], key=lambda f: f["t"])
    infos = [f for f in every if f["i"] not in skip and all(
        (folder / f"{int(f['i']):05d}.{e}").exists() for e in ("jpg", "depth"))]
    rate = turn_rate(folder, [f["t"] for f in infos]) if infos else None
    if rate is not None:
        calm = [f for f, r in zip(infos, rate) if r < BLUR_TURN_RATE]
        if len(calm) > .6 * len(infos):
            infos = calm
    limit = CONFIG["max_frames"]
    if len(infos) > limit:
        infos = [infos[int(k)] for k in np.linspace(0, len(infos) - 1, limit)]
    if len(infos) < 10:
        raise ValueError("Tarama çok kısa. Evi dolaşarak yeniden tarayın.")
    return carry_gaps(every, infos)


def carry_gaps(every, kept):
    """`kept` with each left-out frame's "gap" mark handed to the next frame
    that stays: the phone's jump lies between those two all the same."""
    stays = {f["i"] for f in kept}
    out, torn = [], False
    for f in every:
        torn = torn or bool(f.get("gap"))
        if f["i"] in stays:
            out.append({**f, "gap": True} if torn else f)
            torn = False
    return out


def readable(folder, infos):
    """Frames in order. One damaged picture must not cost the whole scan."""
    torn = False
    for info in infos:
        try:
            frame = load_frame(folder, info)
        except (ValueError, OSError, zlib.error, cv2.error) as e:
            print(f"frame {info['i']} skipped: {e}")
            torn = torn or bool(info.get("gap"))    # its mark goes to the next one, as above
            continue
        frame.gap, torn = frame.gap or torn, False
        yield frame


def build(folder, progress=lambda stage, share: None, skip=(), icp=True, loops=True):
    t0 = time.time()
    infos = pick_frames(folder, skip)
    m = slam.run(readable(folder, infos), progress=progress, total=len(infos), icp=icp, loops=loops)
    t1 = time.time()
    progress("Duvarlar birleştiriliyor", 0)
    volume = tsdf.fuse(m.keyframes, m.poses, progress=lambda s: progress("Duvarlar birleştiriliyor", s))
    progress("Plan çiziliyor", 0)
    p = plan.extract(volume, m.keyframes, m.poses)
    rooms = plan.to_room_models(p, time.time() - SWIFT_EPOCH)
    stats = {**m.stats, "slamSeconds": round(t1 - t0, 1), "planSeconds": round(time.time() - t1, 1),
             "rooms": len(rooms), "area": round(sum(map(plan.area, rooms)), 2),
             "ceiling": round(p.ceiling - p.floor, 3), "ceilingMeasured": p.ceiling_seen}
    np.savez(folder / "map.npz", poses=m.poses, index=[f.index for f in m.keyframes],
             floor=p.floor, ceiling=p.ceiling)
    plan.save_ply(folder / "surface.ply", *volume.surface())
    (folder / "plan.json").write_text(json.dumps({"rooms": rooms, "stats": stats}))
    (folder / "edited.json").unlink(missing_ok=True)
    return stats


def load_map(folder):
    data = np.load(folder / "map.npz")
    infos = {f["i"]: f for f in load_meta(folder)["frames"]}
    with ThreadPoolExecutor(8) as pool:
        kfs = list(pool.map(lambda i: features.extract(load_frame(folder, infos[int(i)])), data["index"]))
    m = slam.Map(kfs, data["poses"], [], features.PlaceIndex([f.desc for f in kfs]))
    m.floor, m.ceiling = float(data["floor"]), float(data["ceiling"])
    return m
