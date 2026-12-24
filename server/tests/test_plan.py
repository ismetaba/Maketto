import numpy as np

import synthetic as syn
from maketto_server import plan, tsdf


def sides(room):
    return [float(np.hypot(w["end"]["x"] - w["start"]["x"], w["end"]["z"] - w["start"]["z"])) for w in room["walls"]]


def test_rooms_have_their_real_sizes(home):
    assert len(home.rooms) == 2
    for room, (x0, z0, x1, z1) in zip(home.rooms, (syn.LIVING, syn.BEDROOM)):
        want = sorted([x1 - x0, z1 - z0] * 2)
        assert np.allclose(sorted(sides(room)), want, atol=.03)
        assert abs(plan.area(room) - (x1 - x0) * (z1 - z0)) < .25
        assert abs(room["walls"][0]["height"] - syn.HEIGHT) < .03


def test_corners_are_square(home):
    for room in home.rooms:
        for w, v in zip(room["walls"], room["walls"][1:]):
            d = [np.array([q["end"][k] - q["start"][k] for k in "xz"]) for q in (w, v)]
            assert abs(d[0] @ d[1]) < 1e-2


def test_door_and_window(home):
    living, bedroom = home.rooms
    kinds = sorted(o["type"] for o in living["openings"])
    assert kinds == ["door", "window"]
    assert [o["type"] for o in bedroom["openings"]] == ["door"]
    door = next(o for o in living["openings"] if o["type"] == "door")
    window = next(o for o in living["openings"] if o["type"] == "window")
    assert abs(door["width"] - syn.DOOR["width"]) < .10
    assert abs(door["height"] - syn.DOOR["height"]) < .10
    assert abs(window["width"] - syn.WINDOW["width"]) < .10
    assert abs(window["sillHeight"] - syn.WINDOW["sill"]) < .08
    assert "sillHeight" not in door


def test_snap_only_near_square():
    assert np.allclose(plan.snap(np.array([np.cos(.1), np.sin(.1)]), 0), [1, 0])
    slanted = np.array([np.cos(.6), np.sin(.6)])
    assert np.allclose(plan.snap(slanted, 0), slanted)


def test_wall_direction_comes_from_where_the_wall_points_are():
    """Surface normals can lean by a degree or more (narrow corridors); the
    direction of the walls must then be put right from the points themselves."""
    rng = np.random.default_rng(0)
    true, lean = np.radians(31), np.radians(1.5)
    turn = lambda a: np.array([[np.cos(a), -np.sin(a)], [np.sin(a), np.cos(a)]])
    points, normals = [], []
    walls = [([0, 0], [8, 0], [0, 1]), ([8, 0], [8, 3], [-1, 0]), ([8, 3], [0, 3], [0, -1]), ([0, 3], [0, 0], [1, 0])]
    walls.append(([10, .05], [13, .05], [0, 1]))         # next door, 5 cm off the line of the first wall
    for a, b, n in walls:
        a, b = np.array(a, float), np.array(b, float)
        k = int(2500 * np.linalg.norm(b - a))
        xz = (a + rng.uniform(0, 1, (k, 1)) * (b - a) + rng.normal(0, .004, (k, 2))) @ turn(true).T
        points.append(np.column_stack([xz[:, 0], rng.uniform(0, 2.6, k), xz[:, 1]]))
        m = turn(true - lean) @ np.array(n, float)
        normals.append(np.tile([m[0], 0, m[1]], (k, 1)))
    points, normals = np.vstack(points), np.vstack(normals)
    guess = true - lean                                  # what the normals say
    lines = plan.wall_lines(points, normals, 0.0, 2.6, guess)
    better = guess + plan.straighten(points, normals, 0.0, lines, guess)
    assert abs(np.degrees(better - true)) < .1


