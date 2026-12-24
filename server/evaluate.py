"""Measurements for the report's Table 3.2. Every number comes from data you give;
nothing is filled in. Results are printed and added to results/ as JSON.

  python evaluate.py tum  <TUM sequence folder>            SLAM: ATE RMSE
  python evaluate.py plan <scan folder> <measured.csv>     wall lengths, room areas
  python evaluate.py relocalize <scan folder>              held-out frames of a scan
  python evaluate.py design <scan folder>                  AI designs made in that scan
  python evaluate.py sheet <scan folder> <measured.csv>    blank form to fill with a tape
  python evaluate.py open3d <scan folder>                  our ICP, TSDF, pose graph against Open3D's
  python evaluate.py synthetic                             all of it on the made-up flat
"""
import argparse
import csv
import json
import os
import sys
import time
from pathlib import Path

import cv2
import numpy as np

from maketto_server import geometry as geo, plan, relocalize, slam, store
from maketto_server.frames import Frame

HERE = Path(__file__).resolve().parent


def report(name, facts):
    (HERE / "results").mkdir(exist_ok=True)
    path = HERE / "results" / f"{name}-{time.strftime('%Y%m%d-%H%M%S')}-{os.getpid()}.json"
    path.write_text(json.dumps(facts, indent=2, ensure_ascii=False))
    print(json.dumps(facts, indent=2, ensure_ascii=False), f"\n-> {path}")


# --- SLAM on TUM RGB-D ---------------------------------------------------------

TUM_K = {"freiburg1": (517.3, 516.5, 318.6, 255.3), "freiburg2": (520.9, 521.0, 325.1, 249.7),
         "freiburg3": (535.4, 539.2, 320.1, 247.6)}
TUM_DIST = {"freiburg1": (0.2624, -0.9531, -0.0054, 0.0026, 1.1633),
            "freiburg2": (0.2312, -0.7849, -0.0033, -0.0001, 0.9172), "freiburg3": (0, 0, 0, 0, 0)}


def read_list(path):
    rows = [line.split() for line in path.read_text().splitlines() if line and not line.startswith("#")]
    return np.array([float(r[0]) for r in rows]), [r[1:] for r in rows]


def nearest(times, t, limit):
    k = int(np.abs(times - t).argmin())
    return k if abs(times[k] - t) < limit else None


def tum_frames(folder, every):
    cam = next((k for k in TUM_K if k in str(folder.resolve())), None)
    if cam is None:
        sys.exit("Klasör adı freiburg1/2/3 içermeli (kamera ayarı buradan seçilir).")
    fx, fy, cx, cy = TUM_K[cam]
    K = np.array([[fx, 0, cx], [0, fy, cy], [0, 0, 1]])
    t_rgb, rgb = read_list(folder / "rgb.txt")
    t_d, dep = read_list(folder / "depth.txt")
    for i in range(0, len(rgb), every):
        k = nearest(t_d, t_rgb[i], .02)
        if k is None:
            continue
        gray = cv2.undistort(cv2.imread(str(folder / rgb[i][0]), cv2.IMREAD_GRAYSCALE), K, np.array(TUM_DIST[cam]))
        d = cv2.imread(str(folder / dep[k][0]), cv2.IMREAD_UNCHANGED).astype(np.float32) / 5000
        # Same size as phone LiDAR frames; nearest keeps depth edges clean.
        yield Frame(i, t_rgb[i], gray, cv2.resize(d, (320, 240), interpolation=cv2.INTER_NEAREST),
                    np.array(TUM_K[cam]))


def tum(folder, every, icp=True, loops=True, move=.05, turn=4.0):
    """`move`, `turn`: how far a frame must be from the last keyframe to become
    one. The phone path uses 8 cm / 6 degrees: there ARKit carries the frames
    in between, here nothing does."""
    t0 = time.time()
    m = slam.run(tum_frames(folder, every), use_prior=False, min_move=move, min_turn=turn, icp=icp, loops=loops)
    seconds = time.time() - t0
    t_true, rows = read_list(folder / "groundtruth.txt")
    true = np.array([[float(v) for v in r[:3]] for r in rows])
    pairs = [(p[:3, 3], true[k]) for t, p in m.trajectory if (k := nearest(t_true, t, .02)) is not None]
    est, ref = (np.array(q) for q in zip(*pairs))
    report(f"tum-{folder.name}", {
        "sequence": folder.name, "everyNthFrame": every, "icp": icp, "loopClosure": loops,
        "keyframeEveryCm": round(100 * move, 1), "keyframeEveryDeg": turn, "ateRmseCm": round(100 * slam.ate_rmse(est, ref), 2),
        "posesCompared": len(pairs), "trackedShare": round(m.stats["tracked"] / m.stats["frames"], 3),
        "msPerFrame": round(1000 * seconds / m.stats["frames"], 1), **m.stats})


