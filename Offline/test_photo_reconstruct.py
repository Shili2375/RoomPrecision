from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from uuid import NAMESPACE_URL, uuid5

import cv2
import numpy as np
from scipy.spatial.transform import Rotation

from photo_reconstruct import prepare, register_centers
from rp_package import COORDINATES, IDENTITY, json_bytes, write_package


def ident(name):
    return str(uuid5(NAMESPACE_URL, "roomprecision.synthetic.photos/" + name))


def make_photo_scan(folder, count=9, swap_photos=False):
    folder.mkdir(parents=True, exist_ok=True)
    width, height, focal = 720, 540, 670.
    intrinsic = [focal, focal, width/2, height/2]
    k = np.array([[focal, 0, width/2], [0, focal, height/2], [0, 0, 1]])
    sid = ident("submap")
    files, records = {}, []
    random = np.random.default_rng(57)

    def texture():
        texture = np.full((810, 1000, 3), 184, dtype=np.uint8)
        for _ in range(850):
            x, y = random.integers([0, 0], [1000, 810])
            color = [int(x) for x in random.integers(6, 252, 3)]
            cv2.circle(texture, (int(x), int(y)), int(random.integers(2, 12)), color, -1)
        return texture

    surfaces = [([-3.4, -2.8, 4.7], [3.4, 2.8, 4.7], texture()),
                ([-.95, -.38, 2.45], [.23, .7, 2.45], texture()),
                ([.31, -.84, 3.25], [1.37, -.08, 3.25], texture())]
    for i, t in enumerate(np.linspace(-1., 1., count)):
        camera = np.array([.88*t, .16*np.cos(t*np.pi/2), 0])
        image = np.zeros((height, width, 3), dtype=np.uint8)
        for first, last, bitmap in surfaces:
            a, b, z = first
            x, y, _ = last
            p = np.asarray([[a, b, z], [x, b, z], [x, y, z], [a, y, z]])-camera
            tracked = p @ k.T
            corners = (tracked[:, :2]/tracked[:, 2, None]).astype(np.float32)
            h, w = bitmap.shape[:2]
            plane = np.array([[0, 0], [w-1, 0], [w-1, h-1], [0, h-1]], dtype=np.float32)
            warp = cv2.getPerspectiveTransform(plane, corners)
            cv2.warpPerspective(bitmap, warp, (width, height), dst=image, borderMode=cv2.BORDER_TRANSPARENT)
        ok, raw = cv2.imencode(".jpg", image)
        assert ok
        image_path = folder/f"{i:04d}.jpg"
        image_path.write_bytes(raw.tobytes())
        fid = ident(f"frame-{i}")
        path = f"capture/submaps/{sid}/frames/{fid}/photo.jpg"
        files[path] = image_path, "image/jpeg", "photo"
        pose = np.diag([1., -1., -1., 1.])
        pose[:3, 3] = camera
        records.append(dict(id=fid, submapId=sid, timestamp=i, width=width, height=height, intrinsics=intrinsic,
                            cameraToWorld=pose.ravel(order="F").tolist(), imageKind="photogrammetry_rgb", photo=path))
    index = folder/"frame-index.jsonl"
    if swap_photos:
        records[0]["photo"], records[1]["photo"] = records[1]["photo"], records[0]["photo"]
    index.write_bytes(b"".join(json_bytes(row)+b"\n" for row in records))
    files["capture/frames.jsonl"] = index, "application/x-ndjson", "camera_frames"
    manifest = dict(schemaVersion=1, kind="scan", projectId=ident("project"), captureRevision=1,
        createdAt="2026-01-01T00:00:00Z", appVersion="0.5.2", device="synthetic", os="synthetic", state="draft",
        sources=["synthetic"], unit=dict(geometry="m", measurement="mm", angle="deg"),
        coordinates=dict(COORDINATES, worldFromCapture=IDENTITY), missing=[])
    output = folder / "photo-synthetic.rpscan"
    write_package(output, manifest, files)
    return output


class PhotoReconstructionTests(unittest.TestCase):
    def test_swapped_photos_in_same_submap_are_rejected(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            scan = make_photo_scan(root/"source", count=2, swap_photos=True)
            with self.assertRaisesRegex(ValueError, "invalid photo payload"):
                prepare(scan, root/"photos")

    def test_prepares_only_verified_photos_and_explicit_pose(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            scan = make_photo_scan(root/"capture", 4)
            result = prepare(scan, root/"colmap", max_frames=3)
            self.assertEqual(result["selectedPhotos"], 3)
            self.assertEqual(result["frames"][0]["intrinsics"], [670., 670., 360., 270.])
            self.assertEqual(result["frames"][0]["arkitCameraToWorld"][12], -.88)
            self.assertTrue((root/"colmap/images/00002.jpg").is_file())
            with self.assertRaises(FileExistsError):
                prepare(scan, root/"colmap")

    def test_camera_alignment_is_robust_and_never_assigns_degenerate_scale(self):
        rng = np.random.default_rng(284)
        arbitrary = rng.uniform(size=(12, 3))
        rotation = Rotation.from_euler("y", 19., degrees=True).as_matrix()
        nominal = 1.34*(arbitrary @ rotation.T)+np.array([3., -4., 2.])
        nominal[5] += [1, 1, 1]
        fit, report = register_centers(arbitrary, nominal)
        self.assertEqual(report["inliers"], 11)
        np.testing.assert_allclose(fit[1], rotation, atol=1e-7)
        self.assertAlmostEqual(fit[0], 1.34)
        line = np.zeros((10, 3))
        line[:, 0] = np.arange(10)
        missing, diagnostics = register_centers(line, line)
        self.assertIsNone(missing)
        self.assertEqual(diagnostics["state"], "UNKNOWN")


if __name__ == "__main__":
    unittest.main()
