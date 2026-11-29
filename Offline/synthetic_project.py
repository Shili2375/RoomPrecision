"""Generate the documented synthetic room, desk and M4 envelope acceptance case."""
import argparse
from pathlib import Path
import struct
from uuid import NAMESPACE_URL, uuid5

from rp_package import COORDINATES, IDENTITY, json_bytes, write_package


def ident(name):
    return str(uuid5(NAMESPACE_URL, "roomprecision.synthetic.v1/" + name))


def create(directory, incomplete=False):
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    objects = {name: ident(name) for name in ("room", "desktop", "door")}
    features = {}
    for name, obj in objects.items():
        for axis in "xyz":
            for side in ("min", "max"):
                label = f"{name}/{axis}/{side}"
                features[label] = dict(id=ident(label), objectId=obj, axis=axis, side=side, state="confirmed")
    dims, checks = [], []

    def size(name, obj, axis, value, role="calibration"):
        container = dims if role == "calibration" else checks
        refs = [features[f"{obj}/{axis}/{side}"]["id"] for side in ("min", "max")]
        item = dict(id=ident(name), kind="plane_distance", referenceFeatureIds=refs, valueMM=value,
                    required=True, source="manual_measured", role=role, state="recorded",
                    instrument={"type": "synthetic_fixture"}, toleranceMM=0.1)
        container.append(item)
        return item["id"]

    def position(name, obj, axis, side, value):
        checks.append(dict(
            id=ident(name), kind="feature_position", referenceFeatureIds=[features[f"{obj}/{axis}/{side}"]["id"]],
            valueMM=value, required=True, source="manual_measured", role="validation", state="recorded",
            instrument={"type": "synthetic_fixture"}, toleranceMM=0.1,
        ))

    constraints = {
        "room": [size("width", "room", "x", 4200), size("height", "room", "y", 2700),
                 size("depth", "room", "z", 3400)],
        "desktop": [size("desk_width", "desktop", "x", 1200), size("desk_depth", "desktop", "z", 600)],
        "door": [],
    }
    size("door_width", "door", "x", 850, "validation")
    position("desk_top", "desktop", "y", "max", 750)
    position("desk_left", "desktop", "x", "min", 600)
    position("desk_back", "desktop", "z", "max", 1100)
    checks.append(dict(id=ident("room_square"), kind="angle", referenceFeatureIds=[
        features["room/x/min"]["id"], features["room/z/min"]["id"]],
        valueDeg=90, toleranceDeg=0.1, required=True, source="manual_measured", role="validation",
        state="recorded", instrument={"type": "synthetic_fixture"}))

    anchor = dict(id=ident("point"), objectId=objects["desktop"], worldM={"x": 1.78, "y": 0.75, "z": 1.07},
                  objectLocalM={"x": 0.58, "y": 0.015, "z": 0.27}, state="bound",
                  geometryRevision=1, source="sensor_observed")
    design = dict(id=ident("screw"), operation="add_fastener", objectId=objects["desktop"],
                  anchorId=anchor["id"], quantity=1, required=True, state="recorded", toleranceMM=0.1,
                  originalNote="Synthetic M4 installation envelope at right/back offsets 20/30 mm.",
                  parameters=dict(designation="M4", geometryScope="installation_envelope",
                                  lengthMM=None if incomplete else 12, axisLocal=[0, 1, 0],
                                  angleToleranceDeg=0.25, baseFeatureId=features["desktop/y/max"]["id"]),
                  offsets=[dict(referenceFeatureId=features["desktop/x/max"]["id"], valueMM=20),
                           dict(referenceFeatureId=features["desktop/z/max"]["id"], valueMM=30)])
    payloads = {
        "objects/object_registry.json": [dict(id=id_, name=name, required=True, state="confirmed") for name, id_ in objects.items()],
        "objects/feature_registry.json": list(features.values()),
        "annotations/spatial_points.json": [anchor],
        "annotations/design_requests.json": [design],
        "measurements/dimensions.json": dims,
        "measurements/validation.json": checks,
    }
    positions = {"room": ([2.1, 1.35, 1.7], [4.2, 2.7, 3.4], 1),
                 "desktop": ([1.2, .735, .8], [1.2, .03, .6], 4),
                 "door": ([3, 1.05, .01], [.85, 2.1, .02], 7)}
    mobile_objects = []
    for subject, (center, size, category) in positions.items():
        mobile_objects.append({"confirmed": True, "required": True, "box": {
            "id": objects[subject], "name": subject, "classification": category, "measured": True,
            "provenance": "synthetic geometry fixture", "center": dict(zip("xyz", center)),
            "size": dict(zip("xyz", size)),
        }})
    geometry_path = "geometry/synthetic-preview.ply"
    graph = dict(schemaVersion=1, id=ident("project"), name="合成验收工程", createdAt="2026-01-01T00:00:00Z",
                 device="synthetic", os="synthetic", revision=1, geometryRevision=1, worldFromCapture=IDENTITY,
                 geometryPath=geometry_path, objects=mobile_objects, features=list(features.values()),
                 anchors=[dict(anchor, referenceFeatureIds=[], evidenceRefs=[], source="synthetic")],
                 marks=[dict(id=ident("mobile_mark"), name="合成 M4 锚点", anchorIds=[anchor["id"]],
                             kind="point", note="自动化几何样例", attachmentPaths=[])],
                 measurements=[dict(m, anchorIds=[], target="as_built") for m in dims+checks],
                 designs=[dict(design, evidenceRefs=[])], review={"checks": {}, "reviewer": ""})
    payloads["field/project.json"] = graph
    files = {}
    for path, value in payloads.items():
        local = directory / Path(path).name
        local.write_bytes(json_bytes(value))
        files[path] = (local, "application/json", "survey")
    preview = directory / "synthetic-preview.ply"
    write_mobile_preview(preview, positions)
    files[geometry_path] = (preview, "application/octet-stream", "synthetic_preview")
    scan, plan = directory / "synthetic.rpscan", directory / "model_plan.json"
    meta = dict(schemaVersion=1, projectId=ident("project"), kind="scan", captureRevision=1,
                createdAt="2026-01-01T00:00:00Z", appVersion="0.5.0", device="synthetic", os="synthetic",
                state="draft", sources=["synthetic"], unit=dict(geometry="m", measurement="mm", angle="deg"),
                coordinates=dict(COORDINATES, worldFromCapture=IDENTITY),
                missing=[dict(path="capture/frames.jsonl", reason="synthetic geometry fixture")])
    _, fingerprint = write_package(scan, meta, files)
    plan.write_bytes(json_bytes(dict(
        schemaVersion=1, projectId=meta["projectId"], captureRevision=1, manifestHash=fingerprint,
        objects=[
            dict(objectId=objects["room"], method="rectangular_room", centerM=[2.1, 1.35, 1.7],
                 sizeMM=[4200, 2700, 3400], constraintIds=constraints["room"]),
            dict(objectId=objects["desktop"], method="box", centerM=[1.2, 0.735, 0.8],
                 sizeMM=[1200, 30, 600], constraintIds=constraints["desktop"]),
            dict(objectId=objects["door"], method="box", centerM=[3, 1.05, 0.01],
                 sizeMM=[850, 2100, 20], constraintIds=[]),
        ],
        requirementIds=[design["id"]], unknowns=[],
    )))
    return scan, plan