def test_doorway_sides_come_from_the_map_only_where_the_wall_goes_on():
    """Slanting rays make a doorway look narrow and the map knows better, unless
    the map has no wall where the plan drew one."""
    def doorway(*solid):
        sdf = np.ones((120, 80, 40), np.float32)                     # seen everywhere, all air
        for x in solid:
            sdf[x, :, 17:21] = -1                                    # wall behind the face at z = 0.60
        volume = tsdf.Volume(np.zeros(3), .03, sdf, np.ones_like(sdf))
        return plan._doorway(volume, np.array([0, .6]), np.array([1., 0]), np.array([0, 1.]), 0.0, 1.3, 1.6, 2.1)

    a, b = doorway(slice(0, 34), slice(64, 120))                     # an opening from 1.0 to 1.9
    assert abs(a - 1.0) < .04 and abs(b - 1.9) < .04
    assert doorway() == (1.3, 1.6)                                   # air all along: the wall is elsewhere
    a, b = doorway(slice(0, 34))                                     # the wall goes on on one side only
    assert abs(a - 1.0) < .04 and b == 1.6
    assert doorway(slice(0, 120)) == (1.3, 1.6)                      # no opening in the map at all


# --- made-up maps: air inside the rooms, wall all around ------------------------

def turned(points, by):
    """Floor points (x, z) of a home that stands turned by `by` radians in the map."""
    c, s = np.cos(by), np.sin(by)
    return np.asarray(points, float) @ np.array([[c, s], [-s, c]])


def made_up(rooms, unseen=None, shift=(0, 0), top=2.6, by=0.0):
    """A map with air in the rectangles `rooms` (x0, z0, x1, z1; they may overlap)
    and wall around them, seen everywhere but within `unseen` (x, z, radius).
    `by`: the home stands turned in the map, as it does in every real scan."""
    v = .03
    ends = turned([(r[i], r[j]) for r in rooms for i in (0, 2) for j in (1, 3)], by)
    origin = np.array([ends[:, 0].min() - .6 + shift[0], -.15, ends[:, 1].min() - .6 + shift[1]])
    x = origin[0] + v * np.arange(int((np.ptp(ends[:, 0]) + 1.2) / v))
    z = origin[2] + v * np.arange(int((np.ptp(ends[:, 1]) + 1.2) / v))
    X, Z = np.meshgrid(x, z, indexing="ij")
    X, Z = turned(np.stack([X, Z], -1), -by).transpose(2, 0, 1)       # each cell's place in the home
    d = np.full(X.shape, -np.inf)                         # distance to the nearest wall face, + in the air
    for x0, z0, x1, z1 in rooms:
        inside = np.minimum(np.minimum(X - x0, x1 - X), np.minimum(Z - z0, z1 - Z))
        outside = np.hypot(np.maximum.reduce([x0 - X, X - x1, 0 * X]), np.maximum.reduce([z0 - Z, Z - z1, 0 * Z]))
        d = np.maximum(d, np.where(inside >= 0, inside, -outside))
    seen = d > -.07
    if unseen:
        seen &= np.hypot(X - unseen[0], Z - unseen[1]) > unseen[2]
    layers = int((top + .3) / v)
    sdf = np.repeat(np.clip(d / .07, -1, 1)[:, None, :], layers, 1).astype(np.float32)
    return tsdf.Volume(origin, v, sdf, np.repeat(seen[:, None, :], layers, 1).astype(np.float32))


def wall(a, b, start=0.0):
    """The wall face from a to b, the room on its left; found from `start` metres on."""
    a, b = np.array(a, float), np.array(b, float)
    t = (b - a) / np.linalg.norm(b - a)
    n = np.array([-t[1], t[0]])
    return plan.Line(n, float(n @ a), [(float(-t @ b), float(-t @ a) - start)])


def walls(corners, by=0.0):
    corners = list(turned(corners, by))
    return [wall(a, b) for a, b in zip(corners, corners[1:] + corners[:1])]


def drawn(volume, lines, cameras, ceiling=2.6, by=0.0):
    """Side lengths of the one room the plan makes of this map."""
    cameras = np.array([[x, 1.4, z] for x, z in turned(cameras, by)])
    (mask,) = plan.rooms_mask(volume, lines, 0.0, ceiling, cameras)
    c = plan.outline(mask, volume, lines, by, 0.0, ceiling or 2.5)
    return sorted(np.linalg.norm(np.roll(c, -1, 0) - c, axis=1))


