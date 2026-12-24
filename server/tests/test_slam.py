import copy

import numpy as np
import pytest

import synthetic as syn
from maketto_server import geometry as geo, slam
from maketto_server.frames import turn_rate
from maketto_server.registration import info, refine


def test_se3_round_trip():
    d = np.array([.2, -.4, .1, 1, 2, -3])
    assert np.allclose(geo.log(geo.exp(d)), d)
    T, x = geo.exp(d), np.array([1e-5, -2e-5, 1e-5, 3e-5, 1e-5, -1e-5])
    assert np.allclose(geo.log(T @ geo.exp(x) @ geo.inverse(T)), geo.adjoint(T) @ x, atol=1e-8)


def test_slam_removes_drift(home):
    true = home.true[:, :3, 3]
    before = slam.ate_rmse(np.array([f.prior[:3, 3] for f in home.frames]), true)
    after = slam.ate_rmse(np.array([p[:3, 3] for _, p in home.map.trajectory]), true)
    assert before > .10
    assert after < .02
    assert home.map.stats["loops"] > 10


def test_works_without_phone_tracking(home):
    m = slam.run(home.frames[:90], use_prior=False)
    at = [round(t * 3) for t, _ in m.trajectory]
    assert len(at) > 80
    assert slam.ate_rmse(np.array([p[:3, 3] for _, p in m.trajectory]), home.true[at][:, :3, 3]) < .03


def test_wrong_loop_does_not_bend_the_map(home):
    m = home.map
    bad = slam.Edge(5, 150, geo.exp([0, 1, 0, 2, 0, 1]), info(.1, .003), loop=True)
    poses = slam.optimise(m.poses, m.edges + [bad], [f.prior for f in m.keyframes])
    assert bad.weight < .05
    assert np.abs(poses[:, :3, 3] - m.poses[:, :3, 3]).max() < .02


@pytest.mark.parametrize("flagged", [True, False])
def test_scan_survives_a_lost_position(home, flagged):
    """A phone call mid-scan: ARKit comes back with another origin, some metres on."""
    jump = geo.exp([0, np.radians(40), 0, 2, .1, -1])
    frames = [copy.copy(f) for f in home.frames[:60] + home.frames[72:]]
    for f in frames[60:]:
        f.prior = jump @ f.prior
    frames[60].gap = flagged
    m = slam.run(frames)
    at = [f.index for f in m.keyframes]
    assert slam.ate_rmse(m.poses[:, :3, 3], home.true[at][:, :3, 3]) < .03


def test_scan_torn_where_nothing_overlaps(home):
    """A call mid-scan, and the phone is picked up again in another corner: the
    pictures before and after the call show different things, and ARKit comes
    back believing it stands some metres away, turned right round."""
    jump = geo.exp([0, np.pi, 0, 5, 0, 3])
    frames = [copy.copy(f) for f in home.frames[:60] + home.frames[100:]]
    for f in frames[60:]:
        f.prior = jump @ f.prior
    frames[60].gap = True
    m = slam.run(frames)
    assert any(e.H is slam.TORN for e in m.edges)           # nothing tied the two parts at the cut
    at = [f.index for f in m.keyframes]
    assert slam.ate_rmse(m.poses[:, :3, 3], home.true[at][:, :3, 3]) < .03


