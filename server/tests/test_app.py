"""The whole trip a phone makes, over HTTP, with a stand-in for Gemini."""
import base64
import json
import threading
import time
import uuid

import cv2
import httpx
import numpy as np
import pytest
from fastapi.testclient import TestClient

import evaluate
import synthetic as syn
from maketto_server import design, geometry as geo, store
from maketto_server.app import make_app
from maketto_server.frames import deflate


def paint(request):
    """Pretend model: a brown block in the middle, and a slight tint all over."""
    parts = json.loads(request.content)["contents"][0]["parts"]
    img = cv2.imdecode(np.frombuffer(base64.b64decode(parts[1]["inlineData"]["data"]), np.uint8), 1)
    h, w = img.shape[:2]
    img = np.clip(img.astype(int) + 18, 0, 255).astype(np.uint8)
    img[h // 2:h * 2 // 3, w // 3:w * 2 // 3] = (30, 60, 110)
    data = base64.b64encode(cv2.imencode(".png", img)[1]).decode()
    return httpx.Response(200, json={"candidates": [{"content": {"parts": [{"inlineData": {
        "mimeType": "image/png", "data": data}}]}}]})


@pytest.fixture(scope="module")
def client(tmp_path_factory):
    app = make_app(tmp_path_factory.mktemp("data"), httpx.Client(transport=httpx.MockTransport(paint)))
    return TestClient(app, headers={"X-Maketto-Code": app.state.code})


@pytest.fixture(scope="module")
def scan(client, home, tmp_path_factory):
    folder = tmp_path_factory.mktemp("phone")
    syn.write_scan(folder, home.frames)
    sid = str(uuid.uuid4())
    for p in folder.iterdir():
        assert client.put(f"/scans/{sid}/files/{p.name}", content=p.read_bytes()).status_code == 204
    assert client.get(f"/scans/{sid}").json()["state"] == "uploading"
    assert client.get(f"/scans/{sid}/plan").status_code == 409
    assert client.post(f"/scans/{sid}/process").status_code == 202
    for _ in range(3000):                        # a busy computer takes minutes over it
        s = client.get(f"/scans/{sid}").json()
        if s["state"] != "processing":
            break
        time.sleep(.1)
    assert s["state"] == "ready", s
    return sid


def shoot(client, sid, frame, **extra):
    mm = np.rint(frame.depth * 1000).astype(np.uint16)
    info = {"i": 0, "t": 0, "K": frame.K.tolist(), "size": [960, 720], "depthSize": [256, 192],
            "pose": geo.to_arkit(frame.prior).T.ravel().tolist(), **extra}
    jpeg = cv2.imencode(".jpg", cv2.cvtColor(frame.gray, cv2.COLOR_GRAY2BGR))[1].tobytes()
    return client.post(f"/scans/{sid}/localize", data={"info": json.dumps(info)},
                       files={"photo": jpeg, "depth": deflate(mm), "conf": deflate(np.full(mm.shape, 2, np.uint8))})


def test_code_is_required(client):
    assert client.get("/health").json()["ok"]
    assert client.get("/health", headers={"X-Maketto-Code": "WRONG"}).status_code == 401
    bare = TestClient(client.app)
    assert bare.get("/health").status_code == 401
    assert bare.put(f"/scans/{uuid.uuid4()}/files/meta.json", content=b"{}").status_code == 401


def test_only_known_files(client):
    sid = uuid.uuid4()
    for name in ("..%2F..%2Fcode.txt", "status.json", "1.jpg", "00001.exe"):
        assert client.put(f"/scans/{sid}/files/{name}", content=b"x").status_code in (400, 404, 405)
    assert client.put("/scans/not-an-id/files/meta.json", content=b"x").status_code == 422
    assert client.post(f"/scans/{sid}/process").status_code == 409


def test_short_scan_fails_politely(client):
    sid = uuid.uuid4()
    client.put(f"/scans/{sid}/files/meta.json", content=b'{"frames": []}')
    client.post(f"/scans/{sid}/process")
    for _ in range(100):
        s = client.get(f"/scans/{sid}").json()
        if s["state"] == "failed":
            break
        time.sleep(.05)
    assert "kısa" in s["error"]


def test_plan(client, scan):
    p = client.get(f"/scans/{scan}/plan").json()
    assert len(p["rooms"]) == 2 and abs(p["stats"]["area"] - 34) < .6
    assert client.get(f"/scans/{scan}/surface.ply").content.startswith(b"ply")


def test_locate_then_design(client, scan, home, monkeypatch, tmp_path):
    monkeypatch.setattr(design, "api_key", lambda: "test")
    f, _ = home.photo([2.6, 1.45, 1.4], [1.5, 1.2, 4])
    r = shoot(client, scan, f).json()
    assert r["reliable"] and len(r["pose"]) == 16
    a = r["area"]
    ask = {"photo": a["photo"], "items": ["console", "painting"], "style": "japandi"}
    assert client.post(f"/scans/{scan}/design", json=ask).status_code == 400          # no consent
    d = client.post(f"/scans/{scan}/design", json={**ask, "consent": True})
    assert d.status_code == 200, d.text
    d = d.json()
    img = cv2.imdecode(np.frombuffer(base64.b64decode(d["image"]), np.uint8), 1)
    assert img.shape == (960, 720, 3)                                                 # upright
    assert d["outsideChange"] == 0 < d["outsideChangeRaw"]
    assert client.post(f"/scans/{uuid.uuid4()}/design", json={**ask, "consent": True}).status_code == 404

    # Its numbers are kept for the evaluation.
    monkeypatch.setattr(evaluate, "HERE", tmp_path)
    evaluate.designs(client.app.state.store.folder(scan))
    facts = json.loads(next((tmp_path / "results").glob("design-*.json")).read_text())
    assert facts["designs"] == 1 and facts["meanRating"] == "girilmedi"
    assert facts["outsideChangePercent"] == 0 < facts["outsideChangePercentRawModel"]

    # A bare wall afterwards, carried by the phone's own tracking.
    bare, _ = home.photo([6.9, 1.4, 1.8], [6.2, 1.5, 4])
    assert not shoot(client, scan, bare).json()["reliable"]
    to_map = np.array(r["pose"]).reshape(4, 4).T @ np.linalg.inv(geo.to_arkit(f.prior))
    r = shoot(client, scan, bare, mapFromSession=to_map.T.ravel().tolist()).json()
    assert r["reliable"] and r["area"]["roomID"] != a["roomID"]


def test_edited_plan_is_used(client, scan, home):
    rooms = client.get(f"/scans/{scan}/plan").json()["rooms"]
    assert client.put(f"/scans/{scan}/plan", json=[{"nope": 1}]).status_code == 400
    assert client.put(f"/scans/{scan}/plan", content=b'[{"id": ').status_code == 400       # cut off on the way
    tall = json.loads(json.dumps(rooms[:1]))
    tall[0]["walls"][0]["height"] = float("nan")
    assert client.put(f"/scans/{scan}/plan", content=json.dumps(tall)).status_code == 400
    assert not (client.app.state.store.folder(scan) / "edited.json").exists()
    assert client.put(f"/scans/{scan}/plan", json=rooms[:1]).status_code == 204
    f, _ = home.photo([2.6, 1.45, 1.4], [1.5, 1.2, 4])
    assert shoot(client, scan, f).json()["area"]["roomID"] == rooms[0]["id"]


def test_bad_photo(client, scan):
    r = client.post(f"/scans/{scan}/localize", data={"info": "{}"}, files={"photo": b"x", "depth": b"y"})
    assert r.status_code == 400
    frame = syn.render(syn.Flat(), [syn.look([2, 1.4, 2], [2, 1.4, 4])], [np.eye(4)])[0]
    info = {"i": 0, "t": 0, "K": frame.K.tolist(), "depthSize": [256, 192]}
    r = client.post(f"/scans/{scan}/localize", data={"info": json.dumps(info)},
                    files={"photo": cv2.imencode(".jpg", frame.gray)[1].tobytes(), "depth": b"\xff\xff\xff"})
    assert r.status_code == 400


def test_delete(client):
    sid = uuid.uuid4()
    client.put(f"/scans/{sid}/files/meta.json", content=b"{}")
    # A status file cut off while it was written reads as "send it again", not as a crash.
    (client.app.state.store.folder(sid) / "status.json").write_text('{"state": "rea')
    assert client.get(f"/scans/{sid}").json()["state"] == "uploading"
    assert client.delete(f"/scans/{sid}").status_code == 204
    assert client.get(f"/scans/{sid}").json()["state"] == "empty"


def test_delete_while_working(client, tmp_path, home, monkeypatch):
    sid, go = uuid.uuid4(), threading.Event()
    monkeypatch.setattr(store, "build", lambda *a, **k: go.wait(5) and {})
    client.put(f"/scans/{sid}/files/meta.json", content=b"{}")
    client.post(f"/scans/{sid}/process")
    assert client.delete(f"/scans/{sid}").status_code == 204
    go.set()
    for _ in range(100):
        if client.get(f"/scans/{sid}").json()["state"] == "empty":
            break
        time.sleep(.02)
    assert not client.app.state.store.folder(sid).exists()       # no home pictures left behind


def test_damaged_pictures_are_skipped(home, tmp_path):
    syn.write_scan(tmp_path, home.frames[:14])
    (tmp_path / "00003.jpg").write_bytes(b"")
    (tmp_path / "00005.depth").write_bytes(b"\x01\x02")
    infos = store.pick_frames(tmp_path)
    assert [f.index for f in store.readable(tmp_path, infos)] == [i for i in range(14) if i not in (3, 5)]


def test_lost_position_mark_passes_to_the_next_frame_kept(home, tmp_path):
    """The frame the phone marked may be left out or unreadable; the jump is still there."""
    every = [{"i": i, "t": float(i)} for i in range(8)]
    every[3]["gap"] = True
    kept = [f for f in every if f["i"] not in (3, 4)]
    assert [f["i"] for f in store.carry_gaps(every, kept) if f.get("gap")] == [5]
    assert [f["i"] for f in store.carry_gaps(every, every) if f.get("gap")] == [3]
    assert "gap" not in every[5]                                 # the scan's own records stay as written

    syn.write_scan(tmp_path, home.frames[:14])
    meta = json.loads((tmp_path / "meta.json").read_text())
    for f in meta["frames"]:
        f["gap"] = f["i"] in (5, 9)
    (tmp_path / "meta.json").write_text(json.dumps(meta))
    (tmp_path / "00005.depth").write_bytes(b"\x01\x02")           # read, then found damaged
    (tmp_path / "00009.jpg").unlink()                             # never arrived
    infos = store.pick_frames(tmp_path)
    assert [f.index for f in store.readable(tmp_path, infos) if f.gap] == [6, 10]


def test_render(client, monkeypatch):
    monkeypatch.setattr(design, "api_key", lambda: "test")
    png = base64.b64encode(cv2.imencode(".png", np.full((60, 90, 3), 200, np.uint8))[1]).decode()
    assert client.post("/render", json={"prompt": "x", "image": png}).status_code == 400
    r = client.post("/render", json={"prompt": "x", "image": png, "consent": True})
    assert r.status_code == 200 and base64.b64decode(r.json()["image"]).startswith(b"\x89PNG")
    assert client.post("/render", json={"prompt": "x", "image": "??", "consent": True}).status_code == 400