# --- plan against a tape measure -------------------------------------------------

def lengths(rooms):
    """[(room, wall number, length)] clockwise from each room's longest wall."""
    out = []
    for r in rooms:
        L = [float(np.hypot(w["end"]["x"] - w["start"]["x"], w["end"]["z"] - w["start"]["z"])) for w in r["walls"]]
        out += [(r["name"], i + 1, v) for i, v in enumerate(L)]
    return out


def sheet(folder, path):
    if path.exists():
        sys.exit(f"{path} zaten var; ölçümlerin üzerine yazılmaz.")
    data = json.loads((folder / "plan.json").read_text())
    with path.open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["oda", "ne", "slam", "metre", "roomplan"])
        for room, i, v in lengths(data["rooms"]):
            w.writerow([room, f"duvar {i}", f"{v:.3f}", "", ""])
        for r in data["rooms"]:
            w.writerow([r["name"], "alan", f"{plan.area(r):.2f}", "", ""])
    draw(data["rooms"], path.with_suffix(".png"))
    print(f"{path}: 'metre' sütununa lazer metre ölçüsünü (m, m²), 'roomplan' sütununa RoomPlan planındaki "
          f"aynı ölçüyü yazın. Duvar numaraları {path.with_suffix('.png')} içinde.")


def draw(rooms, path, scale=110):
    pts = np.array([[p["x"], p["z"]] for r in rooms for p in r["floorOutline"]])
    lo = pts.min(0) - .5
    size = np.ceil((pts.max(0) + .5 - lo) * scale).astype(int)
    img = np.full((size[1], size[0], 3), 255, np.uint8)
    at = lambda q: tuple(int(v) for v in np.rint((np.asarray(q) - lo) * scale))
    for r in rooms:
        c = np.mean([[p["x"], p["z"]] for p in r["floorOutline"]], 0)
        cv2.putText(img, r["name"], at(c - [.3, 0]), cv2.FONT_HERSHEY_SIMPLEX, .8, (60, 60, 60), 2, cv2.LINE_AA)
        for i, w in enumerate(r["walls"]):
            a, b = (np.array([w[k]["x"], w[k]["z"]]) for k in ("start", "end"))
            cv2.line(img, at(a), at(b), (65, 65, 40), 4, cv2.LINE_AA)
            m = (a + b) / 2
            cv2.putText(img, str(i + 1), at(m + (c - m) / np.linalg.norm(c - m) * .25 - [.07, -.07]),
                        cv2.FONT_HERSHEY_SIMPLEX, .8, (40, 60, 200), 2, cv2.LINE_AA)
    cv2.imwrite(str(path), img)


def errors(rows, column):
    out = {}
    for kind in ("duvar", "alan"):
        use = [(float(r[column].replace(",", ".")), float(r["metre"].replace(",", "."))) for r in rows
               if r["ne"].startswith(kind) and r[column].strip() and r["metre"].strip()]
        if use:
            e = np.array(use)
            d = np.abs(e[:, 0] - e[:, 1])
            unit = ("meanCm", "maxCm", 100) if kind == "duvar" else ("meanM2", "maxM2", 1)
            out[kind] = {"count": len(e), unit[0]: round(float(d.mean()) * unit[2], 2),
                         unit[1]: round(float(d.max()) * unit[2], 2),
                         "meanPercent": round(100 * float((d / e[:, 1]).mean()), 2)}
    return out


def compare(folder, path):
    with path.open(newline="") as f:
        rows = list(csv.DictReader(f))
    slam_error = errors(rows, "slam")
    if not slam_error:
        sys.exit("'metre' sütunu boş: önce duvarları ölçün.")
    report("plan", {"scan": folder.name, "slam": slam_error, "roomplan": errors(rows, "roomplan") or "girilmedi"})


# --- positioning on frames kept out of the map --------------------------------------

