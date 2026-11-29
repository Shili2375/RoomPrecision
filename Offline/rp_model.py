"""The allowlisted RoomPrecision rule-geometry worker."""
from math import cos, pi, sin
from pathlib import Path
import struct
from uuid import UUID, uuid5

import numpy as np
from jsonschema import Draft202012Validator

from rp_contract import fastener_spec, number, object_operation
from rp_package import json_bytes, read_json, require
from rp_geometry import AXES

SCHEMA = Path(__file__).resolve().parents[1] / "Schemas" / "model_plan.schema.json"
BOX_TRIANGLES = [[0, 2, 1], [0, 3, 2], [4, 5, 6], [4, 6, 7], [0, 1, 5], [0, 5, 4],
                 [3, 7, 6], [3, 6, 2], [0, 4, 7], [0, 7, 3], [1, 2, 6], [1, 6, 5]]


def read_plan(path, manifest, fingerprint, inputs):
    plan = read_json(Path(path), 2 * 1024**2)
    validator = Draft202012Validator(read_json(SCHEMA))
    error = next(validator.iter_errors(plan), None)
    require(error is None, f"invalid model plan at {list(error.absolute_path) if error else []}")
    require(all(plan[k] == manifest[k] for k in ("projectId", "captureRevision"))
            and plan["manifestHash"] == fingerprint, "plan refers to a different project revision or manifest")
    ids = [o["objectId"] for o in plan["objects"]]
    require(len(ids) == len(set(ids)) and set(ids) <= inputs.objects.keys(), "unknown or repeated plan object ID")
    require(set(plan["requirementIds"]) <= inputs.requirements.keys(), "unknown plan requirement ID")
    for o in plan["objects"]:
        for mid in o["constraintIds"]:
            m = inputs.measurements.get(mid, {})
            require(m.get("role") == "calibration" and m.get("source") == "manual_measured"
                    and m.get("state") == "recorded", f"constraint is not an approved fitting input: {mid}")
    return plan


def _box(center, size):
    template = np.array([[-1, -1, -1], [1, -1, -1], [1, 1, -1], [-1, 1, -1],
                         [-1, -1, 1], [1, -1, 1], [1, 1, 1], [-1, 1, 1]], dtype=float)
    return template * (size / 2) + center


def _axis_of_size_measurement(m, inputs, object_id):
    if m.get("kind") == "object_extent" and m.get("objectId") == object_id:
        return AXES.get(m.get("axis"))
    if m.get("kind") == "plane_distance":
        refs = m.get("referenceFeatureIds", [])
        if len(refs) == 2:
            try:
                a, b = (inputs.feature(ref) for ref in refs)
            except LookupError:
                return None
            if (a["objectId"] == b["objectId"] == object_id and a["axis"] == b["axis"]
                    and a["side"] != b["side"]):
                return AXES[a["axis"]]
    return None


def _fastener_shape(center, axis, diameter, length):
    count = 48
    unit = np.eye(3)[np.argmin(abs(axis))]
    u = np.cross(axis, unit)
    u /= np.linalg.norm(u)
    v = np.cross(axis, u)
    ring = np.asarray([(u*cos(i*2*pi/count) + v*sin(i*2*pi/count)) * diameter/2 for i in range(count)])
    top = center + axis * length
    vertices = np.vstack((center + ring, top + ring, center, top))
    triangles = []
    for i in range(count):
        j = (i+1) % count
        triangles.extend([[i, j, j+count], [i, j+count, i+count],
                          [2*count, j, i], [2*count+1, i+count, j+count]])
    return vertices, triangles


