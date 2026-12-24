"""HTTP API for the phone. Same local network only; every request carries the
pairing code printed at start."""
import base64
import json
import os
import re
import secrets
import threading
import uuid
import zlib
from collections import OrderedDict
from pathlib import Path
from typing import Annotated

import cv2
import numpy as np
from fastapi import Depends, FastAPI, File, Form, Header, HTTPException, Request, UploadFile
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import FileResponse, JSONResponse
from pydantic import BaseModel, Field

from . import design, relocalize
from . import geometry as geo
from .frames import decode_frame
from .store import Store

ROOT = Path(__file__).resolve().parent.parent
FILE_NAME = re.compile(r"(meta\.json|imu\.csv|roomplan\.json|\d{5}\.(jpg|depth|conf))")
MAX_FILE = 60_000_000
MAX_PHOTO = 25_000_000
ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"


def pairing_code(folder: Path):
    """Made once and kept, so the phone pairs a single time."""
    path = folder / "code.txt"
    if not path.exists():
        folder.mkdir(parents=True, exist_ok=True)
        path.write_text("".join(secrets.choice(ALPHABET) for _ in range(10)))
        path.chmod(0o600)
    return path.read_text().strip()


class DesignRequest(BaseModel):
    photo: uuid.UUID
    items: list[str] = Field(min_length=1, max_length=8)
    style: str = "modern"
    note: str = Field("", max_length=500)
    consent: bool = False


class RenderRequest(BaseModel):
    prompt: str = Field(min_length=1, max_length=6000)
    image: str = Field(max_length=30_000_000)
    consent: bool = False


def numbers(pose):
    """ARKit camera-to-world matrix, column by column."""
    return geo.to_arkit(pose).T.ravel().round(6).tolist()