def test_positions(m, rooms, photos, true):
    """`true`: reference poses in the map. Every photo is located twice: by the
    whole method, and by the method with its depth step (ICP) switched off.
    Each of the two says for itself whether it trusts its answer; shares are
    of all photos, so a photo left unanswered counts against."""
    def measure(use_depth):
        rows = []
        for f, T in zip(photos, true):
            place = relocalize.locate(m, f, use_depth=use_depth)
            if not place.reliable:
                rows.append(None)
                continue
            off = geo.inverse(T) @ place.pose
            a, b = relocalize.viewed_wall(place.pose, rooms), relocalize.viewed_wall(T, rooms)
            rows.append((geo.distance(off) < .05 and geo.angle_deg(off) < 5,
                         bool(a and b and a[3]["id"] == b[3]["id"]), geo.distance(off), geo.angle_deg(off)))
        ok = [r for r in rows if r]
        share = lambda k: round(100 * sum(r[k] for r in ok) / len(rows), 1)
        return {"answeredPercent": round(100 * len(ok) / len(rows), 1),
                "within5cm5degPercent": share(0), "rightAreaPercent": share(1),
                "medianCm": round(100 * float(np.median([r[2] for r in ok])), 2) if ok else None,
                "medianDeg": round(float(np.median([r[3] for r in ok])), 2) if ok else None}
    return {"photos": len(photos), **measure(True), "withoutIcp": measure(False)}


def relocalization(folder):
    """Every eighth frame of the scan is kept out of the map and then looked
    for in it. The reference is the pose the full SLAM run gave that frame."""
    infos = store.pick_frames(folder)
    held = {f["i"] for f in infos[4::8]}
    full = slam.run(store.readable(folder, infos), total=len(infos))
    m = slam.run(store.readable(folder, store.carry_gaps(infos, [f for f in infos if f["i"] not in held])))
    pose = {t: p for t, p in full.trajectory}
    common = [(p, pose[t]) for t, p in m.trajectory if t in pose]
    # Both maps start at almost the same place; line them up exactly.
    A = geo.align(np.array([q[:3, 3] for _, q in common]), np.array([p[:3, 3] for p, _ in common]))
    photos = [f for f in store.readable(folder, [f for f in infos if f["i"] in held]) if f.time in pose]
    rooms = json.loads((folder / "plan.json").read_text())["rooms"]
    for f in photos:
        f.prior = None
    report("relocalize", {
        "scan": folder.name, "reference": "SLAM poses of held-out frames",
        "not": "Üst sınırdır: ayrılan her karenin hemen öncesi ve sonrası aynı taramada, aynı ışıkta çekildi ve "
               "haritadadır. Başka bir gün çekilen fotoğraflarda oran daha düşük çıkabilir. Referans bağımsız bir "
               "ölçüm sistemi değil, haritanın kendi pozudur.",
        **test_positions(m, rooms, photos, [A @ pose[f.time] for f in photos])})


# --- AI designs ---------------------------------------------------------------------

def designs(folder):
    """Reads the rows the server wrote; `puan` (1-5) is filled in by people."""
    path = folder / "designs.csv"
    if not path.exists():
        sys.exit("Bu taramada henüz tasarım yapılmamış.")
    with path.open(newline="") as f:
        rows = list(csv.DictReader(f))
    col = lambda k: [float(r[k].replace(",", ".")) for r in rows if r[k].strip()]
    marks = col("puan")
    report("design", {
        "scan": folder.name, "designs": len(rows),
        "outsideChangePercentRawModel": round(100 * float(np.mean(col("disDegisimHam"))), 2),
        "outsideChangePercent": round(100 * float(np.mean(col("disDegisim"))), 2),
        "ratings": len(marks), "meanRating": round(float(np.mean(marks)), 2) if marks else "girilmedi",
        "not": "outsideChangePercent yapım gereği 0'dır: alan dışındaki pikseller özgün fotoğraftan kopyalanır. "
               "Ölçüm olan sayı outsideChangePercentRawModel'dir (modelin birleştirme öncesi ham çıktısı). "
               "Eşyanın alana sığması görselden ölçülmez: sunucu ölçüsü sığmayan eşyayı baştan önermez, görselde "
               "alan dışına taşan kısım da birleştirmede atılır. Modelin eşyayı doğru ölçekte çizip çizmediğini "
               "kullanıcı puanı gösterir."})