def test_a_room_scanned_by_turning_on_the_spot_is_a_room():
    """Whoever turns on the spot with the phone held out never looks at the
    place they stand in: the seen floor has a hole there, with every camera
    position inside it. The room must come out all the same."""
    turn = np.linspace(0, 2 * np.pi, 40)
    cameras = np.column_stack([2 + .4 * np.cos(turn), 1.5 + .4 * np.sin(turn)])
    for by in np.radians([0, 33]):
        volume = made_up([(0, 0, 4, 3)], unseen=(2, 1.5, .55), by=by)
        sides = drawn(volume, walls([(0, 0), (4, 0), (4, 3), (0, 3)], by), cameras, by=by)
        assert np.allclose(sides, [3, 3, 4, 4], atol=.02), np.degrees(by)


def test_inner_corner_of_an_l_shaped_room_stays_whole():
    """Wall lines are drawn a little past their ends to close the corners; at
    an inner corner that cut a notch into the room, wherever the grid lay."""
    corners = [(0, 0), (5, 0), (5, 2.5), (2.5, 2.5), (2.5, 4.5), (0, 4.5)]
    for by in np.radians([0, 10, 25, 40]):
        volume = made_up([(0, 0, 5, 2.5), (0, 0, 2.5, 4.5)], by=by)
        sides = drawn(volume, walls(corners, by), [(3.5, 1.2), (1.2, 3.4), (1.2, 1.2)], by=by)
        assert len(sides) == 6 and np.allclose(sides, [2, 2.5, 2.5, 2.5, 4.5, 5], atol=.02), np.degrees(by)


def test_a_side_without_a_wall_plane_stands_on_the_surface():
    """A wall the scan saw too little of to find its plane (far away, or never
    up to its top) is drawn where the empty space ends. That is a few cm short
    of the wall, and the map knows by how much."""
    for shift, by in (((0, 0), 0), ((.01, 0), 0), ((.02, 0), 0), ((0, 0), np.radians(20))):
        volume = made_up([(0, 0, 4, 3)], shift=shift, by=by)
        found = walls([(0, 0), (4, 0), (4, 3), (0, 3)], by)[:3]      # not the wall at x = 0
        assert np.allclose(drawn(volume, found, [(1, 1), (3, 2)], by=by), [3, 3, 4, 4], atol=.012), (shift, by)
    # Where the scan simply ended there is no surface to move to.
    assert plan._face(made_up([(0, 0, 4, 3)], unseen=(0, 1.5, 1.0)), 0.0, 2.6, np.array([.9, 1.5]),
                      np.array([1., 0]), 1.0) == 0.0


def test_door_heads_and_beams_are_not_a_ceiling():
    rng = np.random.default_rng(0)
    flat = lambda n, y, x0, x1, z0, z1: np.column_stack(
        [rng.uniform(x0, x1, n), y + rng.normal(0, .003, n), rng.uniform(z0, z1, n)])
    floor = flat(9000, 0, 0, 4, 0, 3)
    heads = np.vstack([flat(100, 2.1, x, x + .9, 3, 3.1) for x in (.5, 2, 3)])    # three doorways
    ceiling = flat(3000, 2.6, 0, 2, 0, 1.5)
    up, down = np.array([[0, 1., 0]]), np.array([[0, -1., 0]])
    low, none = plan.heights(np.vstack([floor, heads]), np.vstack([up.repeat(9000, 0), down.repeat(300, 0)]))
    assert abs(low) < .01 and none is None
    _, high = plan.heights(np.vstack([floor, heads, ceiling]),
                           np.vstack([up.repeat(9000, 0), down.repeat(3300, 0)]))
    assert abs(high - 2.6) < .01
    # A small patch of a real ceiling is still one, also beside a larger, lower one.
    patch, hall = flat(600, 2.6, 0, 1, 0, .54), flat(1700, 2.3, 2, 3.5, 0, 1)
    _, small = plan.heights(np.vstack([floor, heads, patch]), np.vstack([up.repeat(9000, 0), down.repeat(900, 0)]))
    _, two = plan.heights(np.vstack([floor, patch, hall]), np.vstack([up.repeat(9000, 0), down.repeat(2300, 0)]))
    assert abs(small - 2.6) < .01 and abs(two - 2.6) < .01
