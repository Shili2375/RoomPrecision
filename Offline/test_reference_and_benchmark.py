from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile
import unittest

import numpy as np

from benchmark import analyze
from reference_import import convert, raw_inventory
from refine import geometry_edge, tf
from rp_package import IDENTITY, inspect, json_bytes
from rp_rgbd import load_submap
from rp_tsdf import select_voxel


def synthetic_raw(folder):
    folder.mkdir(parents=True, exist_ok=True)
    source = folder / "synthetic-source.zip"
    profile = folder / "synthetic-layout.json"
    camera = dict(width=80, height=64, fx=70, fy=70, cx=40, cy=32)
    frames = []
    with ZipFile(source, "w") as zip_file:
        for i in range(3):
            pose = np.eye(4)
            pose[0, 3] = i*30  # explicit millimetres, OpenCV axes
            camera.update(timestamp=10_000+i*100, **{f"t_{r}{c}": pose[r, c] for r in range(3) for c in range(4)})
            frame = {k: f"dataset/{k}/{i}.{ext}" for k, ext in (("camera", "json"), ("depth", "bin"), ("confidence", "bin"))}
            zip_file.writestr(frame["camera"], json_bytes(camera))
            depth = np.full(80*64, 1800, dtype="<f4")
            confidence = np.full(80*64, 255, dtype=np.uint8)
            confidence[0] = 0
            zip_file.writestr(frame["depth"], depth.tobytes())
            zip_file.writestr(frame["confidence"], confidence.tobytes())
            frames.append(dict(frame, width=80, height=64))
    profile.write_bytes(json_bytes(dict(schemaVersion=1, sourceVersion="synthetic-profile-v1", synthetic=True,
        worldFromProvider=IDENTITY, transformSource="synthetic known axes", cameraConvention="opencv",
        poseDirection="world_from_camera", translationScaleM=.001, secondsPerTick=.001, depthEncoding="f32le",
        depthScaleM=.001, confidenceEncoding="u8", confidenceValues={"0": 0, "127": 1, "255": 2},
        observations="Generated fixture. Not a vendor export.", frames=frames)))
    return source, profile


def paired_data():
    arms = ["baseline", "candidate"]
    pairs = []
    for room, room_type in enumerate(("regular", "furnished", "challenging")):
        for trial in range(3):
            pairs.append(dict(room=f"r{room}", roomType=room_type, pairId=f"{room}-{trial}", mode="phone_only",
                material="wood", device="synthetic", referenceInstrument="fixture", lighting="synthetic",
                thermalStart="nominal", route="fixed", operator="fixture", order=arms[::1 if trial % 2 else -1],
                conditions=["reflective"] if room == 2 else [], matchedRouteAndDuration=True,
                readings=[
                    dict(id="a", referenceId="held_out_1", role="validation", referenceMM=1000,
                         valuesMM={"baseline": 1009, "candidate": 1005}),
                    dict(id="b", referenceId="held_out_2", role="validation", referenceMM=3000,
                         valuesMM={"baseline": 3006, "candidate": None if trial == 0 else 3004},
                         missingReasons={"candidate": "occluded"}),
                ],
                metrics={"baseline": dict(totalSeconds=100, coverageFraction=.8, expectedObjects=5, missedObjects=1),
                         "candidate": dict(totalSeconds=105, coverageFraction=.85, expectedObjects=5, missedObjects=0)}))
    return dict(schemaVersion=1, arms=arms, synthetic=True, pairs=pairs)