def build_geometries(plan, inputs):
    scene, by_id = [], {}
    for item in plan["objects"]:
        identifier = item["objectId"]
        center = np.array(item["centerM"], dtype=float)
        size = np.array(item["sizeMM"], dtype=float) / 1000
        constrained = set()
        for mid in item["constraintIds"]:
            m = inputs.measurements[mid]
            axis = _axis_of_size_measurement(m, inputs, identifier)
            require(axis is not None and axis not in constrained and number(m.get("valueMM")),
                    f"ambiguous or unsupported sizing constraint: {mid}")
            size[axis] = m["valueMM"] / 1000
            constrained.add(axis)
        vertices = _box(center, size)
        faces = BOX_TRIANGLES
        if item["method"] == "rectangular_room":
            faces = [face[::-1] for face in faces]
        scene.append((identifier, vertices, faces, None))
        by_id[identifier] = vertices
    warnings = []
    edits = {}
    for rid in plan["requirementIds"]:
        request = inputs.requirements[rid]
        if request.get("operation") not in ("move", "remove"):
            continue
        try:
            subject, center, _ = object_operation(request, inputs)
            if subject in edits:
                raise LookupError("multiple requested scene edits affect the same object")
            if subject not in by_id:
                raise LookupError("design object is absent from the as-built model")
            edits[subject] = center
        except LookupError as error:
            warnings.append({"id": rid, "reason": str(error)})
    designed = []
    target_objects = {}
    for identifier, vertices, faces, requirement in scene:
        if identifier in edits:
            target = edits[identifier]
            if target is None:
                continue
            center = (vertices.min(axis=0)+vertices.max(axis=0))/2
            vertices = vertices + target - center
        target_objects[identifier] = vertices
        designed.append((identifier, vertices, faces, requirement))
    for rid in plan["requirementIds"]:
        request = inputs.requirements[rid]
        if request.get("operation") in ("move", "remove"):
            continue
        try:
            axis, _, installation, guides, params = fastener_spec(request, inputs)
            if request["quantity"] != 1:
                raise LookupError("each fastener needs its own distinct reference offsets")
            parent = target_objects.get(request["objectId"])
            if parent is None:
                raise LookupError("mounting object is absent")
            low, high = parent.min(axis=0), parent.max(axis=0)
            position = np.zeros(3)
            i = AXES[installation["axis"]]
            position[i] = high[i] if installation["side"] == "max" else low[i]
            for feature, offset in guides:
                j = AXES[feature["axis"]]
                position[j] = (high[j] - offset / 1000 if feature["side"] == "max" else low[j] + offset / 1000)
                require(low[j] < position[j] < high[j], "fastener offset is outside the mounting surface")
            vertices, faces = _fastener_shape(position, axis, 0.004, params["lengthMM"]/1000)
            designed.append((str(uuid5(UUID(rid), "fastener-0")), vertices, faces, rid))
        except LookupError as error:
            warnings.append({"id": rid, "reason": str(error)})
    require(bool(designed), "designed scene is empty")
    return scene, designed, warnings


def write_glb(path, scene):
    binary = bytearray()
    accessors, views, meshes, nodes = [], [], [], []
    for identifier, vertices, faces, requirement in scene:
        for array, component, kind, target in ((vertices, 5126, "VEC3", 34962), (faces, 5125, "SCALAR", 34963)):
            data = np.asarray(array, dtype="<f4" if component == 5126 else "<u4").tobytes()
            views.append(dict(buffer=0, byteOffset=len(binary), byteLength=len(data), target=target))
            binary.extend(data)
            a = dict(bufferView=len(views)-1, componentType=component, count=len(data)//(12 if kind == "VEC3" else 4),
                     type=kind)
            if kind == "VEC3":
                a.update(min=np.asarray(array, dtype="<f4").min(axis=0).tolist(),
                         max=np.asarray(array, dtype="<f4").max(axis=0).tolist())
            accessors.append(a)
        meshes.append({"primitives": [{"attributes": {"POSITION": len(accessors)-2}, "indices": len(accessors)-1}]})
        extras = {"id": identifier}
        if requirement:
            extras["requirementId"] = requirement
        nodes.append(dict(mesh=len(meshes)-1, name=identifier, extras=extras))
    tree = {"asset": {"version": "2.0", "generator": "RoomPrecision Rule Geometry v1"}, "scene": 0,
            "scenes": [{"nodes": list(range(len(nodes)))}], "nodes": nodes, "meshes": meshes, "accessors": accessors,
            "bufferViews": views, "buffers": [{"byteLength": len(binary)}]}
    encoded = json_bytes(tree)
    encoded += b" " * (-len(encoded) % 4)
    with Path(path).open("wb") as output:
        output.write(struct.pack("<4sIII4s", b"glTF", 2, 28+len(encoded)+len(binary), len(encoded), b"JSON"))
        output.write(encoded)
        output.write(struct.pack("<I4s", len(binary), b"BIN\0"))
        output.write(binary)
