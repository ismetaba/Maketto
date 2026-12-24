"""Furnish only the area in view: pick pieces that really fit, let Gemini paint
them, then paste its picture back through the mask so nothing else changes."""
import base64
import csv
import os
import time
import tomllib
from pathlib import Path

import cv2
import httpx
import numpy as np

from . import geometry as geo
from .relocalize import project

ROOT = Path(__file__).resolve().parent.parent
CONFIG = tomllib.loads((ROOT / "config.toml").read_text())
URL = "https://generativelanguage.googleapis.com/v1beta/models/{}:generateContent"

# id, Turkish name, English name, width, depth, height (metres), stands on
PIECES = [
    ("sofa3", "Üçlü koltuk", "three-seat sofa", 2.20, .90, .85, "floor"),
    ("sofa2", "İkili koltuk", "two-seat sofa", 1.60, .85, .85, "floor"),
    ("armchair", "Berjer", "armchair", .80, .80, .95, "floor"),
    ("tv", "TV ünitesi", "low TV unit", 1.80, .40, .50, "floor"),
    ("console", "Dresuar", "console table", 1.20, .35, .80, "floor"),
    ("sideboard", "Konsol dolap", "sideboard", 1.60, .45, .80, "floor"),
    ("bookcase", "Kitaplık", "bookcase", .90, .30, 1.90, "floor"),
    ("desk", "Çalışma masası", "desk with a chair", 1.20, .60, .75, "floor"),
    ("dining", "Yemek masası", "dining table with chairs", 1.60, .90, .75, "floor"),
    ("wardrobe", "Gardırop", "wardrobe", 1.50, .60, 2.10, "floor"),
    ("dresser", "Şifonyer", "dresser", 1.00, .45, .85, "floor"),
    ("lamp", "Lambader", "floor lamp", .40, .40, 1.60, "floor"),
    ("plant", "Saksı bitkisi", "potted plant", .45, .45, 1.10, "floor"),
    ("painting", "Tablo", "framed painting", .90, .04, .70, "wall"),
    ("mirror", "Duvar aynası", "wall mirror", .70, .04, .90, "wall"),
    ("shelf", "Duvar rafı", "floating shelf", 1.00, .25, .30, "wall"),
]
STYLES = {"modern", "scandinavian", "japandi", "industrial", "classic", "bohemian"}
SHAPES = ("1:1", "2:3", "3:2", "3:4", "4:3", "4:5", "5:4", "9:16", "16:9", "21:9")    # width:height the models offer
CLEARANCE = .05


class DesignError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code, self.message = code, message


def suggestions(area):
    """Every piece with whether it fits this area, and why not."""
    free = area.free[1] - area.free[0]
    out = []
    for pid, tr, _, w, d, h, on in PIECES:
        why = None
        room = area.width if on == "wall" else free
        if w + 2 * CLEARANCE > room:
            why = f"Genişlik sığmıyor: {w * 100:.0f} cm gerekli, {room * 100:.0f} cm var."
        elif on == "floor" and d + CLEARANCE > area.depth:
            why = f"Derinlik sığmıyor: {d * 100:.0f} cm gerekli, {area.depth * 100:.0f} cm var."
        elif h > area.height - .05:
            why = "Tavana sığmıyor."
        elif area.window and not _beside_window(area, w, h, on):
            why = "Pencereyi kapatıyor."
        out.append({"id": pid, "name": tr, "width": w, "depth": d, "height": h, "on": on,
                    "fits": why is None, "reason": why})
    return out


def _beside_window(area, w, h, on):
    """Whether the piece has room left of, right of or between the windows; a
    piece standing on the floor may also stay under a sill."""
    lo, hi = area.free if on == "floor" else (0, area.width)
    need = w + 2 * CLEARANCE
    for win in sorted(area.window.get("each", [area.window]), key=lambda v: v["from"]):
        if on == "floor" and h <= win["sill"]:
            continue                                # fits under the sill
        if min(win["from"], hi) - lo >= need:
            return True
        lo = max(lo, win["to"])
    return hi - lo >= need


