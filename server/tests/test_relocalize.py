import numpy as np

from conftest import error
from maketto_server import geometry as geo, relocalize


def test_photo_of_a_textured_spot(home):
    f, true = home.photo([2.6, 1.45, 1.4], [1.5, 1.2, 4])
    place = relocalize.locate(home.map, f)
    metres, degrees = error(place.pose, true)
    assert place.reliable and metres < .05 and degrees < 2
    room, wall = relocalize.viewed_wall(place.pose, home.rooms)[2:4]
    assert room["id"] == home.rooms[0]["id"]
    assert abs(np.hypot(wall["end"]["x"] - wall["start"]["x"], wall["end"]["z"] - wall["start"]["z"]) - 5) < .05


def test_bare_wall_needs_a_hint(home):
    f, true = home.photo([6.9, 1.4, 1.8], [6.2, 1.5, 4])
    alone = relocalize.locate(home.map, f)
    assert not alone.reliable
    hint = true @ geo.exp([.005, -.008, .004, .02, .02, -.03])
    helped = relocalize.locate(home.map, f, hint)
    assert helped.reliable and error(helped.pose, true)[0] < .05


def test_photo_from_elsewhere_is_refused(home):
    f, _ = home.photo([2.6, 1.45, 1.4], [1.5, 1.2, 4])
    f.gray = np.random.default_rng(0).integers(0, 255, f.gray.shape, dtype=np.uint8)
    assert not relocalize.locate(home.map, f).reliable


def test_area_measures_and_mask(home):
    f, true = home.photo([2.4, 1.4, 1.4], [1.6, 1.2, 4])
    a = relocalize.viewed_area(true, f, home.rooms, home.plan.floor)
    assert 1.5 < a.width < 5 and a.depth == 1.0 and abs(a.height - 2.6) < .03
    mask = relocalize.area_mask(a, true, f)
    assert .1 < (mask > 0).mean() < .9
    # The coffee table stands closer to the camera than the area: not editable.
    table = home.flat_to_map @ np.array([2.15, .45, 2.0, 1])
    (u, v), = np.rint(relocalize.project(true, f.K, table[None, :3])[0]).astype(int)
    if 0 <= u < 960 and 0 <= v < 720:
        assert mask[v, u] == 0


def test_sofa_shortens_the_free_stretch(home):
    f, true = home.photo([3.6, 1.45, 1.2], [3.3, 1.0, 4])
    a = relocalize.viewed_area(true, f, home.rooms, home.plan.floor)
    assert a.free[1] - a.free[0] < a.width - .8


def test_wall_seen_through_a_doorway(home):
    f, true = home.photo([7.2, 1.4, 1.45], [0, 1.3, 1.5])
    a = relocalize.viewed_area(true, f, home.rooms, home.plan.floor)
    assert a.room_id == home.rooms[0]["id"]
    assert a.width < 3.2                       # only what the door leaves visible


def test_photo_twice_the_size_of_the_maps_pictures(home):
    """The photo taken for a design is the camera's full picture, twice the
    size of the pictures the map was made of. Searched as it is, it matched so
    little that a place found easily in a small photo was not found at all."""
    spot = [6.86, 1.21, 1.81], [7.12, 1.46, 4.8]
    small, true = home.photo(*spot)
    large, _ = home.photo(*spot, scale=2)
    assert large.gray.shape == (1440, 1920) and large.depth.shape == small.depth.shape
    for f in (small, large):
        place = relocalize.locate(home.map, f)
        assert place.reliable and place.inliers > 150 and error(place.pose, true)[0] < .05


def test_every_window_on_the_wall_counts(home):
    """A wall with two windows: only the one listed last used to be known, so
    furniture could be offered in front of the other."""
    f, true = home.photo([2.5, 1.4, 2.8], [2.9, 1.2, 0])                # facing the window wall
    one = relocalize.viewed_area(true, f, home.rooms, home.plan.floor)
    assert one.window and 1.3 < one.window["to"] - one.window["from"] < 1.6
    rooms = [dict(r, openings=list(r["openings"])) for r in home.rooms]
    room = next(r for r in rooms if r["id"] == one.room_id)
    first = next(o for o in room["openings"] if o["onWallId"] == one.wall_id and o["type"] == "window")
    wall = next(w for w in room["walls"] if w["id"] == one.wall_id)
    length = np.hypot(wall["end"]["x"] - wall["start"]["x"], wall["end"]["z"] - wall["start"]["z"])
    # A second, small window near the wall's far end, listed after the first.
    far = .45 if first["offset"] > length / 2 else length - .45
    room["openings"].append({**first, "id": "second", "offset": far, "width": .5})
    two = relocalize.viewed_area(true, f, rooms, home.plan.floor)
    assert two.window["from"] <= one.window["from"] + .01 and two.window["to"] >= one.window["to"] - .01
    assert any(abs(w["to"] - w["from"] - (one.window["to"] - one.window["from"])) < .01 for w in two.window["each"])
