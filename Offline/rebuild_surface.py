"""Build a photo-textured reconstruction draft and return it to the same iOS project."""
import argparse
import ctypes as c
from datetime import datetime, timezone
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

import cv2
import numpy as np
from scipy.spatial import cKDTree

from colorize import FACE, read_mesh
from refine import observations, optimize
from rp_package import contents, json_bytes, read_json, require, safe_path, write_package
from rp_rgbd import AXIS, load_submap
from rp_tsdf import fuse, preview_geometry

NATIVE = Path(__file__).resolve().parents[1] / "Sources" / "RoomReconstructionNative"
FLOATS = c.POINTER(c.c_float)
INDICES = c.POINTER(c.c_uint32)
BYTES = c.POINTER(c.c_uint8)
DOUBLES = c.POINTER(c.c_double)


class Mesh(c.Structure):
    _fields_ = [("xyz", FLOATS), ("indices", INDICES), ("classes", BYTES),
                ("vertexCount", c.c_size_t), ("faceCount", c.c_size_t)]


class Texture(c.Structure):
    _fields_ = [("uv", FLOATS), ("mask", BYTES), ("rgba", BYTES), ("width", c.c_uint32), ("height", c.c_uint32)]


class Instance(c.Structure):
    _fields_ = [("minimum", c.c_float*3), ("maximum", c.c_float*3), ("classification", c.c_uint8)]


class Metrics(c.Structure):
    _fields_ = [(name, c.c_uint32) for name in (
        "inputFaces", "mergedVertices", "invalidFaces", "duplicateFaces", "fragments", "contradictedFaces",
        "reorientedFaces", "adjustedVertices", "repairFaces", "openEdges", "structuralFaces", "instances",
        "depthFrames", "photoFrames", "texturedFaces", "observedTexels", "insideTexels")] + [
        (name, c.c_float) for name in ("maxAdjustmentM", "texturedAreaFraction", "exposureMin", "exposureMax")]


def build_native(directory):
    command = shutil.which("c++")
    require(command is not None and os.name != "nt", "compile the native library and pass --library on Windows")
    output = directory / "roomreconstruction.so"
    subprocess.run([command, "-O3", "-std=c++17", "-DNDEBUG", "-DXA_MULTITHREADED=0", "-shared", "-fPIC",
                    "-I", str(NATIVE/"include"), *(str(NATIVE/name) for name in (
                        "Reconstruction.cpp", "Geometry.cpp", "Texture.cpp", "vendor/xatlas.cpp")),
                    "-o", str(output)], check=True)
    return output


def _load_library(path):
    library = c.CDLL(str(path.absolute()))
    require(hasattr(library, "rpr_texture_tsdf") and hasattr(library, "rpr_texture_status"),
            "native reconstruction library is outdated; rebuild it from the same checkout")
    signatures = [
        ("create", c.c_void_p, []), ("destroy", None, [c.c_void_p]),
        ("error", c.c_char_p, [c.c_void_p]),
        ("add_frame", c.c_int, [c.c_void_p, DOUBLES, DOUBLES, c.c_uint32, c.c_uint32,
                              FLOATS, BYTES, c.c_uint32, c.c_uint32, BYTES, c.c_uint32, c.c_uint32]),
        ("run", c.c_int, [c.c_void_p, Mesh, c.c_uint32]), ("texture_tsdf", c.c_int, [c.c_void_p, Mesh, c.c_uint32]),
        ("surface", Mesh, [c.c_void_p]),
        ("structure", Mesh, [c.c_void_p]), ("texture", Texture, [c.c_void_p]), ("stats", Metrics, [c.c_void_p]),
        ("texture_status", c.c_char_p, [c.c_void_p]),
        ("gaps", FLOATS, [c.c_void_p, c.POINTER(c.c_size_t)]),
        ("instances", c.POINTER(Instance), [c.c_void_p, c.POINTER(c.c_size_t)]),
    ]
    for name, returns, arguments in signatures:
        function = getattr(library, f"rpr_{name}")
        function.restype, function.argtypes = returns, arguments
    return library


def _array(pointer, dims):
    return np.ctypeslib.as_array(pointer, shape=dims).copy()


def _mesh(view):
    if not view.faceCount:
        return None
    return (_array(view.xyz, (view.vertexCount, 3)), _array(view.indices, (view.faceCount, 3)),
            _array(view.classes, (view.faceCount,)))


