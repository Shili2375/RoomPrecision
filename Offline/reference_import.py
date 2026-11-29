#!/usr/bin/env python3
"""Read-only Polycam raw-export inventory and explicit, experimental conversion."""
import argparse
from collections import Counter
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path
import re
import stat
import struct
from tempfile import TemporaryDirectory
from uuid import NAMESPACE_URL, uuid5
from zipfile import BadZipFile, ZipFile

import cv2
import numpy as np

from rp_package import COORDINATES, file_hash, json_bytes, load_json, read_json, require, safe_path, validate_rigid, write_package
from rp_rgbd import AXIS, image_header
from refine import write_ply

IMPORTER = "roomprecision-reference-v1"
MAX_FILE = 24 * 1024**2


@contextmanager
def inventory(path):
    require(path.suffix.lower() == ".zip" and path.is_file(), "a Developer Mode RAW ZIP is required; an IPA is not capture data")
    with ZipFile(path) as archive:
        files, seen, size = {}, set(), 0
        infos = archive.infolist()
        require(0 < len(infos) <= 20_000, "ZIP directory count exceeds bounds")
        for info in infos:
            name = info.filename
            require(not re.match(r"^Payload/[^/]+\.app(?:/|$)", name, re.I), "an app archive is not a scan")
            require(info.orig_filename == name, "invalid archive name")
            canonical = safe_path(name.rstrip("/") if info.is_dir() else name).lower()
            require(canonical not in seen and not (info.flag_bits & 1), "duplicate or encrypted raw member")
            seen.add(canonical)
            mode = stat.S_IFMT(info.external_attr >> 16)
            require(mode in (0, stat.S_IFREG, stat.S_IFDIR) and
                    (mode != stat.S_IFDIR or info.is_dir()), "unsupported archive entry type")
            if info.is_dir():
                continue
            require(0 < info.file_size <= 1024**3 and info.file_size <= max(1, info.compress_size)*500,
                    "unsafe raw archive size/compression ratio")
            size += info.file_size
            require(size <= 24 * 1024**3, "raw capture exceeds archive budget")
            files[name] = info
        file_names = {key.lower() for key in files}
        for name in files:
            parts = name.lower().split("/")
            require(all("/".join(parts[:i]) not in file_names for i in range(1, len(parts))),
                    "file/directory collision in raw ZIP")
        yield archive, files


def raw_inventory(path):
    with inventory(path) as (_, files):
        return dict(conversionStatus="UNKNOWN", archiveSHA256=file_hash(path), files=len(files),
                    extensions=dict(Counter(Path(n).suffix.lower() for n in files)),
                    sourceBytes=sum(info.file_size for info in files.values()),
                    note="Inventory only. Production encoding, time and coordinate alignment require a real capture export.")


def _read(archive, files, name, limit):
    name = safe_path(name)
    require(name in files and files[name].file_size <= limit, f"missing or oversized selected frame file: {name}")
    with archive.open(files[name]) as handle:
        content = handle.read(limit+1)
    require(len(content) == files[name].file_size, "truncated raw member")
    return content


def _png(data, width, height, bits):
    require(len(data) >= 33 and data[:8] == b"\x89PNG\r\n\x1a\n" and data[12:16] == b"IHDR", "invalid depth/quality PNG")
    w, h, bit_depth, color = struct.unpack_from(">IIBB", data, 16)
    require((w, h, bit_depth, color) == (width, height, bits, 0), "PNG dimensions, bit depth or channels do not match profile")
    decoded = cv2.imdecode(np.frombuffer(data, np.uint8), cv2.IMREAD_UNCHANGED)
    require(decoded is not None and decoded.shape == (h, w)
            and decoded.dtype == (np.uint16 if bits == 16 else np.uint8), "invalid grayscale PNG")
    return decoded.reshape(-1)