def test_parts_of_a_torn_scan_are_joined_however_far_apart():
    """The phone lost itself mid-scan and came back believing it stood half a
    turn round and metres away, with nothing in view to say otherwise. Left to
    the robust weights alone, every loop closure across that step looked like a
    wrong match and the map stayed in two pieces."""
    rng = np.random.default_rng(0)

    def camera(i, n=160):                               # two laps round a 5 x 3.5 m room
        a = 4 * np.pi * i / n
        look = a + np.pi / 2 + .4 * np.sin(5 * a)
        ahead, down = np.array([np.cos(look), 0, np.sin(look)]), np.array([0, -1., 0])
        T = np.eye(4)
        T[:3, :3] = np.stack([np.cross(down, ahead), down, ahead], 1)
        T[:3, 3] = [2.5 * np.cos(a), .05 * np.sin(3 * a), 1.75 * np.sin(a)]
        return T

    true = np.array([camera(i) for i in range(160)])
    jump = geo.exp([0, np.pi, 0, 5, 0, 3])
    prior = np.array([T if i < 80 else jump @ T for i, T in enumerate(true)])
    measured = lambda a, b: geo.exp(np.concatenate([rng.normal(0, np.radians(.05), 3), rng.normal(0, .002, 3)])) \
        @ geo.inverse(true[b]) @ true[a]
    poses, edges = [prior[0]], []
    for k in range(1, 160):
        edges.append(slam.Edge(k - 1, k, geo.inverse(prior[k]) @ prior[k - 1], slam.TORN, loop=True) if k == 80
                     else slam.Edge(k - 1, k, measured(k - 1, k), info(.1, .003)))
        poses.append(poses[-1] @ geo.inverse(edges[-1].T))
    loops = [slam.Edge(i - 80, i, measured(i - 80, i), info(.1, .003), loop=True) for i in range(84, 160, 4)]
    wrong = slam.Edge(10, 120, geo.exp([0, 2, 0, 1, 0, -2]), info(.1, .003), loop=True)
    worst = lambda P: np.linalg.norm(P[:, :3, 3] - true[:, :3, 3], axis=1).max()
    assert worst(slam.optimise(poses, edges + loops + [wrong], prior)) > 1
    joined = slam.optimise(slam.join(poses, edges, loops + [wrong]), edges + loops + [wrong], prior)
    assert worst(joined) < .05
    assert wrong.weight < .05 and all(e.weight > .25 for e in loops)
    # One loop closure alone is not believed: nothing confirms it.
    assert np.allclose(slam.join(poses, edges, loops[:1]), poses)
    # A part that is where one loop closure finds it stays there, however many
    # look-alike places agree on somewhere else.
    put = slam.join(poses, edges, loops)
    away = geo.exp([0, np.pi / 2, 0, 3, 0, 0])
    alike = [slam.Edge(i - 80, i, geo.inverse(put[i]) @ geo.inverse(away) @ put[i - 80], info(.1, .003), loop=True)
             for i in (100, 104, 108)]
    assert np.allclose(slam.join(put, edges, loops[:1] + alike), put)


def test_rounded_poses_stay_rigid():
    T = geo.exp([.3, -1.2, .4, 1, 2, 3]).round(3)
    R = geo.rigid(T)[:3, :3]
    assert np.allclose(R @ R.T, np.eye(3), atol=1e-12)
    with pytest.raises(ValueError):
        geo.rigid(np.full((4, 4), np.nan))


def test_blank_wall_keeps_the_guess_where_depth_is_blind():
    """Sliding along a bare wall is invisible to ICP: only the distance to the
    wall may be corrected, never the sideways part."""
    flat = syn.Flat()
    pose = syn.look([6.8, 1.4, 1.6], [6.8, 1.4, 4])           # north bedroom wall, nothing on it
    a, b = syn.render(flat, [pose, pose], None)
    guess = geo.exp([0, 0, 0, 0, .05, .05])                   # image y is sideways here
    T = refine(a, b, guess, info(1, .05)).T
    assert abs(T[2, 3]) < .012


def test_gyro_rate(tmp_path):
    assert turn_rate(tmp_path, [0]) is None
    rows = ["t,ax,ay,az,gx,gy,gz"] + [f"{i / 10},0,0,1,0,{2 if i > 10 else 0},0" for i in range(21)]
    (tmp_path / "imu.csv").write_text("\n".join(rows))
    assert np.allclose(turn_rate(tmp_path, [.5, 1.5]), [0, 2])
    # The app was stopped while it wrote the last line.
    (tmp_path / "imu.csv").write_text("\n".join(rows + ["2.1,0,0,1,0,", "2.2,0,0"]))
    assert np.allclose(turn_rate(tmp_path, [.5, 1.5]), [0, 2])