def check(area, ids):
    """Chosen pieces, refused as a whole when they do not fit side by side."""
    by_id = {s["id"]: s for s in suggestions(area)}
    chosen = []
    for i in dict.fromkeys(ids):
        if i not in by_id:
            raise DesignError(400, "Bilinmeyen eşya.")
        if not by_id[i]["fits"]:
            raise DesignError(422, f"{by_id[i]['name']}: {by_id[i]['reason']}")
        chosen.append(by_id[i])
    if not chosen:
        raise DesignError(400, "En az bir eşya seçin.")
    used = sum(c["width"] + CLEARANCE for c in chosen if c["on"] == "floor")
    free = area.free[1] - area.free[0]
    if used > free:
        raise DesignError(422, f"Seçilen eşyalar yan yana sığmıyor: {used * 100:.0f} cm gerekli, "
                               f"{free * 100:.0f} cm boş yer var.")
    return chosen


def prompt(area, chosen, style, note):
    names = {p[0]: p[2] for p in PIECES}
    cm = lambda v: f"{v * 100:.0f} cm"
    lines = [
        "Edit the first image, a photo of a real room. The second image is a mask of the same photo: "
        "change ONLY the white region and keep everything in the black region exactly as it is.",
        f"The white region is a stretch of wall {cm(area.width)} wide and {cm(area.height)} high, with "
        f"{cm(area.depth)} of floor in front of it. Use these real sizes to scale the furniture.",
        "Add exactly these pieces, against that wall and fully inside the white region:",
    ]
    lines += [f"- {names[c['id']]}: {cm(c['width'])} wide, {cm(c['depth'])} deep, {cm(c['height'])} high"
              + (", hung on the wall" if c["on"] == "wall" else ", standing on the floor") for c in chosen]
    if area.window:
        lines.append("Do not cover the window.")
    lines.append(f"Style: {style if style in STYLES else 'modern'}. Photorealistic, matching the photo's camera "
                 "angle, perspective and light, with natural shadows. No people, text or watermarks. "
                 "Return the whole photo at the same framing.")
    note = " ".join(note.split())[:300]
    if note:
        lines.append(f"Wishes from the owner: {note}")
    return "\n".join(lines)


def api_key():
    if key := os.environ.get("GEMINI_API_KEY", "").strip():
        return key
    env = ROOT / ".env"
    if env.exists():
        for line in env.read_text().splitlines():
            name, _, value = line.partition("=")
            if name.strip() == "GEMINI_API_KEY":
                return value.strip().strip("'\"") or None
    return None


def shape_name(image):
    """The picture shape to ask for: the offered one nearest the photo's own.
    Left to itself a model may answer with a square picture."""
    h, w = image.shape[:2]
    wide = lambda name: int(name.split(":")[0]) / int(name.split(":")[1])
    return min(SHAPES, key=lambda name: abs(np.log(wide(name) * h / w)))