def convert(source, profile, output):
    p = read_json(profile)
    keys = {"schemaVersion", "sourceVersion", "synthetic", "worldFromProvider", "transformSource",
            "cameraConvention", "poseDirection", "translationScaleM", "secondsPerTick", "depthEncoding",
            "depthScaleM", "confidenceEncoding", "confidenceValues", "frames", "observations"}
    require(isinstance(p, dict) and p.keys() == keys and type(p["schemaVersion"]) is int and p["schemaVersion"] == 1
            and type(p["synthetic"]) is bool
            and p["cameraConvention"] in ("opencv", "arkit")
            and p["poseDirection"] in ("world_from_camera", "camera_from_world")
            and p["depthEncoding"] in ("f32le", "png-u16") and p["confidenceEncoding"] in ("u8", "png-u8")
            and isinstance(p["sourceVersion"], str) and isinstance(p["transformSource"], str)
            and isinstance(p["observations"], str) and bool(p["observations"].strip()), "unsupported explicit conversion profile")
    for key in ("depthScaleM", "secondsPerTick", "translationScaleM"):
        require(type(p[key]) in (float, int) and 0 < p[key] <= 100, f"invalid explicit scale: {key}")
    mapping = p["confidenceValues"]
    require(isinstance(mapping, dict) and set(mapping.values()) == {0, 1, 2}
            and all(type(i) is int and re.fullmatch(r"0|[1-9][0-9]{0,2}", key) and int(key) <= 255
                    for key, i in mapping.items()), "confidence mapping must explicitly cover low, medium and high")
    validate_rigid(p["worldFromProvider"])
    alignment = np.asarray(p["worldFromProvider"], float).reshape(4, 4, order="F")
    frames = p["frames"]
    require(isinstance(frames, list) and 2 <= len(frames) <= 480, "select 2–480 explicitly matched RGB-D records")
    stamp = datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")
    with inventory(source) as (archive, zip_files), TemporaryDirectory(prefix="roomprecision-reference-") as temporary:
        root = Path(temporary)
        archive_hash = file_hash(source)
        namespace = uuid5(NAMESPACE_URL, archive_hash + file_hash(profile))
        project, submap = str(uuid5(namespace, "project")), str(uuid5(namespace, "submap"))
        origin = f"capture/submaps/{submap}"
        payload, rows, points = {}, [], []
        source_entries, times = set(), set()

        def save(name, data, media, role):
            target = root / f"payload-{len(payload):05d}"
            target.write_bytes(data)
            payload[name] = (target, media, role)

        def record(name, obj, role):
            save(name, json_bytes(obj), "application/json", role)

        for index, f in enumerate(frames):
            require(isinstance(f, dict) and f.keys() <= {"camera", "depth", "confidence", "photo", "width", "height"}
                    and {"camera", "depth", "confidence", "width", "height"} <= f.keys(),
                    "unsupported frame mapping")
            camera = load_json(_read(archive, zip_files, f["camera"], 256 * 1024))
            w, h, dw, dh = camera["width"], camera["height"], f["width"], f["height"]
            require(all(type(v) is int and 0 < v <= bound for v, bound in zip((w, h, dw, dh), (4096, 4096, 1024, 1024))),
                    "invalid image size in profile/camera metadata")
            timestamp = camera["timestamp"]
            require(type(timestamp) in (int, float) and 0 <= timestamp < 10**16 and timestamp not in times,
                    "invalid or duplicate frame timestamp")
            times.add(timestamp)
            ts = timestamp * p["secondsPerTick"]
            k = [camera[key] for key in ("fx", "fy", "cx", "cy")]
            require(all(type(v) in (int, float) and abs(v) < 100_000 for v in k) and min(k[:2]) > 0, "invalid intrinsics")
            m = np.eye(4)
            m[:3] = np.array([[camera[f"t_{i}{j}"] for j in range(4)] for i in range(3)], dtype=float)
            m[:3, 3] *= p["translationScaleM"]
            validate_rigid(m.ravel(order="F").tolist())
            if p["poseDirection"] == "camera_from_world":
                m = np.linalg.inv(m)
            pose = alignment @ m @ (AXIS if p["cameraConvention"] == "opencv" else np.eye(4))
            columns = pose.ravel(order="F").tolist()
            validate_rigid(columns)
            for key in ("camera", "depth", "confidence", "photo"):
                if key in f:
                    require(f[key] not in source_entries, "profile reuses an input observation in multiple slots")
                    source_entries.add(f[key])
            count = dw*dh
            limb = _read(archive, zip_files, f["depth"], MAX_FILE)
            depth = np.frombuffer(limb, "<f4") if p["depthEncoding"] == "f32le" else _png(limb, dw, dh, 16)
            require(len(depth) == count, "depth sample count differs from explicit resolution")
            depth = depth.astype(np.float64) * p["depthScaleM"]
            require(np.count_nonzero((depth > 0) & (depth < 20)) > 0, "no valid depth after explicit scale")
            depth[~np.isfinite(depth) | (depth <= 0) | (depth >= 20)] = np.nan
            limb = _read(archive, zip_files, f["confidence"], MAX_FILE)
            confidence = np.frombuffer(limb, "u1") if p["confidenceEncoding"] == "u8" else _png(limb, dw, dh, 8)
            require(len(confidence) == count and all(str(int(v)) in mapping for v in np.unique(confidence)),
                    "confidence resolution or value is unverified")
            lut = np.zeros(256, dtype=np.uint8)
            for value, normalized in mapping.items():
                lut[int(value)] = normalized
            confidence = lut[confidence]
            identifier = str(uuid5(namespace, f"frame-{index}"))
            directory = f"{origin}/frames/{index:06d}-{identifier}"
            dpath, cpath = directory+"/depth.f32", directory+"/confidence.u8"
            save(dpath, depth.astype("<f4").tobytes(), "application/octet-stream", "converted_depth")
            save(cpath, confidence.tobytes(), "application/octet-stream", "converted_confidence")
            row = dict(id=identifier, submapId=submap, timestamp=ts, width=w, height=h, depthWidth=dw, depthHeight=dh,
                       intrinsics=k, cameraToWorld=columns, depth=dpath, confidence=cpath)
            if "photo" in f:
                photo = _read(archive, zip_files, f["photo"], MAX_FILE)
                require(image_header(photo) == (w, h), "photo differs from camera resolution")
                row.update(imageKind="rgbd_sensor", photo=directory+"/photo.jpg")
                save(row["photo"], photo, "image/jpeg", "source_photo")
            record(directory+"/frame.json", row, "camera_frame")
            rows.append(row)
            step = max(1, int(np.ceil(np.sqrt(count*len(frames)/160_000))))
            y, x = np.mgrid[0:dh:step, 0:dw:step]
            z = depth.reshape(dh, dw)[y, x]
            good = (confidence.reshape(dh, dw)[y, x] == 2) & np.isfinite(z)
            z = z[good]
            xyz = np.column_stack(((x[good]*w/dw-k[2])*z/k[0], -(y[good]*h/dh-k[3])*z/k[1], -z))
            points.append(xyz @ pose[:3, :3].T + pose[:3, 3])
        xyz = np.concatenate(points)
        require(len(xyz) >= 12 and np.max(np.abs(xyz)) < 10_000, "no bounded preview from declared projection")
        geom = "geometry/import-preview.ply"
        path = root / geom
        path.parent.mkdir(parents=True, exist_ok=True)
        write_ply(path, xyz)
        payload[geom] = (path, "application/octet-stream", "converted_preview")
        save("capture/frames.jsonl", b"".join(json_bytes(r)+b"\n" for r in sorted(rows, key=lambda r: r["timestamp"])),
             "application/x-ndjson", "camera_frames")
        # The camera transforms above are already in the RoomPrecision world frame.
        # Keep the original direction/scales and the source hash for reconstruction.
        external = dict(sourceProvider="Polycam", sourceVersion=p["sourceVersion"], sourceExportFormat="explicit_raw_zip_v1",
                        sourceArchiveHash=archive_hash, importerVersion=IMPORTER, transformSource=p["transformSource"],
                        conversionEvidence=dict(status="SYNTHETIC" if p["synthetic"] else "UNKNOWN", notes=p["observations"],
                                                profileSHA256=file_hash(profile)))
        record(origin+"/submap.json", dict(id=submap, startedAt=stamp, state="primary", worldFromSubmap=np.eye(4).ravel().tolist(),
                                           reason="第三方数据经显式映射 · 生产兼容性待真实样本验证",
                                           frameCount=len(rows), droppedFrames=0, meshCount=0), "submap")
        record("field/project.json", dict(schemaVersion=1, id=project, name="参考采集", createdAt=stamp,
            device="synthetic" if p["synthetic"] else "external", os="external", revision=1, geometryRevision=1,
            worldFromCapture=p["worldFromProvider"], externalSource=external, mainSubmap=submap, geometryPath=geom, cloudPath=geom,
            objects=[], features=[], anchors=[], marks=[], measurements=[], designs=[], review={"checks": {}, "reviewer": ""}),
            "project_snapshot")
        manifest = dict(schemaVersion=1, kind="scan", projectId=project, captureRevision=1, createdAt=stamp,
                        appVersion="0.5.0", device="synthetic" if p["synthetic"] else "external", os="external",
                        unit=dict(geometry="m", measurement="mm", angle="deg"),
                        coordinates=dict(COORDINATES, worldFromCapture=p["worldFromProvider"]),
                        missing=[dict(path="geometry/mesh_chunks", reason="no verified source mesh conversion"),
                                 dict(path="calibration/device.json", reason="unknown device calibration")],
                        sources=["synthetic" if p["synthetic"] else "sensor_observed"], state="draft", **external)
        _, fingerprint = write_package(output, manifest, payload)
        return dict(projectId=project, manifestHash=fingerprint, frameCount=len(rows), sourceArchiveHash=archive_hash,
                    conversionStatus=external["conversionEvidence"]["status"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    cmds = parser.add_subparsers(dest="command", required=True)
    for command in ("inspect", "convert"):
        sub = cmds.add_parser(command)
        sub.add_argument("archive", type=Path)
        if command == "convert":
            sub.add_argument("profile", type=Path)
            sub.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        result = raw_inventory(args.archive) if args.command == "inspect" else convert(args.archive, args.profile, args.output)
        print(json_bytes(result).decode())
    except (OSError, BadZipFile, ValueError, TypeError, KeyError, cv2.error) as err:
        parser.exit(2, f"RoomPrecision reference: {err}\n")


if __name__ == "__main__":
    main()
