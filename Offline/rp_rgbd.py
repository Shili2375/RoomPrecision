"""Load synchronized RGB-D records from one verified field submap."""
from math import isfinite
from pathlib import Path
import struct

import cv2
import numpy as np

from rp_package import contents, load_json, read_json, require, safe_path, validate_rigid, uuid_string

AXIS = np.diag([1., -1., -1., 1.])  # OpenCV camera -> ARKit camera.


def image_header(jpeg):
    """Bound JPEG decoding by the dimensions declared in its frame header."""
    require(jpeg[:2] == b"\xff\xd8", "photo is not a JPEG")
    at = 2
    while at+4 < min(len(jpeg), 2**20) and jpeg[at] == 255:
        marker = jpeg[at+1]
        if marker == 255:
            at += 1
            continue
        length, = struct.unpack_from(">H", jpeg, at+2)
        require(length >= 2 and at+2+length <= len(jpeg), "invalid JPEG segment")
        if marker in (0xc0, 0xc1, 0xc2, 0xc3):
            require(length >= 8, "invalid JPEG frame header")
            height, width = struct.unpack_from(">HH", jpeg, at+5)
            return width, height
        if marker == 0xda:
            break
        at += 2+length
    raise ValueError("JPEG frame header not found")


def _payload(root, name, length=None, maximum=24*1024**2):
    path = root / safe_path(name)
    size = path.stat().st_size
    require(0 < size <= maximum and (length is None or size == length), "RGB-D payload size mismatch")
    return path.read_bytes()


