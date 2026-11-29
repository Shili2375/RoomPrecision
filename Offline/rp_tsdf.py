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


def select_voxel(frames, poses, requested, budget_mb):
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
        if voxel >= .05:
            break
        voxel = min(.05, voxel * 1.4)
    raise ValueError("surface exceeds the TSDF block preflight budget even at 50 mm")


def fuse(frames, poses, requested=.012, budget_mb=256):
    try:
        import open3d as o3d
    except ImportError as error:
        raise ValueError("install Offline/requirements-reconstruction.txt to use offline TSDF") from error
    require(o3d.__version__ == "0.19.0", "Open3D 0.19.0 is the supported TSDF runtime; 0.20.0 can activate the wrong depth range")
    voxel, estimated = select_voxel(frames, poses, requested, budget_mb)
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


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("scan", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("--submap")
    p.add_argument("--max-frames", type=int, default=90)
    p.add_argument("--voxel-mm", type=float, default=12)
    p.add_argument("--budget-mib", type=int, default=256)
    p.add_argument("--refined", type=Path, help="folder created by refine.py for the same inputs and frame limit")
    args = p.parse_args()
    try:
        start = perf_counter()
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
        report.update(source, seconds=perf_counter()-start, poseSource="refined" if args.refined else "capture",
                      state="draft", absoluteAccuracy="UNKNOWN")
        (args.output/"tsdf-report.json").write_bytes(json_bytes(report))
        print(json_bytes(report).decode())
    except (ValueError, OSError, KeyError, TypeError) as error:
        p.exit(2, f"RoomPrecision TSDF: {error}\n")


if __name__ == "__main__":
    main()