class ReferenceAndBenchmarkTests(unittest.TestCase):
    def test_explicit_raw_roundtrip_preflight(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            source, profile = synthetic_raw(root)
            output = root / "converted.rpscan"
            inspected = raw_inventory(source)
            self.assertEqual(inspected["conversionStatus"], "UNKNOWN")
            status = convert(source, profile, output)
            self.assertEqual(status["conversionStatus"], "SYNTHETIC")
            manifest, digest = inspect(output)
            self.assertEqual(digest, status["manifestHash"])
            self.assertEqual(manifest["sourceArchiveHash"], inspected["archiveSHA256"])
            frames, report = load_submap(output)
            self.assertEqual(len(frames), 3)
            self.assertEqual(report["coordinateSpace"], "project")
            self.assertAlmostEqual(frames[1]["pose"][0, 3], 0.03)
            self.assertAlmostEqual(frames[2]["depth"][20, 20], 1.8)
            self.assertTrue(np.isnan(frames[0]["depth"][0, 0]))
            voxel, blocks = select_voxel(frames, [f["pose"] for f in frames], .012, 32)
            self.assertEqual(voxel, .012)
            self.assertGreater(blocks, 0)

    def test_zip_traversal_ipa_and_unmapped_profile(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            malicious = root / "bad.zip"
            for name in ("../room.png", "Payload/Example.app/Info.plist"):
                with ZipFile(malicious, "w") as archive:
                    archive.writestr(name, b"test")
                with self.assertRaises(ValueError):
                    raw_inventory(malicious)
            source, profile = synthetic_raw(root / "fixture")
            import json
            incomplete = json.loads(profile.read_text(encoding="utf-8"))
            del incomplete["cameraConvention"]
            profile.write_bytes(json_bytes(incomplete))
            with self.assertRaisesRegex(ValueError, "unsupported explicit"):
                convert(source, profile, root / "invalid.rpscan")
            self.assertFalse((root / "invalid.rpscan").exists())

    def test_full_rank_geometry_and_flat_surface_rejection(self):
        x, y = np.meshgrid(np.linspace(-.35, .35, 17), np.linspace(1.2, 2.1, 17))
        a = np.column_stack((np.full(x.size, .7), x.ravel(), y.ravel()))
        b = np.column_stack((x.ravel(), np.full(x.size, .65), y.ravel()))
        c = np.column_stack((x.ravel(), (y-1.7).ravel(), np.full(x.size, 2.2)))
        target = np.vstack((a, b, c))
        normals = np.vstack((np.tile([1, 0, 0], (len(a), 1)), np.tile([0, 1, 0], (len(b), 1)),
                             np.tile([0, 0, 1], (len(c), 1))))
        truth = tf([.011, -.008, .014, .018, -.012, .009])
        inv = np.linalg.inv(truth)
        source = target @ inv[:3, :3].T + inv[:3, 3]
        estimate = geometry_edge(source, target, normals, np.eye(4))
        self.assertIsNotNone(estimate)
        np.testing.assert_allclose(estimate[0], truth, atol=.0005)
        self.assertIsNone(geometry_edge(source[:len(a)], a, normals[:len(a)], np.eye(4)))

    def test_paired_missing_and_holdout_separation(self):
        data = paired_data()
        report = analyze(data, bootstrap_n=50)
        group = report["groups"]["phone_only"]
        self.assertEqual(report["phoneOnlySuperiority"], "UNKNOWN")
        self.assertEqual(group["pairedReadings"], 15)
        self.assertEqual(group["attempts"], 18)
        self.assertAlmostEqual(group["relativeP95Improvement"], 4/9)
        self.assertAlmostEqual(group["rejectedFraction"]["candidate"], 3/18)
        data["pairs"][0]["readings"][0]["role"] = "calibration"
        with self.assertRaisesRegex(ValueError, "held-out"):
            analyze(data)

    def test_repeatability_groups_physical_targets_and_preserves_missing_metrics(self):
        data = paired_data()
        trials = data["pairs"][:3]
        data["pairs"] = trials
        for trial, reading in zip(trials, (996, 1000, 1004)):
            trial["readings"][0]["valuesMM"]["candidate"] = reading
        trials[0]["metrics"]["candidate"]["meshCompletenessFraction"] = .8
        group = analyze(data)["groups"]["phone_only"]
        self.assertEqual(group["repeatability"]["candidate"], dict(groups=1, medianRangeMM=8, p95RangeMM=8, maxRangeMM=8))
        self.assertEqual(group["metricTrialCounts"]["candidate"]["meshCompletenessFraction"], 1)
        self.assertEqual(group["metricTrialCounts"]["baseline"]["meshCompletenessFraction"], 0)
        trials[0]["metrics"]["candidate"]["meshCompletenessFraction"] = 1.01
        with self.assertRaisesRegex(ValueError, "fractions"):
            analyze(data)


if __name__ == "__main__":
    unittest.main()