def ask_gemini(text, photo, mask=None, client=None):
    key = api_key()
    if not key:
        raise DesignError(503, "Sunucuda Gemini anahtarı yok. server/.env dosyasına ekleyin.")
    part = lambda img, ext, mime: {"inlineData": {"mimeType": mime, "data": base64.b64encode(
        cv2.imencode(ext, img, [cv2.IMWRITE_JPEG_QUALITY, 92])[1].tobytes()).decode()}}
    images = [part(photo, ".jpg", "image/jpeg")] + ([part(mask, ".png", "image/png")] if mask is not None else [])
    setup = {"responseModalities": ["TEXT", "IMAGE"], "imageConfig": {"aspectRatio": shape_name(photo)}}
    body = {"contents": [{"parts": [{"text": text}, *images]}], "generationConfig": setup}
    model = CONFIG["image_model"]
    client = client or httpx.Client(timeout=180)
    while True:
        try:
            r = client.post(URL.format(model), json=body, headers={"x-goog-api-key": key})
        except httpx.HTTPError:
            raise DesignError(502, "Gemini'ye ulaşılamadı. Bilgisayarın internet bağlantısını kontrol edin.")
        try:
            reply = r.json()
        except ValueError:
            reply = {}
        reply = reply if isinstance(reply, dict) else {}
        error = reply.get("error")
        said = " ".join(str(error.get("message", "") if isinstance(error, dict) else "").split())[:200]
        if r.status_code == 400 and "imageConfig" in setup and "api key" not in said.lower():
            del setup["imageConfig"]                # a model that cannot be told the shape: ask without
            continue
        break
    if r.status_code != 200:
        if r.status_code == 401 or "api key" in said.lower():
            raise DesignError(502, "Gemini anahtarı kabul edilmedi. server/.env dosyasını kontrol edin.")
        if r.status_code == 429:
            raise DesignError(502, "Gemini kullanım sınırına ulaşıldı. Bu model ücretsiz anahtarlarda kapalı olabilir: "
                                   f"Google AI Studio'da faturalandırmayı açın ya da bir süre sonra deneyin. {said}".strip())
        if r.status_code in (403, 404):
            raise DesignError(502, f"Bu anahtar {model} modelini kullanamıyor. server/config.toml dosyasındaki "
                                   f"image_model satırına başka bir görsel modeli yazıp sunucuyu yeniden başlatın. {said}".strip())
        raise DesignError(502, f"Gemini hata verdi ({r.status_code}). {said}".strip())
    answers = [c for c in reply.get("candidates") or [] if isinstance(c, dict)]
    for cand in answers:
        for p in (cand.get("content") or {}).get("parts") or []:
            data = p.get("inlineData") or p.get("inline_data")
            if data:
                img = cv2.imdecode(np.frombuffer(base64.b64decode(data["data"]), np.uint8), cv2.IMREAD_COLOR)
                if img is not None:
                    return img
    why = (reply.get("promptFeedback") or {}).get("blockReason") or next(
        (c["finishReason"] for c in answers if c.get("finishReason") not in (None, "STOP")), None)
    raise DesignError(502, "Gemini bu istek için görsel üretmedi" + (f" ({why})" if why else "")
                      + ". Notu ya da eşyaları değiştirip deneyin.")


def upright_turns(pose):
    """Quarter turns (cv2 clockwise) that put world up at the top of the photo."""
    up = pose[1, :3]                                # world +Y in camera axes (x right, y down)
    return int(np.round(np.degrees(np.arctan2(-up[0], -up[1])) / 90)) % 4


def line_up(result, photo, mask):
    """Models return other sizes and shift by a few pixels: undo that using the
    part of the picture that should not have changed."""
    h, w = photo.shape[:2]
    result = cv2.resize(result, (w, h), interpolation=cv2.INTER_AREA)
    k = 480 / max(h, w)
    small = lambda im: cv2.GaussianBlur(cv2.cvtColor(
        cv2.resize(im, None, fx=k, fy=k, interpolation=cv2.INTER_AREA), cv2.COLOR_BGR2GRAY), (5, 5), 0)
    a, b = small(photo), small(result)
    keep = cv2.resize(255 - mask, a.shape[::-1], interpolation=cv2.INTER_NEAREST)
    M = np.eye(2, 3, dtype=np.float32)
    try:
        _, M = cv2.findTransformECC(a, b, M, cv2.MOTION_AFFINE, (3, 60, 1e-5), keep, 5)
    except cv2.error:
        return result
    if np.abs(M[:, :2] - np.eye(2)).max() > .08 or np.abs(M[:, 2]).max() > 40:
        return result
    M[:, 2] /= k
    return cv2.warpAffine(result, M, (w, h), flags=cv2.INTER_LINEAR | cv2.WARP_INVERSE_MAP,
                          borderMode=cv2.BORDER_REPLICATE)