def write_mobile_preview(path, positions):
    vertices, faces = [], []
    template = [(-1, -1, -1), (1, -1, -1), (1, 1, -1), (-1, 1, -1),
                (-1, -1, 1), (1, -1, 1), (1, 1, 1), (-1, 1, 1)]
    from rp_model import BOX_TRIANGLES
    for name, (center, size, category) in positions.items():
        base = len(vertices)
        vertices.extend(tuple(c+s*f/2 for c, s, f in zip(center, size, point)) for point in template)
        for i, triangle in enumerate(BOX_TRIANGLES):
            tag = 3 if name == "room" and i in (6, 7) else 2 if name == "room" and i in (4, 5) else category
            faces.append(tuple(base+v for v in triangle) + (tag,))
    with path.open("wb") as handle:
        handle.write((f"ply\nformat binary_little_endian 1.0\ncomment synthetic geometry\n"
                      f"element vertex {len(vertices)}\nproperty float x\nproperty float y\nproperty float z\n"
                      f"element face {len(faces)}\nproperty list uchar uint vertex_indices\n"
                      "property uchar classification\nend_header\n").encode("ascii"))
        for v in vertices:
            handle.write(struct.pack("<3f", *v))
        for f in faces:
            handle.write(struct.pack("<B3IB", 3, *f))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory")
    parser.add_argument("--incomplete", action="store_true")
    args = parser.parse_args()
    print(*create(args.directory, args.incomplete), sep="\n")
