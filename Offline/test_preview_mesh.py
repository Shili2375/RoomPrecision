import unittest

import numpy as np
import open3d as o3d

from rp_tsdf import preview_geometry


class PreviewMeshTests(unittest.TestCase):
    def test_reduces_faces_and_checks_bidirectional_distance(self):
        mesh = o3d.geometry.TriangleMesh.create_sphere(radius=.5, resolution=16)
        vertices, faces = np.asarray(mesh.vertices), np.asarray(mesh.triangles)
        original = vertices.copy()
        candidate, report = preview_geometry(vertices, faces, 450, .02)
        self.assertIsNotNone(candidate)
        self.assertEqual(report["state"], "draft")
        self.assertLessEqual(len(candidate[1]), 450)
        self.assertLessEqual(report["sourceToPreview"]["maxMM"], 20)
        self.assertLessEqual(report["previewToSource"]["maxMM"], 20)
        self.assertEqual(report["accuracy"], "UNKNOWN")
        np.testing.assert_array_equal(vertices, original)

        candidate, report = preview_geometry(vertices, faces, 128, .0005)
        self.assertIsNone(candidate)
        self.assertEqual(report["state"], "deviation_exceeded")


if __name__ == "__main__":
    unittest.main()
