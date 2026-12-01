#!/usr/bin/env python3
"""Prepare one verified photo submap and optionally reconstruct it with COLMAP."""
import argparse
from collections import defaultdict
from pathlib import Path
from time import perf_counter

import numpy as np

from rp_package import contents, json_bytes, load_json, require, safe_path, uuid_string, validate_rigid
from rp_rgbd import image_header

PHOTO_TYPES = {"photogrammetry_rgb", "rgbd_sensor", "high_resolution_still", "manual_video_still"}


def prepare(scan, output, submap=None, max_frames=120):
    require(2 <= max_frames <= 240, "photo frame budget must be 2–240")
    with contents(scan) as (root, manifest, digest):
        require(manifest["kind"] == "scan", "photo preparation needs the complete scan with photos included")
        index = root / "capture/frames.jsonl"
        require(index.is_file() and 0 < index.stat().st_size <= 64*1024**2, "no valid photo frame index")
        subsets = defaultdict(list)
        ids = set()
        files = {item["path"]: item for item in manifest["files"]}
        with index.open("rb") as handle:
            while line := handle.readline(16*1024):
                require(len(line) < 16*1024 and line.endswith(b"\n"), "invalid frame index line")
                frame = load_json(line)
                sid, fid = frame.get("submapId"), frame.get("id")
                require(uuid_string(sid) and uuid_string(fid) and fid not in ids, "invalid/repeated frame identifier")
                ids.add(fid)
                require(len(ids) <= 50_000, "too many capture frames")
                name = frame.get("photo")
                if name is None:
                    continue
                safe_path(name)
                folder = Path(name).parent.name
                require((folder == fid or folder.endswith("-" + fid))
                        and name == f"capture/submaps/{sid}/frames/{folder}/photo.jpg"
                        and frame.get("imageKind") in PHOTO_TYPES
                        and name in files and files[name]["mediaType"] == "image/jpeg"
                        and 0 < files[name]["bytes"] <= 24*1024**2, "invalid photo payload")
                subsets[sid].append(frame)
        require(bool(subsets), "no synchronized photos; use a full package that includes images")
        if submap is None:
            photo_sessions = [s for s, frames in subsets.items() if any(f["imageKind"] == "photogrammetry_rgb" for f in frames)]
            pick = photo_sessions or list(subsets)
            require(len(pick) == 1, "multiple photo sessions in project; choose --submap")
            submap = pick[0]
        require(submap in subsets, "selected submap has no photos")
        selected = subsets[submap]
        require(all(type(f.get("timestamp")) in (int, float) and 0 <= f["timestamp"] < 10**12 for f in selected),
                "invalid camera timestamp")
        selected.sort(key=lambda f: (f["timestamp"], f["id"]))
        chosen = np.linspace(0, len(selected)-1, min(len(selected), max_frames), dtype=int)
        output.mkdir(parents=True, exist_ok=False)
        images = output / "images"
        images.mkdir()
        rows = []
        for index, position in enumerate(chosen):
            frame = selected[position]
            w, h = frame.get("width"), frame.get("height")
            require(type(w) is int and type(h) is int and 0 < w <= 8192 and 0 < h <= 8192, "photo exceeds dimensions limit")
            validate_rigid(frame["cameraToWorld"])
            camera = frame["intrinsics"]
            require(len(camera) == 4 and all(type(v) in (float, int) and abs(v) <= 50000 for v in camera)
                    and min(camera[:2]) > 0, "invalid source intrinsics")
            picture = (root / frame["photo"]).read_bytes()
            require(image_header(picture) == (w, h), "photo does not match camera metadata")
            name = f"{index:05d}.jpg"
            (images / name).write_bytes(picture)
            rows.append(dict(name=name, frameId=frame["id"], timestamp=frame["timestamp"], width=w, height=h,
                             intrinsics=camera, arkitCameraToWorld=frame["cameraToWorld"]))
        result = dict(sourceManifestHash=digest, projectId=manifest["projectId"], captureRevision=manifest["captureRevision"],
                      submapId=submap, availablePhotos=len(selected), selectedPhotos=len(rows), frames=rows)
        (output / "photo-index.json").write_bytes(json_bytes(result))
        return result


def _similarity(source, target):
    src_center, dst_center = source.mean(axis=0), target.mean(axis=0)
    x, y = source-src_center, target-dst_center
    if min(np.linalg.svd(x, compute_uv=False)[1], np.linalg.svd(y, compute_uv=False)[1]) < 1e-6:
        return None
    u, singular, vt = np.linalg.svd(y.T @ x)
    signs = np.ones(3)
    signs[-1] = np.linalg.det(u @ vt)
    scale = float(singular @ signs/np.sum(x*x))
    if not 0 < scale < 1e5:
        return None
    r = (u * signs) @ vt
    return scale, r, dst_center-scale*(r @ src_center)


def register_centers(source, target):
    """Verify alignment to the recorded camera centers; these remain AR estimates."""
    if len(source) < 6 or len(source) != len(target) or np.ptp(target, axis=0).max() < .2:
        return None, {"state": "UNKNOWN", "reason": "insufficient independent baseline in the camera trajectory"}
    random = np.random.default_rng(31727)
    best = None
    for _ in range(128):
        subset = random.choice(len(source), 3, replace=False)
        fit = _similarity(source[subset], target[subset])
        if fit is None:
            continue
        s, r, t = fit
        residual = np.linalg.norm((s*(source @ r.T)+t)-target, axis=1)
        keep = residual <= .05
        n = int(keep.sum())
        if n >= max(6, int(np.ceil(len(source)*.7))) and (best is None or n > best[0]):
            best = (n, keep)
    if best is None:
        return None, {"state": "UNKNOWN", "reason": "camera trajectories do not support a stable similarity"}
    fit = _similarity(source[best[1]], target[best[1]])
    if fit is None:
        return None, {"state": "UNKNOWN", "reason": "accepted camera trajectories are degenerate"}
    s, r, t = fit
    residual = np.linalg.norm((s*(source[best[1]] @ r.T)+t)-target[best[1]], axis=1)
    p95 = float(np.percentile(residual, 95))
    if p95 > .05:
        return None, {"state": "UNKNOWN", "reason": "alignment residual exceeds the AR trajectory gate"}
    return fit, {"state": "aligned_to_arkit_submap", "inliers": best[0], "candidatePoses": len(source),
                 "scaleMPerModelUnit": s, "rotationFromColmap": r.tolist(), "translationM": t.tolist(),
                 "cameraResidualP95M": p95}