# --- the hand-written steps against Open3D's ----------------------------------------

def open3d(folder):
    import crosscheck
    from maketto_server import tsdf
    infos = store.pick_frames(folder)
    m = slam.run(store.readable(folder, infos), total=len(infos))
    report("open3d", {"scan": folder.name, **crosscheck.summary(m, tsdf.fuse(m.keyframes, m.poses))})


# --- everything on the synthetic flat ---------------------------------------------

def synthetic():
    sys.path.insert(0, str(HERE / "tests"))
    import synthetic as syn
    from maketto_server import tsdf
    flat, frames, true = syn.scan(220)
    T = true[:, :3, 3]
    ate = lambda P: round(100 * slam.ate_rmse(np.array(P), T), 2)
    facts = {"note": "YAPAY veri: gerçek ev ölçümü değildir", "ateRmseCm": {
        "phone tracking only": ate([f.prior[:3, 3] for f in frames])}}
    for name, kw in (("ours", {}), ("without ICP", {"icp": False}), ("without loop closure", {"loops": False})):
        m = slam.run(frames, **kw)
        facts["ateRmseCm"][name] = ate([p[:3, 3] for _, p in m.trajectory])
        if not kw:
            ours = m
    p = plan.extract(tsdf.fuse(ours.keyframes, ours.poses), ours.keyframes, ours.poses)
    rooms = plan.to_room_models(p)
    want = [sorted([5.0, 4.0] * 2), sorted([3.5, 4.0] * 2)]                 # larger room first
    got = [sorted(x[2] for x in lengths([r])) for r in sorted(rooms, key=plan.area, reverse=True)]
    if [len(g) for g in got] == [len(w) for w in want]:
        d = [abs(a - b) for g, w in zip(got, want) for a, b in zip(g, w)]
        facts["wallErrorCm"] = {"walls": len(d), "mean": round(100 * float(np.mean(d)), 2), "max": round(100 * max(d), 2)}
    else:
        facts["wallErrorCm"] = f"plan evle aynı değil: odaların duvar sayısı {[len(g) for g in got]}, olması gereken [4, 4]"
    G = geo.align(true[[f.index for f in ours.keyframes]][:, :3, 3], ours.poses[:, :3, 3]) @ syn.FLAT_TO_WORLD
    rng, poses = np.random.default_rng(5), []
    for i in range(40):
        x0, z0, x1, z1 = (syn.LIVING, syn.BEDROOM)[i % 2]
        x, z, a = rng.uniform(x0 + .9, x1 - .9), rng.uniform(z0 + .8, z1 - 1.2), rng.uniform(0, 2 * np.pi)
        poses.append(syn.look([x, rng.uniform(1.2, 1.6), z], [x + 3 * np.cos(a), rng.uniform(.9, 1.5), z + 3 * np.sin(a)]))
    facts["relocalize"] = test_positions(ours, rooms, syn.render(flat, poses, poses, 9), [G @ q for q in poses])
    report("synthetic", facts)


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="what", required=True)
    s = sub.add_parser("tum")
    s.add_argument("folder", type=Path)
    s.add_argument("--every", type=int, default=2)
    s.add_argument("--no-icp", action="store_true")
    s.add_argument("--no-loops", action="store_true")
    s.add_argument("--move", type=float, default=.05, help="yeni anahtar kare için gereken yol (m)")
    s.add_argument("--turn", type=float, default=4.0, help="yeni anahtar kare için gereken dönüş (derece)")
    for name in ("plan", "sheet"):
        s = sub.add_parser(name)
        s.add_argument("folder", type=Path)
        s.add_argument("csv", type=Path)
    sub.add_parser("relocalize").add_argument("folder", type=Path)
    sub.add_parser("design").add_argument("folder", type=Path)
    sub.add_parser("open3d").add_argument("folder", type=Path)
    sub.add_parser("synthetic")
    a = ap.parse_args()
    {"tum": lambda: tum(a.folder, a.every, not a.no_icp, not a.no_loops, a.move, a.turn),
     "plan": lambda: compare(a.folder, a.csv),
     "sheet": lambda: sheet(a.folder, a.csv), "relocalize": lambda: relocalization(a.folder),
     "design": lambda: designs(a.folder), "open3d": lambda: open3d(a.folder), "synthetic": synthetic}[a.what]()
