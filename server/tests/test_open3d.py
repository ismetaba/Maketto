"""ICP, TSDF fusion and the pose graph are written by hand (see crosscheck.py
for why). Here each one is held against Open3D's own on the made-up flat, where
the truth is known."""
import numpy as np

import crosscheck
from maketto_server import geometry as geo, slam


def true_poses(home):
    return home.true[[f.index for f in home.map.keyframes]]


def test_icp_is_as_good_as_open3ds(home):
    rows = crosscheck.icp(home.map.keyframes, true_poses(home))
    ours_cm, ours_deg, theirs_cm, theirs_deg, apart_cm, apart_deg = np.median(rows, axis=0)
    assert len(rows) > 15
    assert ours_cm < 1.0 and ours_deg < .2           # from a start 3 cm and 1.5 degrees off
    assert ours_cm < theirs_cm + .3 and ours_deg < theirs_deg + .05
    assert apart_cm < 1.5 and apart_deg < .25


def test_fused_surface_lies_where_open3ds_does(home):
    centre = geo.apply(home.flat_to_map, np.array([[2.5, 1.3, 2.0]]))[0]      # middle of the living room
    mine, theirs = crosscheck.surface(home.map.keyframes, home.map.poses, home.volume, centre)
    gap = crosscheck.distances(mine, theirs)
    assert len(mine) > 10000
    assert np.median(gap) < .003 and (gap < .01).mean() > .97


def test_pose_graph_ends_where_open3ds_does(home):
    ours, theirs = crosscheck.pose_graph(home.map.odometry, home.map.edges)
    truth = true_poses(home)[:, :3, 3]
    error = lambda P: slam.ate_rmse(P[:, :3, 3], truth)
    assert error(ours) < error(home.map.odometry) / 3          # it does remove the drift
    assert error(ours) < error(theirs) + .003
    assert np.linalg.norm(ours[:, :3, 3] - theirs[:, :3, 3], axis=1).mean() < .02