def make_app(data: Path | None = None, gemini=None):
    data = data or Path(os.environ.get("MAKETTO_DATA", ROOT / "data"))
    code = pairing_code(data)
    store = Store(data / "scans")
    photos = OrderedDict()                       # localised photos waiting for a design
    shelf = threading.Lock()                     # photos are put there by several requests at once

    def paired(x_maketto_code: Annotated[str, Header()] = ""):
        if not secrets.compare_digest(x_maketto_code.strip().upper().encode(), code.encode()):
            raise HTTPException(401, "Eşleştirme kodu yanlış.")

    app = FastAPI(title="Maketto", dependencies=[Depends(paired)], docs_url=None, redoc_url=None, openapi_url=None)
    app.state.code, app.state.store = code, store

    @app.exception_handler(design.DesignError)
    async def refused(_, e):
        return JSONResponse({"detail": e.message}, e.code)

    def ready(scan):
        if store.status(scan)["state"] != "ready":
            raise HTTPException(409, "Bu taramanın haritası henüz hazır değil.")

    @app.get("/health")
    def health():
        return {"ok": True, "gemini": design.api_key() is not None, "model": design.CONFIG["image_model"]}

    @app.put("/scans/{scan}/files/{name}", status_code=204)
    async def put_file(scan: uuid.UUID, name: str, request: Request):
        if not FILE_NAME.fullmatch(name):
            raise HTTPException(400, "Bilinmeyen dosya adı.")
        if store.status(scan)["state"] == "processing":
            raise HTTPException(409, "Bu tarama şu anda işleniyor.")
        folder = store.folder(scan)
        folder.mkdir(parents=True, exist_ok=True)
        part = folder / f"{name}.{secrets.token_hex(4)}.part"
        size = 0
        try:
            with part.open("wb") as f:
                async for chunk in request.stream():
                    size += len(chunk)
                    if size > MAX_FILE:
                        raise HTTPException(413, "Dosya çok büyük.")
                    f.write(chunk)
            part.replace(folder / name)          # a cut upload never looks complete
        finally:
            part.unlink(missing_ok=True)

    @app.get("/scans/{scan}")
    def status(scan: uuid.UUID):
        return store.status(scan)

    @app.get("/scans/{scan}/files")
    def files(scan: uuid.UUID):
        folder = store.folder(scan)
        return sorted(p.name for p in folder.iterdir() if FILE_NAME.fullmatch(p.name)) if folder.exists() else []

    @app.post("/scans/{scan}/process", status_code=202)
    def process(scan: uuid.UUID):
        if not (store.folder(scan) / "meta.json").exists():
            raise HTTPException(409, "Tarama dosyaları eksik.")
        store.process(scan)
        return store.status(scan)

    @app.get("/scans/{scan}/plan")
    def get_plan(scan: uuid.UUID):
        ready(scan)
        return store.plan(scan)

    @app.get("/scans/{scan}/surface.ply")
    def surface(scan: uuid.UUID):
        ready(scan)
        return FileResponse(store.folder(scan) / "surface.ply")

    @app.put("/scans/{scan}/plan", status_code=204)
    async def put_plan(scan: uuid.UUID, request: Request):
        ready(scan)
        try:
            rooms = await request.json()
        except ValueError as e:
            raise HTTPException(400, "Plan okunamadı.") from e
        check_rooms(rooms)
        store.save_plan(scan, rooms)

    @app.delete("/scans/{scan}", status_code=204)
    def delete(scan: uuid.UUID):
        store.delete(scan)
        with shelf:
            for k in [k for k, p in photos.items() if p["scan"] == scan]:
                photos.pop(k, None)

    @app.post("/scans/{scan}/localize")
    async def localize(scan: uuid.UUID, info: Annotated[str, Form()], photo: Annotated[UploadFile, File()],
                       depth: Annotated[UploadFile, File()], conf: Annotated[UploadFile | None, File()] = None):
        ready(scan)
        if any((f.size or 0) > MAX_PHOTO for f in (photo, depth, conf) if f):
            raise HTTPException(413, "Fotoğraf çok büyük.")
        jpeg, d = await photo.read(), await depth.read()
        c = await conf.read() if conf else None
        try:
            meta = json.loads(info)
            frame = decode_frame(meta, jpeg, d, c)
            hint = meta.get("mapFromSession")
            if hint is not None and frame.prior is not None:
                hint = np.array(hint, float).reshape(4, 4).T @ frame.prior
            else:
                hint = None
        except (ValueError, KeyError, TypeError, OSError, zlib.error, cv2.error) as e:
            raise HTTPException(400, "Fotoğraf okunamadı.") from e
        return await run_in_threadpool(find, scan, frame, jpeg, hint)

    def find(scan, frame, jpeg, hint):
        m = store.map(scan)
        place = relocalize.locate(m, frame, hint)
        out = {"confidence": round(place.confidence, 2), "reliable": place.reliable, "inliers": place.inliers,
               "icpRmse": None if np.isnan(place.icp_rmse) else round(place.icp_rmse, 4)}
        if not place.reliable:
            return out
        p, fwd = place.pose[[0, 2], 3], place.pose[[0, 2], 2]
        fwd = fwd / (np.linalg.norm(fwd) + 1e-9)
        pt = lambda q: {"x": float(q[0]), "z": float(q[1])}
        out.update(pose=numbers(place.pose), position=pt(p), direction=pt(fwd))
        area = relocalize.viewed_area(place.pose, frame, store.rooms(scan), m.floor)
        if area is None:
            return out
        key = uuid.uuid4()
        with shelf:
            photos[key] = {"scan": scan, "jpeg": jpeg, "frame": frame, "pose": place.pose, "area": area}
            while len(photos) > 12:
                photos.popitem(last=False)
        out["area"] = {
            "photo": str(key).upper(), "wallID": area.wall_id, "roomID": area.room_id,
            "from": pt(area.a), "to": pt(area.b), "normal": pt(area.n), "hit": pt(area.hit),
            "width": area.width, "depth": area.depth, "height": area.height, "distance": area.distance,
            "freeWidth": area.free[1] - area.free[0], "suggestions": design.suggestions(area)}
        return out

    @app.post("/scans/{scan}/design")
    def make_design(scan: uuid.UUID, body: DesignRequest):
        if not body.consent:
            raise HTTPException(400, "Fotoğrafın Google Gemini'ye gönderilmesi için onay gerekli.")
        got = photos.get(body.photo)
        if not got or got["scan"] != scan:
            raise HTTPException(404, "Fotoğraf bulunamadı. Lütfen yeniden çekin.")
        frame = got["frame"]
        image = cv2.imdecode(np.frombuffer(got["jpeg"], np.uint8), cv2.IMREAD_COLOR)
        mask = relocalize.area_mask(got["area"], got["pose"], frame)
        final, facts = design.create(image, mask, got["area"], got["pose"], frame.K,
                                     body.items, body.style, body.note, gemini)
        design.log(store.folder(scan) / "designs.csv", facts)
        # PNG: a JPEG would alter the pixels we promise not to touch.
        png = cv2.imencode(".png", final)[1].tobytes()
        return {"image": base64.b64encode(png).decode(), **facts}

    @app.post("/render")
    def render(body: RenderRequest):
        """A 3D view of the plan, repainted as a photo. Keeps the key off the phone."""
        if not body.consent:
            raise HTTPException(400, "Görüntünün Google Gemini'ye gönderilmesi için onay gerekli.")
        try:
            image = cv2.imdecode(np.frombuffer(base64.b64decode(body.image, validate=True), np.uint8), cv2.IMREAD_COLOR)
        except (ValueError, cv2.error):
            image = None
        if image is None:
            raise HTTPException(400, "Görüntü okunamadı.")
        out = design.ask_gemini(body.prompt, image, client=gemini)
        return {"image": base64.b64encode(cv2.imencode(".png", out)[1].tobytes()).decode()}

    return app


def check_rooms(rooms):
    def number(v):
        if not np.isfinite(float(v)):
            raise ValueError
    try:
        for r in rooms:
            r["id"]
            for w in r["walls"]:
                w["id"], number(w["height"])
                for q in (w["start"], w["end"]):
                    number(q["x"]), number(q["z"])
            for o in r["openings"]:
                o["onWallId"], o["type"], number(o["offset"]), number(o["width"])
    except (KeyError, TypeError, ValueError) as e:
        raise HTTPException(400, "Plan okunamadı.") from e