def reconstruct(output, index, use_gpu=False):
    try:
        import pycolmap as colmap
    except ImportError as error:
        raise ValueError("install Offline/requirements-photogrammetry.txt to run COLMAP") from error
    images, database, maps_path = output / "images", output / "colmap.db", output / "sparse"
    frame_table = {f["name"]: f for f in index["frames"]}
    require(len(frame_table) >= 5, "sparse reconstruction needs at least five overlapping photos")
    maps_path.mkdir()
    reader = colmap.ImageReaderOptions()
    mode = colmap.CameraMode.AUTO
    values = np.asarray([f["intrinsics"] for f in index["frames"]])
    intrinsic = np.median(values, axis=0)
    same_size = len({(f["width"], f["height"]) for f in index["frames"]}) == 1
    share_camera = same_size and np.max(np.abs(values-intrinsic)) <= 3
    if share_camera:
        reader.camera_model = "PINHOLE"
        reader.camera_params = ",".join(f"{x:.9g}" for x in intrinsic)
        mode = colmap.CameraMode.SINGLE
    device = colmap.Device.cuda if use_gpu else colmap.Device.cpu
    extraction = colmap.FeatureExtractionOptions({"num_threads": 4, "max_image_size": 2000,
                                                   "use_gpu": use_gpu, "sift": {"max_num_features": 4096}})
    colmap.extract_features(database, images, camera_mode=mode, reader_options=reader,
                            extraction_options=extraction, device=device)
    matching = colmap.FeatureMatchingOptions({"num_threads": 4, "use_gpu": use_gpu})
    pairing = colmap.SequentialPairingOptions({"overlap": min(10, len(frame_table)-1), "loop_detection": False, "num_threads": 4})
    colmap.match_sequential(database, matching_options=matching, pairing_options=pairing, device=device)
    options = colmap.IncrementalPipelineOptions({"num_threads": 4, "random_seed": 13,
                                                  "min_model_size": 4, "ba_refine_focal_length": not share_camera,
                                                  "ba_refine_extra_params": not share_camera, "multiple_models": False})
    results = colmap.incremental_mapping(database, images, maps_path, options=options)
    require(bool(results), "COLMAP found no connected model for these images")
    model = max(results.values(), key=lambda m: m.num_points3D())
    poses, measured = [], []
    for image in model.images.values():
        if image.has_pose and image.name in frame_table:
            poses.append(image.projection_center())
            measured.append(frame_table[image.name]["arkitCameraToWorld"][12:15])
    require(len(poses) >= 4 and model.num_points3D() >= 50, "insufficient registered geometry")
    transform, alignment = register_centers(np.asarray(poses), np.asarray(measured))
    points = list(model.points3D.values())
    xyz, rgb = np.asarray([p.xyz for p in points]), np.asarray([p.color for p in points])
    if transform:
        s, r, t = transform
        xyz = s*(xyz @ r.T)+t
    require(np.isfinite(xyz).all(), "nonfinite reconstruction")
    coordinate_space = "arkit_submap_meters" if transform else "colmap_model_units"
    vertices = np.empty(len(xyz), dtype=[("xyz", "<f4", 3), ("rgb", "u1", 3)])
    vertices["xyz"], vertices["rgb"] = xyz, rgb
    with (output / "photo-sparse.ply").open("wb") as model_file:
        header = (f"ply\nformat binary_little_endian 1.0\ncomment coordinate_space {coordinate_space}\n"
                  f"element vertex {len(vertices)}\nproperty float x\nproperty float y\nproperty float z\n"
                  "property uchar red\nproperty uchar green\nproperty uchar blue\nend_header\n")
        model_file.write(header.encode("ascii"))
        model_file.write(vertices.tobytes())
    return dict(colmapVersion=colmap.__version__, registeredPhotos=len(poses), sparsePoints=len(points), alignment=alignment,
                geometry="sparse_colored_points",
                coordinateSpace=coordinate_space, absoluteAccuracy="UNKNOWN")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("scan", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--submap")
    parser.add_argument("--max-frames", type=int, default=120)
    parser.add_argument("--prepare-only", action="store_true")
    parser.add_argument("--gpu", action="store_true")
    args = parser.parse_args()
    start = perf_counter()
    try:
        index = prepare(args.scan, args.output, args.submap, args.max_frames)
        result = {key: val for key, val in index.items() if key != "frames"}
        if not args.prepare_only:
            result.update(reconstruct(args.output, index, args.gpu))
        result.update(state="prepared" if args.prepare_only else "draft", seconds=perf_counter()-start)
        (args.output / "photo-report.json").write_bytes(json_bytes(result))
        print(json_bytes(result).decode())
    except (OSError, ValueError, TypeError, KeyError, RuntimeError) as error:
        parser.exit(2, f"RoomPrecision photogrammetry: {error}\n")


if __name__ == "__main__":
    main()
