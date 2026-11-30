import unittest

import numpy as np
import open3d as o3d

from rp_tsdf import preview_geometry
from rp_decimate import bounded_preview


class PreviewMeshTests(unittest.TestCase):
    def test_bounded_contractions_keep_open_boundary_and_isolated_triangle(self):
        x, y = np.meshgrid(np.arange(14)*.01, np.arange(14)*.01)
        vertices = np.c_[x.ravel(), y.ravel(), np.zeros(x.size)]
        vertices = np.vstack([vertices, [[1,0,0], [1.01,0,0], [1,.01,0]]])
        grid = np.arange(x.size).reshape(x.shape)
        a, b, c, d = (part.ravel() for part in (grid[:-1,:-1],grid[:-1,1:],grid[1:,:-1],grid[1:,1:]))
        faces = np.vstack([np.c_[a,b,c],np.c_[b,d,c],[[196,197,198]]])
        boundary = grid[(x==0)|(x==x.max())|(y==0)|(y==y.max())]
        points, triangles = bounded_preview(vertices, faces, 211, .012)
        self.assertLessEqual(len(triangles),211)
        kept = set(map(tuple,points))
        self.assertTrue(set(map(tuple,vertices[boundary])).issubset(kept))
        self.assertTrue(any(np.array_equal(points[t],vertices[-3:]) for t in triangles))
        self.assertIsNone(bounded_preview(vertices,faces,211,.0001))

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
