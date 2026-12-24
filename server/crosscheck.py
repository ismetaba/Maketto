"""The steps that build the map are written by hand here, because they need
what Open3D's ready-made ones do not take: weights that fall with range, the
phone's own pose as the starting guess, and its sense of gravity. This file runs
Open3D's point-to-plane ICP, its TSDF volume and its pose graph on the same data,
to show that the hand-written steps give the same answers.

  python evaluate.py open3d <scan folder>      the numbers for one scan
  tests/test_open3d.py                          the same on the made-up flat"""
import copy

import numpy as np
import open3d as o3d

from maketto_server import geometry as geo, registration, slam
from maketto_server.frames import MAX_RANGE

REG = o3d.pipelines.registration
FUSION = o3d.pipelines.integration


def cloud(points, normals=None):
    pc = o3d.geometry.PointCloud(o3d.utility.Vector3dVector(np.asarray(points, float)))
    if normals is not None:
        pc.normals = o3d.utility.Vector3dVector(np.asarray(normals, float))
    return pc


def distances(a, b):
    """For every point of `a`, how far the nearest point of `b` is (metres)."""
    return np.asarray(cloud(a).compute_point_cloud_distance(cloud(b)))


def icp(keyframes, poses, every=7, seed=0):
    """Neighbouring keyframes aligned by depth alone, both methods starting from
    the same wrong guess (about 3 cm and 1.5 degrees off). `poses` (camera to
    world) say what the right answer is. One row per pair:
    ours cm, ours deg, Open3D cm, Open3D deg, ours-to-Open3D cm, deg."""
    rng = np.random.default_rng(seed)
    off = lambda T, ref: (100 * geo.distance(T @ geo.inverse(ref)), geo.angle_deg(T @ geo.inverse(ref)))
    rows = []
    for k in range(5, len(keyframes) - 1, every):
        src, dst = keyframes[k], keyframes[k + 1]
        exact = geo.inverse(poses[k + 1]) @ poses[k]
        start = geo.exp(np.concatenate([rng.normal(0, np.radians(1), 3), rng.normal(0, .02, 3)])) @ exact
        ours = registration.refine(src, dst, start, registration.info(20, 1.0), None, True).T
        target = cloud(dst.points[(dst.valid_depth > 0) & (dst.valid_depth < MAX_RANGE)])
        target.estimate_normals(o3d.geometry.KDTreeSearchParamHybrid(radius=.12, max_nn=30))
        theirs = REG.registration_icp(cloud(src.sample_points()), target, .15, start,
                                      REG.TransformationEstimationPointToPlane(),
                                      REG.ICPConvergenceCriteria(max_iteration=60)).transformation
        rows.append([*off(ours, exact), *off(theirs, exact), *off(ours, theirs)])
    return np.array(rows)


def surface(keyframes, poses, volume, centre, side=128):
    """Open3D's TSDF volume over a cube of `side` voxels round `centre`, on the
    very voxels of ours (`volume`), every reading with the same weight.
    Returns (our surface points inside the cube, Open3D's)."""
    first = np.rint((np.asarray(centre) - volume.origin) / volume.voxel).astype(int) - side // 2
    corner = volume.origin + (first - .5) * volume.voxel      # Open3D's voxel centres start half a voxel in
    # (ScalableTSDFVolume would not need a cube, but returns nothing in this Open3D build.)
    theirs = FUSION.UniformTSDFVolume(side * volume.voxel, side, .07, FUSION.TSDFVolumeColorType.RGB8, origin=corner)
    for f, T in zip(keyframes, poses):
        h, w = f.valid_depth.shape
        depth = np.where(f.valid_depth < MAX_RANGE, f.valid_depth, 0).astype(np.float32)
        image = o3d.geometry.RGBDImage.create_from_color_and_depth(
            o3d.geometry.Image(np.zeros((h, w, 3), np.uint8)), o3d.geometry.Image(depth), 1.0, MAX_RANGE, False)
        fx, fy, cx, cy = map(float, f.Kd)
        theirs.integrate(image, o3d.camera.PinholeCameraIntrinsic(w, h, fx, fy, cx, cy), geo.inverse(T))
    lo, hi = corner + .15, corner + side * volume.voxel - .15
    inside = lambda p: p[np.all((p > lo) & (p < hi), axis=1)]
    return inside(volume.surface()[0]), inside(np.asarray(theirs.extract_point_cloud().points))


def pose_graph(start, edges):
    """The same starting poses and the same links between keyframes, optimised
    by ours (without gravity, which Open3D's cannot take) and by Open3D's.
    Returns (our poses, Open3D's)."""
    mine = [copy.copy(e) for e in edges]
    for e in mine:
        e.weight = 1.0
    ours = slam.optimise(start, mine, None)
    graph = REG.PoseGraph()
    for T in start:
        graph.nodes.append(REG.PoseGraphNode(np.array(T, float)))
    for e in edges:
        graph.edges.append(REG.PoseGraphEdge(e.src, e.dst, e.T, e.H, uncertain=bool(e.loop)))
    REG.global_optimization(graph, REG.GlobalOptimizationLevenbergMarquardt(),
                            REG.GlobalOptimizationConvergenceCriteria(),
                            REG.GlobalOptimizationOption(max_correspondence_distance=.05, edge_prune_threshold=.25,
                                                         preference_loop_closure=1.0, reference_node=0))
    return ours, np.array([n.pose for n in graph.nodes])


def summary(m, volume):
    """All three on one finished map (`m` from slam.run, `volume` from tsdf.fuse).
    Without a known truth, the map's own poses are the reference for ICP."""
    rows = icp(m.keyframes, m.poses)
    mid = lambda k: round(float(np.median(rows[:, k])), 2)
    mine, theirs = surface(m.keyframes, m.poses, volume, np.median(m.poses[:, :3, 3], axis=0))
    gap = distances(mine, theirs)
    ours, open3d = pose_graph(m.odometry, m.edges)
    apart = np.linalg.norm(ours[:, :3, 3] - open3d[:, :3, 3], axis=1)
    moved = np.linalg.norm(ours[:, :3, 3] - m.odometry[:, :3, 3], axis=1)
    return {
        "icp": {"pairs": len(rows), "oursMedianCm": mid(0), "oursMedianDeg": mid(1), "open3dMedianCm": mid(2),
                "open3dMedianDeg": mid(3), "apartMedianCm": mid(4), "apartMedianDeg": mid(5)},
        "tsdf": {"pointsCompared": len(mine), "medianMm": round(1000 * float(np.median(gap)), 1),
                 "p95Mm": round(1000 * float(np.percentile(gap, 95)), 1),
                 "within1cmPercent": round(100 * float((gap < .01).mean()), 1)},
        "poseGraph": {"edges": len(m.edges), "apartMeanCm": round(100 * float(apart.mean()), 2),
                      "apartMaxCm": round(100 * float(apart.max()), 2),
                      "correctionMaxCm": round(100 * float(moved.max()), 1)},
    }