def reconstruct(library_path, vertices, faces, classes, frames, poses=None, resolution=1536, *, tsdf=False):
    library = _load_library(library_path)
    xyz = np.ascontiguousarray(vertices, dtype=np.float32)
    faces = np.ascontiguousarray(faces, dtype=np.uint32)
    labels = np.ascontiguousarray(classes, dtype=np.uint8)
    require(xyz.ndim == faces.ndim == 2 and xyz.shape[1] == faces.shape[1] == 3 and len(labels) == len(faces),
            "invalid vertex, triangle or category arrays")
    context = library.rpr_create()
    require(bool(context), "cannot allocate reconstruction context")
    try:
        if poses is None:
            poses = [frame["pose"] for frame in frames]
        require(len(poses) == len(frames), "pose count differs from selected frame count")
        for frame, world in zip(frames, poses):
            depth = np.ascontiguousarray(frame["depth"], dtype=np.float32)
            confidence = np.ascontiguousarray(np.isfinite(depth).astype(np.uint8)*2)
            rgb = frame.get("rgba")
            transform = np.ascontiguousarray((world @ AXIS).ravel(order="F"), dtype=np.float64)
            k = frame["K"]
            intrinsics = np.array((k[0,0], k[1,1], k[0,2], k[1,2]), dtype=np.float64)
            h, w = depth.shape
            ch, cw = rgb.shape[:2] if rgb is not None else (0,0)
            if rgb is not None:
                require(rgb.shape == (ch,cw,4), "invalid RGBA image")
                rgb = np.ascontiguousarray(rgb, dtype=np.uint8)
            result = library.rpr_add_frame(context, transform.ctypes.data_as(DOUBLES), intrinsics.ctypes.data_as(DOUBLES),
                                           frame["width"], frame["height"], depth.ctypes.data_as(FLOATS),
                                           confidence.ctypes.data_as(BYTES), w, h,
                                           rgb.ctypes.data_as(BYTES) if rgb is not None else None, cw, ch)
            require(result == 1, library.rpr_error(context).decode())
        input_mesh = Mesh(xyz.ctypes.data_as(FLOATS), faces.ctypes.data_as(INDICES), labels.ctypes.data_as(BYTES),
                          len(xyz), len(faces))
        run = library.rpr_texture_tsdf if tsdf else library.rpr_run
        require(run(context, input_mesh, resolution) == 1, library.rpr_error(context).decode())
        surface, structure = _mesh(library.rpr_surface(context)), _mesh(library.rpr_structure(context))
        if tsdf:
            require(np.array_equal(surface[0], xyz) and np.array_equal(surface[1], faces),
                    "TSDF geometry changed during texture baking")
        raw_metrics = library.rpr_stats(context)
        metrics = {name: getattr(raw_metrics,name) for name, _ in Metrics._fields_}
        metrics["textureStatus"] = library.rpr_texture_status(context).decode("ascii")
        size = c.c_size_t()
        gaps = library.rpr_gaps(context, c.byref(size))
        boundaries = _array(gaps,(size.value,3)).tolist() if size.value else []
        instances = library.rpr_instances(context, c.byref(size))
        candidates = [{"minimum": dict(zip("xyz", item.minimum)), "maximum": dict(zip("xyz", item.maximum)),
                       "classification": int(item.classification)} for item in instances[:size.value]] if size.value else []
        image = library.rpr_texture(context)
        rgba = _array(image.rgba, (image.height,image.width,4)) if image.width else None
        uv = _array(image.uv, (len(surface[1]),3,2)) if image.width else None
        mask = _array(image.mask, (len(surface[1]),)) if image.width else None
        return dict(surface=surface, structure=structure, metrics=metrics,
                    openBoundaries=[dict(zip("xyz", p)) for p in boundaries], candidates=candidates,
                    rgba=rgba, uv=uv, mask=mask)
    finally:
        library.rpr_destroy(context)


def write_mesh(path, mesh):
    points, faces, classes = mesh
    data = np.empty(len(faces), dtype=FACE)
    data["n"], data["ids"], data["class"] = 3, faces, classes
    with path.open("wb") as stream:
        stream.write(("ply\nformat binary_little_endian 1.0\ncomment y_up meters\n"
                      f"element vertex {len(points)}\nproperty float x\nproperty float y\nproperty float z\n"
                      f"element face {len(faces)}\nproperty list uchar uint vertex_indices\n"
                      "property uchar classification\nend_header\n").encode("ascii"))
        stream.write(np.asarray(points,dtype="<f4").tobytes())
        stream.write(data.tobytes())


def draft_files(directory, result, project, source):
    rgba = result["rgba"]
    height, width = rgba.shape[:2] if rgba is not None else (None,None)
    metadata = dict(schemaVersion=1, projectId=project["id"], geometryRevision=project["geometryRevision"],
                    geometryPath=project.get("geometryPath"), geometrySource=source, metrics=result["metrics"],
                    candidates=result["candidates"], openBoundaries=result["openBoundaries"],
                    textureWidth=width, textureHeight=height)
    (directory/"surface.json").write_bytes(json_bytes(metadata))
    write_mesh(directory/"surface.ply", result["surface"])
    if result["structure"] is not None:
        write_mesh(directory/"structure.ply", result["structure"])
    if rgba is not None:
        require(cv2.imwrite(str(directory/"atlas.png"), cv2.cvtColor(rgba,cv2.COLOR_RGBA2BGRA)),
                "cannot write UV atlas")
        (directory/"uv.f32").write_bytes(result["uv"].astype("<f4").tobytes())
        (directory/"photo_mask.u8").write_bytes(result["mask"].tobytes())
    return metadata


