import sys
from pathlib import Path

import numpy as np
import pytest

sys.path[:0] = [str(Path(__file__).parent), str(Path(__file__).parent.parent)]

import synthetic as syn                                             # noqa: E402
from maketto_server import geometry as geo, plan, slam, tsdf        # noqa: E402


class Home:
    """The synthetic flat, scanned and mapped once for all tests."""

    def __init__(self):
        self.flat, self.frames, self.true = syn.scan(220)
        self.map = slam.run(self.frames)
        self.volume = tsdf.fuse(self.map.keyframes, self.map.poses)
        self.plan = plan.extract(self.volume, self.map.keyframes, self.map.poses)
        self.rooms = plan.to_room_models(self.plan)
        at = [f.index for f in self.map.keyframes]
        world = geo.align(self.true[at][:, :3, 3], self.map.poses[:, :3, 3])
        self.flat_to_map = world @ syn.FLAT_TO_WORLD

    def photo(self, position, target, seed=9, scale=1):
        """A new photo in a later AR session, and its true pose in the map."""
        p = syn.look(position, target)
        f = syn.render(self.flat, [p], [p], seed, scale=scale)[0]
        return f, self.flat_to_map @ p


@pytest.fixture(scope="session")
def home():
    return Home()


def error(T, true):
    e = geo.inverse(true) @ T
    return geo.distance(e), geo.angle_deg(e)