def blend(photo, result, mask):
    """Inside the mask the design, outside it the photo's own pixels, untouched."""
    size = max(3, round(max(photo.shape[:2]) / 160)) | 1
    inner = cv2.erode(mask, np.ones((size, size), np.uint8), borderType=cv2.BORDER_REPLICATE)
    alpha = cv2.GaussianBlur(inner.astype(np.float32) / 255, (size, size), 0)
    alpha = np.where(mask > 0, alpha, 0)[..., None]
    out = np.rint(photo * (1 - alpha) + result * alpha).astype(np.uint8)
    return np.where(mask[..., None] > 0, out, photo)


def outside_change(photo, other, mask):
    """Share of pixels outside the mask that visibly changed (0-1)."""
    out = mask == 0
    diff = np.abs(photo.astype(int) - other.astype(int)).max(2)
    return float((diff[out] > 12).mean()) if out.any() else 0.0


def painted_width(photo, final, mask, area, pose, K):
    """How wide the painted pieces came out, in metres: the change's outline is
    laid onto the plane they stand in (just in front of the wall)."""
    diff = np.abs(photo.astype(int) - final.astype(int)).max(2)
    m = ((diff > 25) & (mask > 0)).astype(np.uint8)
    m = cv2.morphologyEx(m, cv2.MORPH_OPEN, np.ones((7, 7), np.uint8))
    v, u = np.nonzero(m)
    if len(u) < 200:
        return None
    rays = np.stack([(u - K[2]) / K[0], (v - K[3]) / K[1], np.ones(len(u))], 1) @ pose[:3, :3].T
    p = pose[:3, 3]
    denom = rays[:, [0, 2]] @ area.n
    s = ((area.a + area.n * min(.4, area.depth / 2) - p[[0, 2]]) @ area.n) / np.where(np.abs(denom) < 1e-6, 1e-6, denom)
    at = (p[[0, 2]] + rays[:, [0, 2]] * s[:, None] - area.a) @ ((area.b - area.a) / area.width)
    at = at[(s > 0) & (at > -.5) & (at < area.width + .5)]
    if len(at) < 200:
        return None
    lo, hi = np.percentile(at, [1, 99])
    return float(hi - lo)


def create(photo, mask, area, pose, K, ids, style, note, client=None):
    """`photo` BGR and `mask` as the camera saw them. Returns upright picture + numbers."""
    chosen = check(area, ids)
    turns = upright_turns(pose)
    turn = lambda im: np.ascontiguousarray(np.rot90(im, -turns))
    up, up_mask = turn(photo), turn(mask)
    raw = line_up(ask_gemini(prompt(area, chosen, style, note), up, up_mask, client), up, up_mask)
    final = blend(up, raw, up_mask)
    width = painted_width(photo, np.ascontiguousarray(np.rot90(final, turns)), mask, area, pose, K)
    return final, {
        "items": [{k: c[k] for k in ("id", "name", "width", "depth", "height")} for c in chosen],
        "model": CONFIG["image_model"],
        "paintedWidth": None if width is None else round(width, 2),
        "areaWidth": round(area.width, 2),
        "outsideChangeRaw": round(outside_change(up, raw, up_mask), 4),
        "outsideChange": round(outside_change(up, final, up_mask), 4),
    }


LOG = ["zaman", "model", "esyalar", "alanGenislik", "boyananGenislik", "disDegisimHam", "disDegisim", "puan"]


def log(path, facts):
    """One row per design for the evaluation; numbers only, no pictures. The
    person fills in `puan` (1-5)."""
    new = not path.exists()
    with path.open("a", newline="") as f:
        w = csv.writer(f)
        if new:
            w.writerow(LOG)
        w.writerow([time.strftime("%Y-%m-%d %H:%M:%S"), facts["model"], "+".join(i["id"] for i in facts["items"]),
                    facts["areaWidth"], facts["paintedWidth"] or "", facts["outsideChangeRaw"], facts["outsideChange"], ""])
