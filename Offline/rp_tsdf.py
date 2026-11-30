"""Fuse a verified capture submap into a deterministic offline TSDF surface."""
import argparse
from pathlib import Path
from time import perf_counter
from uuid import UUID, uuid5

import numpy as np

from refine import backproject
from rp_model import write_glb
from rp_package import json_bytes, read_json, require, validate_rigid
from rp_rgbd import load_submap

SAMPLE_STRIDE = 4
BLOCK_SIDE = 16


def world_samples(frame, pose):
    depth = frame["depth"]
    h, w = depth.shape
    y, x = np.mgrid[0:h:SAMPLE_STRIDE, 0:w:SAMPLE_STRIDE]
    z = depth[y, x]
    good = np.isfinite(z)
    pixels = np.column_stack((x[good]*frame["width"]/w, y[good]*frame["height"]/h))
    local = backproject(pixels, z[good], frame["K"])
    return local @ pose[:3, :3].T + pose[:3, 3]


def select_voxel(frames, poses, requested, budget_mb, *, allow_coarsening=True):
    require(.006 <= requested <= .05 and 32 <= budget_mb <= 1024, "voxel or memory budget out of range")
    samples = [world_samples(f, p) for f, p in zip(frames, poses)]
    require(sum(len(a) for a in samples) >= 100, "insufficient high-confidence depth for a surface")
    voxel = requested
    while voxel <= .05 + 1e-12:
        limit = budget_mb * 1024**2 // (BLOCK_SIDE**3 * 24)
        blocks = set()
        for points in samples:
            # Reserve a halo around the surface band at the same sampling used
            # by the volume allocator. Process each pose without a dense grid.
            band = max(.025, voxel*3)
            low = np.floor((points-band)/(voxel*BLOCK_SIDE)).astype(np.int32)
            high = np.floor((points+band)/(voxel*BLOCK_SIDE)).astype(np.int32)
            for i in (0, 1):
                for j in (0, 1):
                    for k in (0, 1):
                        cells = np.column_stack((high[:, 0] if i else low[:, 0],
                                                 high[:, 1] if j else low[:, 1],
                                                 high[:, 2] if k else low[:, 2]))
                        blocks.update(map(tuple, np.unique(cells, axis=0)))
            if len(blocks) > limit:
                break
        if len(blocks) <= limit:
            return voxel, len(blocks)
        if not allow_coarsening:
            raise ValueError(f"requested {voxel*1000:g} mm TSDF exceeds the {budget_mb} MiB block budget")
        if voxel >= .05:
            break
        voxel = min(.05, voxel * 1.4)
    raise ValueError("surface exceeds the TSDF block preflight budget even at 50 mm")


def fuse(frames, poses, requested=.012, budget_mb=256, *, allow_coarsening=True):
    try:
        import open3d as o3d
    except ImportError as error:
        raise ValueError("install Offline/requirements-reconstruction.txt to use offline TSDF") from error
    require(o3d.__version__ == "0.19.0", "Open3D 0.19.0 is the supported TSDF runtime; 0.20.0 can activate the wrong depth range")
    voxel, estimated = select_voxel(frames, poses, requested, budget_mb, allow_coarsening=allow_coarsening)
    volume = o3d.pipelines.integration.ScalableTSDFVolume(
        voxel_length=voxel, sdf_trunc=max(.025, voxel*3),
        color_type=o3d.pipelines.integration.TSDFVolumeColorType.NoColor,
        volume_unit_resolution=BLOCK_SIDE, depth_sampling_stride=SAMPLE_STRIDE)
    used = 0
    for frame, pose in zip(frames, poses):
        depth = np.nan_to_num(frame["depth"], nan=0).astype(np.float32)
        if np.count_nonzero(depth) < 20:
            continue
        h, w = depth.shape
        k = frame["K"]
        intrinsics = o3d.camera.PinholeCameraIntrinsic(
            w, h, k[0, 0]*w/frame["width"], k[1, 1]*h/frame["height"],
            k[0, 2]*w/frame["width"], k[1, 2]*h/frame["height"])
        color = o3d.geometry.Image(np.zeros((h, w, 3), dtype=np.uint8))
        image = o3d.geometry.RGBDImage.create_from_color_and_depth(
            color, o3d.geometry.Image(depth), depth_scale=1., depth_trunc=4.01, convert_rgb_to_intensity=False)
        volume.integrate(image, intrinsics, np.linalg.inv(pose))
        used += 1
    mesh = volume.extract_triangle_mesh()
    vertices, faces = np.asarray(mesh.vertices).copy(), np.asarray(mesh.triangles).copy()
    require(0 < len(vertices) <= 1_000_000 and 0 < len(faces) <= 2_000_000, "insufficient or oversized TSDF surface")
    return vertices, faces, dict(voxelM=voxel, requestedVoxelM=requested, estimatedActiveBlocks=estimated,
                                 preflightBudgetMiB=budget_mb, integratedFrames=used, vertices=len(vertices),
                                 triangles=len(faces), open3dVersion=o3d.__version__)


def _surface_samples(vertices, faces):
    """Sample vertices and interior points, including all six extreme vertices."""
    indices = np.linspace(0, len(vertices)-1, min(16000, len(vertices)), dtype=int)
    face_indices = np.linspace(0, len(faces)-1, min(16000, len(faces)), dtype=int)
    extrema = np.r_[vertices.argmin(axis=0), vertices.argmax(axis=0)]
    return np.vstack((vertices[indices], vertices[extrema], vertices[faces[face_indices]].mean(axis=1)))


