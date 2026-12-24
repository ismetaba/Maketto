import base64

import cv2
import httpx
import numpy as np
import pytest

from maketto_server import design, relocalize


def area(width=3.0, free=(0, 3.0), depth=1.0, window=None):
    z = np.zeros(2)
    return relocalize.Area("w", "r", z, np.array([width, 0.0]), np.array([0, 1.0]), depth, 0.0, 2.6, free, window, z, 3)


def fits(a):
    return {s["id"]: s["fits"] for s in design.suggestions(a)}


def test_only_pieces_that_fit():
    small = fits(area(1.0, (0, 1.0)))
    assert not small["sofa3"] and small["bookcase"] and small["lamp"]
    assert not fits(area(depth=.5))["sofa3"]
    assert not fits(area(free=(1, 1.5)))["armchair"] and fits(area(free=(1, 1.5)))["painting"]


def test_window_stays_uncovered():
    f = fits(area(2.0, (0, 2.0), window={"from": .3, "to": 1.7, "sill": .9}))
    assert not f["wardrobe"] and not f["painting"] and f["console"]


def test_pieces_must_fit_together():
    a = area(2.6, (0, 2.6))
    assert len(design.check(a, ["sofa3", "painting"])) == 2
    with pytest.raises(design.DesignError) as e:
        design.check(a, ["sofa3", "armchair"])
    assert e.value.code == 422
    with pytest.raises(design.DesignError):
        design.check(a, ["spaceship"])


def test_nothing_outside_the_mask_changes():
    rng = np.random.default_rng(0)
    photo, result = rng.integers(0, 255, (2, 240, 320, 3), dtype=np.uint8)
    mask = np.zeros((240, 320), np.uint8)
    mask[60:200, 80:260] = 255
    out = design.blend(photo, result, mask)
    assert np.array_equal(out[mask == 0], photo[mask == 0])
    assert np.array_equal(out[120, 160], result[120, 160])
    assert design.outside_change(photo, out, mask) == 0 < design.outside_change(photo, result, mask)


def test_prompt_carries_measures_and_flattens_notes():
    a = area(2.6, (0, 2.6))
    text = design.prompt(a, design.check(a, ["sofa3"]), "nonsense", "açık\ntonlar")
    assert "260 cm wide" in text and "220 cm wide, 90 cm deep" in text
    assert "Style: modern" in text and "açık tonlar" in text


def fake(status, body):
    return httpx.Client(transport=httpx.MockTransport(lambda r: httpx.Response(status, json=body)))


def test_gemini_errors(monkeypatch):
    monkeypatch.setenv("GEMINI_API_KEY", "test")
    img, mask = np.zeros((8, 8, 3), np.uint8), np.zeros((8, 8), np.uint8)
    gone = {"error": {"message": "models/x is not found for API version v1beta"}}
    for status, body, said in ((400, {"error": {"message": "API key not valid"}}, "anahtarı kabul"),
                               (429, {"error": {"message": "limit: 0"}}, "sınırına ulaşıldı.*limit: 0"),
                               (404, gone, "modelini kullanamıyor.*config.toml.*not found"),
                               (403, {"error": "odd"}, "modelini kullanamıyor"),
                               (400, {"error": {"message": "bad request"}}, r"hata verdi \(400\). bad request"),
                               (500, [], r"hata verdi \(500\)"),
                               (200, {"promptFeedback": {"blockReason": "SAFETY"}}, r"üretmedi \(SAFETY\)"),
                               (200, {"candidates": [{"finishReason": "NO_IMAGE"}]}, r"üretmedi \(NO_IMAGE\)"),
                               (200, {"candidates": [{"content": {"parts": [{"text": "sorry"}]}, "finishReason": "STOP"}]},
                                "üretmedi. Notu")):
        with pytest.raises(design.DesignError, match=said):
            design.ask_gemini("x", img, mask, fake(status, body))


def test_picture_shape_is_asked_for():
    assert design.shape_name(np.zeros((720, 960, 3))) == "4:3"       # the phone's photo as taken
    assert design.shape_name(np.zeros((960, 720, 3))) == "3:4"       # turned upright
    assert design.shape_name(np.zeros((1080, 1920, 3))) == "16:9"
    assert design.shape_name(np.zeros((500, 510, 3))) == "1:1"


def test_model_that_cannot_be_told_the_shape_is_asked_again_without(monkeypatch):
    monkeypatch.setenv("GEMINI_API_KEY", "test")
    asked = []

    def reply(request):
        import json
        asked.append(json.loads(request.content)["generationConfig"])
        if "imageConfig" in asked[-1]:
            return httpx.Response(400, json={"error": {"message": "Unknown name imageConfig"}})
        png = base64.b64encode(cv2.imencode(".png", np.full((8, 8, 3), 9, np.uint8))[1]).decode()
        return httpx.Response(200, json={"candidates": [{"content": {"parts": [{"inlineData": {"data": png}}]}}]})
    out = design.ask_gemini("hi", np.zeros((8, 8, 3), np.uint8), None, httpx.Client(transport=httpx.MockTransport(reply)))
    assert out[0, 0, 0] == 9
    assert asked == [{"responseModalities": ["TEXT", "IMAGE"], "imageConfig": {"aspectRatio": "1:1"}},
                     {"responseModalities": ["TEXT", "IMAGE"]}]


def test_gemini_request(monkeypatch):
    monkeypatch.setenv("GEMINI_API_KEY", "test")
    seen = {}

    def reply(request):
        import json
        seen.update(json.loads(request.content), key=request.headers["x-goog-api-key"], url=str(request.url))
        png = base64.b64encode(cv2.imencode(".png", np.full((8, 8, 3), 7, np.uint8))[1]).decode()
        return httpx.Response(200, json={"candidates": [{"content": {"parts": [
            {"text": "ok"}, {"inlineData": {"mimeType": "image/png", "data": png}}]}}]})
    out = design.ask_gemini("hi", np.zeros((8, 8, 3), np.uint8), np.zeros((8, 8), np.uint8),
                            httpx.Client(transport=httpx.MockTransport(reply)))
    assert out[0, 0, 0] == 7
    assert seen["key"] == "test" and "test" not in seen["url"]
    parts = seen["contents"][0]["parts"]
    assert parts[0] == {"text": "hi"} and [p["inlineData"]["mimeType"] for p in parts[1:]] == ["image/jpeg", "image/png"]
    assert seen["generationConfig"] == {"responseModalities": ["TEXT", "IMAGE"], "imageConfig": {"aspectRatio": "1:1"}}
    assert seen["url"].endswith(f"/v1beta/models/{design.CONFIG['image_model']}:generateContent")


def test_between_two_windows():
    """A window at each end of the wall leaves the stretch between them free."""
    each = [{"from": .2, "to": .8, "sill": .9}, {"from": 3.2, "to": 3.8, "sill": .9}]
    f = fits(area(4.0, (0, 4.0), window={"from": .2, "to": 3.8, "sill": .9, "each": each}))
    assert f["bookcase"] and f["wardrobe"] and f["painting"] and f["mirror"]
    # Too little wall between them for a wide piece; a low one stays under the sills.
    close = [{"from": .2, "to": 1.6, "sill": .9}, {"from": 2.4, "to": 3.8, "sill": .9}]
    f = fits(area(4.0, (0, 4.0), window={"from": .2, "to": 3.8, "sill": .9, "each": close}))
    assert not f["wardrobe"] and not f["painting"] and f["console"]