def load_submap(path, requested=None, max_frames=90, *, subpixel=False, keep_color=False):
    if subpixel:
        from refine import vision_thumbnail
    require(2 <= max_frames <= 180, "RGB-D frame limit must be 2–180")
    with contents(path) as (root, manifest, fingerprint):
        require(manifest["kind"] == "scan", "RGB-D refinement needs the full capture package")
        index = root / "capture/frames.jsonl"
        require(index.is_file() and index.stat().st_size <= 64*1024**2, "RGB-D frame index unavailable or oversized")
        index_by_submap = {}
        ids = set()
        keys = set()
        with index.open("rb") as handle:
            for _ in range(50_001):
                line = handle.readline(16*1024)
                if not line:
                    break
                require(len(line) < 16*1024 and line.endswith(b"\n"), "invalid frame index line")
                f = load_json(line)
                sid, fid = f.get("submapId"), f.get("id")
                require(uuid_string(sid) and uuid_string(fid) and fid not in ids, "invalid or duplicate frame identity")
                ids.add(fid)
                require(len(ids) <= 50_000, "frame index exceeds limit")
                if f.get("depth") and f.get("confidence"):
                    timestamp = f["timestamp"]
                    require(type(timestamp) in (int, float) and isfinite(timestamp) and timestamp >= 0
                            and (sid, timestamp) not in keys, "duplicate or invalid frame timestamp")
                    keys.add((sid, timestamp))
                    index_by_submap.setdefault(sid, []).append(f)
        require(bool(index_by_submap), "no recorded raw depth and confidence pairs")
        snapshot = root / "field/project.json"
        featured = read_json(snapshot).get("mainSubmap") if snapshot.is_file() else None
        if requested is None:
            if featured in index_by_submap:
                requested = featured
            else:
                require(len(index_by_submap) == 1, "select one submap with --submap")
                requested = next(iter(index_by_submap))
        require(requested in index_by_submap, "submap does not contain usable depth")
        records = sorted(index_by_submap[requested], key=lambda f: f["timestamp"])
        require(len(records) >= 2, "at least two RGB-D/depth records are required")
        submap = read_json(root / f"capture/submaps/{requested}/submap.json")
        require(submap["id"] == requested, "frame/submap mismatch")
        transform = submap.get("worldFromSubmap")
        if transform is not None:
            validate_rigid(transform)
        world = np.asarray(transform, dtype=float).reshape(4, 4, order="F") if transform is not None else np.eye(4)
        cal = submap.get("calibration") or {"scale": 1, "offsetM": 0}
        require(.9 <= cal["scale"] <= 1.1 and abs(cal["offsetM"]) <= .1, "invalid submap depth calibration")
        select = np.linspace(0, len(records)-1, min(max_frames, len(records)), dtype=int)
        frames = []
        orb = cv2.ORB_create(nfeatures=2500)
        prefix = f"capture/submaps/{requested}/frames/"
        for i in select:
            f = records[i]
            w, h, dw, dh = (f[n] for n in ("width", "height", "depthWidth", "depthHeight"))
            require(all(type(n) is int and 0 < n <= limit for n, limit in zip((w, h, dw, dh), (4096, 4096, 1024, 1024))),
                    "invalid RGB-D dimensions")
            require(isinstance(f["depth"], str) and f["depth"].startswith(prefix), "cross-submap depth payload")
            folder = f["depth"][len(prefix):].split("/")[0]
            require(folder == f["id"] or folder.endswith("-" + f["id"]), "depth frame identity mismatch")
            for name, filename in (("depth","depth.f32"), ("confidence","confidence.u8"), ("photo","photo.jpg")):
                if f.get(name) is not None:
                    require(f[name] == prefix + folder + "/" + filename, "payload belongs to another RGB-D frame")
            pixel_count = dw*dh
            depth = np.frombuffer(_payload(root, f["depth"], pixel_count*4), "<f4").reshape(dh, dw).astype(float)
            confidence = np.frombuffer(_payload(root, f["confidence"], pixel_count), np.uint8).reshape(dh, dw)
            depth = depth*cal["scale"] + cal["offsetM"]
            depth[(confidence != 2) | ~np.isfinite(depth) | (depth < .25) | (depth > 4)] = np.nan
            pose = f["cameraToWorld"]
            validate_rigid(pose)
            prior = world @ np.asarray(pose, dtype=float).reshape(4, 4, order="F") @ AXIS
            k = f["intrinsics"]
            require(isinstance(k, list) and len(k) == 4 and all(type(v) in (float, int) and isfinite(v) for v in k)
                    and min(k[:2]) > 0, "invalid camera intrinsics")
            intrinsics = np.array([[k[0], 0, k[2]], [0, k[1], k[3]], [0, 0, 1]], dtype=float)
            kp, desc, vision_gray, rgba = [], None, None, None
            if f.get("photo"):
                require(f["imageKind"] in ("rgbd_sensor", "manual_rgbd_sensor", "high_resolution_rgbd"),
                        "a still cannot use a nearby frame's depth")
                jpeg = _payload(root, f["photo"])
                require(image_header(jpeg) == (w, h), "JPEG dimensions differ from matching intrinsics")
                flags = cv2.IMREAD_COLOR if keep_color else cv2.IMREAD_GRAYSCALE
                image = cv2.imdecode(np.frombuffer(jpeg, np.uint8), flags | cv2.IMREAD_IGNORE_ORIENTATION)
                require(image is not None and image.shape[:2] == (h, w), "invalid RGB image")
                if keep_color:
                    scale = min(1., 720/max(w, h))
                    rgb = cv2.resize(image, (max(2, round(w*scale)), max(2, round(h*scale))),
                                     interpolation=cv2.INTER_AREA) if scale < 1 else image
                    rgba = cv2.cvtColor(rgb, cv2.COLOR_BGR2RGBA)
                    image = cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)
                kp, desc = orb.detectAndCompute(image, None)
                if subpixel:
                    vision_gray = vision_thumbnail(image)
            frames.append(dict(depth=depth, K=intrinsics, pose=prior, keypoints=kp, desc=desc, width=w, height=h,
                               visionGray=vision_gray, rgba=rgba))
        return frames, dict(sourceManifestHash=fingerprint, submapId=requested, originalDepthFrames=len(records),
                            coordinateSpace="project" if transform is not None else "isolated_submap",
                            rgbFrames=sum(records[i].get("photo") is not None for i in select))