def _classify(tsdf_vertices, tsdf_faces, raw):
    """Transfer existing labels to nearby observed triangles without changing geometry."""
    if raw is None:
        return np.zeros(len(tsdf_faces),dtype=np.uint8)
    raw_vertices, raw_faces = raw
    labeled = raw_faces[raw_faces["class"] > 0]
    if not len(labeled):
        return np.zeros(len(tsdf_faces),dtype=np.uint8)
    tree = cKDTree(raw_vertices[labeled["ids"]].mean(axis=1))
    distance, nearest = tree.query(tsdf_vertices[tsdf_faces].mean(axis=1), workers=2)
    return np.where(distance < .055, labeled["class"][nearest], 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("scan", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--library", type=Path)
    parser.add_argument("--max-frames", type=int, default=54)
    parser.add_argument("--voxel-mm", type=float, default=15)
    parser.add_argument("--atlas", type=int, default=2048)
    parser.add_argument("--poses", choices=("joint","prior"), default="joint")
    parser.add_argument("--surface", choices=("tsdf","survey"), default="tsdf")
    args = parser.parse_args()
    try:
        require(args.output.suffix.lower() == ".rprecon" and args.output.parent.is_dir(), "output must be a .rprecon path")
        require(2 <= args.max_frames <= 54, "native processing supports 2–54 selected RGB-D frames")
        frames, inputs = load_submap(args.scan, max_frames=args.max_frames, subpixel=args.poses=="joint", keep_color=True)
        require(inputs["coordinateSpace"] == "project", "a draft needs a registered project coordinate frame")
        with contents(args.scan) as (root, manifest, fingerprint), TemporaryDirectory(prefix="rp-recon-") as tmp:
            require(fingerprint == inputs["sourceManifestHash"], "capture changed during processing")
            project = read_json(root / "field/project.json")
            require(project["id"] == manifest["projectId"] and project["revision"] == manifest["captureRevision"],
                    "capture identity or revision mismatch")
            raw = read_mesh(root / safe_path(project["geometryPath"])) if project.get("geometryPath") else None
            poses, edges, counts = observations(frames,args.poses,subpixel=args.poses=="joint")
            refined, _ = optimize(poses,edges)
            directory = Path(tmp)
            assets = directory / "reconstruction"
            assets.mkdir()
            if args.surface == "tsdf":
                vertices, faces, report = fuse(frames,refined,args.voxel_mm/1000,allow_coarsening=False)
                write_mesh(assets/"tsdf-master.ply", (vertices, faces, _classify(vertices,faces,raw)))
                if len(faces)>450000:
                    reduced, preview = preview_geometry(vertices,faces,450000,.012)
                    report["preview"] = preview
                    require(reduced is not None, f"texture preview rejected: {preview}")
                    vertices, faces = reduced
                report.update(inputs, poseMethod=args.poses, atlasResolution=args.atlas,
                              absoluteAccuracy="UNKNOWN")
                (assets/"tsdf-report.json").write_bytes(json_bytes(report))
                classes = _classify(vertices,faces,raw)
            else:
                require(raw is not None and len(raw[1])>0,"the survey surface is missing")
                vertices, mesh_faces = raw
                faces, classes = mesh_faces["ids"], mesh_faces["class"]
                refined = poses
            library = args.library or build_native(directory)
            result = reconstruct(library,vertices,faces,classes,frames,refined,resolution=args.atlas,tsdf=args.surface=="tsdf")
            if args.atlas and any(frame.get("rgba") is not None for frame in frames):
                require(result["rgba"] is not None,
                        f"photo atlas unavailable ({result['metrics']['textureStatus']}); previous output preserved")
            meta = draft_files(assets,result,project,"offline_tsdf" if args.surface=="tsdf" else "native_rgbd")
            tools = {"reconstruction": "RoomPrecision native RGB-D v1", "uv": "xatlas f700c779",
                     "pose": f"{args.poses if args.surface=='tsdf' else 'prior'} ({counts['visual']} visual candidate edges)"}
            if args.surface=="tsdf":
                tools["tsdf"]="Open3D 0.19.0"
            header = {key: manifest[key] for key in ("schemaVersion","projectId","captureRevision","appVersion",
                                                    "device","os","unit","coordinates")}
            header.update(kind="result",createdAt=datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                          missing=[],inputManifestHash=fingerprint,state="UNKNOWN",tools=tools,
                          sources=["sensor_observed","algorithm_fitted"])
            files = {f"reconstruction/{f.name}": (f, "image/png" if f.suffix==".png" else
                     "application/json" if f.suffix==".json" else "application/octet-stream", "reconstruction_asset")
                     for f in assets.iterdir()}
            write_package(args.output,header,files)
            print(json_bytes(meta).decode())
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.CalledProcessError) as error:
        parser.exit(2,f"RoomPrecision reconstruction: {error}\n")


if __name__ == "__main__":
    main()