def _distance_stats(o3d, points, mesh):
    scene = o3d.t.geometry.RaycastingScene(nthreads=4)
    scene.add_triangles(o3d.t.geometry.TriangleMesh.from_legacy(mesh))
    query = o3d.core.Tensor(points.astype(np.float32))
    distances = scene.compute_distance(query, nthreads=4).numpy().astype(float)
    require(np.isfinite(distances).all(), "cannot evaluate preview surface deviation")
    return dict(samples=len(distances), p95MM=float(np.percentile(distances, 95))*1000,
                maxMM=float(np.max(distances))*1000)


def preview_geometry(vertices, faces, target_triangles, max_deviation_m):
    """Create a display draft only if sampled surface deviation remains acceptable."""
    import open3d as o3d

    require(64 <= target_triangles <= 2_000_000 and .0005 <= max_deviation_m <= .05,
            "preview target or surface deviation budget is out of range")
    report = dict(targetTriangles=target_triangles, limitMM=max_deviation_m*1000,
                  sourceTriangles=len(faces), accuracy="UNKNOWN", comparison="sampled_bidirectional_surface_distance")
    if len(faces) <= target_triangles:
        return None, dict(report, state="source_within_budget")
    source = o3d.geometry.TriangleMesh(o3d.utility.Vector3dVector(vertices), o3d.utility.Vector3iVector(faces))
    draft = source.simplify_quadric_decimation(target_triangles, boundary_weight=10)
    draft.remove_degenerate_triangles()
    draft.remove_unreferenced_vertices()
    points, triangles = np.asarray(draft.vertices), np.asarray(draft.triangles)
    report["candidateTriangles"] = len(triangles)
    if not (0 < len(triangles) <= target_triangles) or not np.isfinite(points).all():
        return None, dict(report, state="target_unavailable")
    direct = _distance_stats(o3d, _surface_samples(vertices, faces), draft)
    reverse = _distance_stats(o3d, _surface_samples(points, triangles), source)
    report.update(sourceToPreview=direct, previewToSource=reverse)
    if max(direct["maxMM"], reverse["maxMM"]) > report["limitMM"]:
        from rp_decimate import bounded_preview
        candidate = bounded_preview(vertices, faces, target_triangles, max_deviation_m)
        if candidate is None:
            return None, dict(report, state="deviation_exceeded")
        points, triangles = candidate
        bounded = o3d.geometry.TriangleMesh(o3d.utility.Vector3dVector(points), o3d.utility.Vector3iVector(triangles))
        report["rejectedQuadric"] = dict(sourceToPreview=direct, previewToSource=reverse)
        report.update(method="bounded_edge_contraction", candidateTriangles=len(triangles),
                      sourceToPreview=_distance_stats(o3d, _surface_samples(vertices, faces), bounded),
                      previewToSource=_distance_stats(o3d, _surface_samples(points, triangles), source))
        if max(report[key]["maxMM"] for key in ("sourceToPreview", "previewToSource")) > report["limitMM"]:
            return None, dict(report, state="deviation_exceeded")
    return (points.copy(), triangles.copy()), dict(report, state="draft")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("scan", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("--submap")
    p.add_argument("--max-frames", type=int, default=90)
    p.add_argument("--voxel-mm", type=float, default=12)
    p.add_argument("--budget-mib", type=int, default=256)
    p.add_argument("--refined", type=Path, help="folder created by refine.py for the same inputs and frame limit")
    p.add_argument("--preview-triangles", type=int, help="optional triangle budget for a separate display mesh")
    p.add_argument("--preview-max-mm", type=float, default=12, help="maximum sampled source-to-draft or reverse deviation")
    args = p.parse_args()
    try:
        start = perf_counter()
        preview_path = args.output/"tsdf-preview.glb"
        require(not preview_path.exists(), "use a fresh output directory when a preview mesh already exists")
        frames, source = load_submap(args.scan, args.submap, args.max_frames)
        poses = [f["pose"] for f in frames]
        if args.refined:
            report = read_json(args.refined / "visual-report.json")
            require(all(report.get(k) == source[k] for k in ("sourceManifestHash", "submapId"))
                    and report.get("frames") == len(frames), "refinement and TSDF inputs differ")
            path = args.refined / "camera-to-world.npy"
            require(path.stat().st_size < 65536, "pose track exceeds size limit")
            poses = np.load(path, allow_pickle=False)
            require(poses.shape == (len(frames), 4, 4), "invalid pose track size")
            for pose in poses:
                validate_rigid(pose.ravel(order="F").tolist())
        vertices, faces, report = fuse(frames, poses, args.voxel_mm/1000, args.budget_mib)
        args.output.mkdir(parents=True, exist_ok=True)
        identifier = str(uuid5(UUID(source["submapId"]), "tsdf-observed-v1"))
        write_glb(args.output/"observed-tsdf.glb", [(identifier, vertices, faces, None)])
        if args.preview_triangles is not None:
            candidate, preview = preview_geometry(vertices, faces, args.preview_triangles, args.preview_max_mm/1000)
            if candidate is not None:
                write_glb(preview_path, [(identifier, *candidate, None)])
                preview["file"] = preview_path.name
            report["preview"] = preview
        report.update(source, seconds=perf_counter()-start, poseSource="refined" if args.refined else "capture",
                      state="draft", absoluteAccuracy="UNKNOWN")
        (args.output/"tsdf-report.json").write_bytes(json_bytes(report))
        print(json_bytes(report).decode())
    except (ValueError, OSError, KeyError, TypeError) as error:
        p.exit(2, f"RoomPrecision TSDF: {error}\n")


if __name__ == "__main__":
    main()
