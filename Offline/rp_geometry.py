"""Read actual glTF 2.0 triangle geometry for independent spatial checks."""
from collections import Counter
from dataclasses import dataclass
from pathlib import Path
import struct

import numpy as np

from rp_package import load_json, require, uuid_string

MAX_GLB = 128 * 1024**2
AXES = {"x": 0, "y": 1, "z": 2}


class UnsupportedGeometry(ValueError):
    pass


@dataclass
class Geometry:
    id: str
    vertices: np.ndarray
    triangles: np.ndarray
    requirement_id: str | None

    def plane(self, axis, side):
        """Validate a bounded surface before using an extreme as a reference plane."""
        i = AXES[axis]
        at = (np.max if side == "max" else np.min)(self.vertices[:, i])
        face = self.vertices[self.triangles]
        on_plane = face[np.all(np.abs(face[:, :, i] - at) <= 1e-6, axis=1)]
        area2 = np.linalg.norm(np.cross(on_plane[:, 1] - on_plane[:, 0],
                                        on_plane[:, 2] - on_plane[:, 0]), axis=1)
        if not np.any(area2 > 1e-10):
            raise UnsupportedGeometry(f"{self.id}: {axis}/{side} has no planar triangle support")
        return float(at)

    @property
    def center(self):
        return (self.vertices.min(axis=0) + self.vertices.max(axis=0)) / 2


def _index(value, values, label):
    require(type(value) is int and 0 <= value < len(values), f"invalid {label} index")
    return values[value]


def _vector(value, count, label):
    require(isinstance(value, list) and len(value) == count
            and all(type(x) in (int, float) and abs(x) < 1e6 for x in value), f"invalid {label}")
    return np.asarray(value, dtype=float)


def _transform(node):
    if "matrix" in node:
        require(not ({"translation", "rotation", "scale"} & node.keys()), "mixed matrix and TRS")
        result = _vector(node["matrix"], 16, "node matrix").reshape((4, 4), order="F")
    else:
        result = np.eye(4)
        result[:3, 3] = _vector(node.get("translation", [0, 0, 0]), 3, "translation")
        scales = _vector(node.get("scale", [1, 1, 1]), 3, "scale")
        x, y, z, w = q = _vector(node.get("rotation", [0, 0, 0, 1]), 4, "quaternion")
        require(abs(q @ q - 1) < 1e-5, "non-unit quaternion")
        result[:3, :3] = np.array([
            [1-2*(y*y+z*z), 2*(x*y-w*z), 2*(x*z+w*y)],
            [2*(x*y+w*z), 1-2*(x*x+z*z), 2*(y*z-w*x)],
            [2*(x*z-w*y), 2*(y*z+w*x), 1-2*(x*x+y*y)],
        ]) * scales
    require(np.allclose(result[3], [0, 0, 0, 1], rtol=0, atol=1e-8), "non-affine node")
    require(np.linalg.det(result[:3, :3]) > 1e-15, "reflected or singular geometry")
    return result


def read_scene(path):
    path = Path(path)
    if path.suffix.lower() != ".glb":
        raise UnsupportedGeometry("only the RoomPrecision GLB triangle profile is supported")
    with path.open("rb") as handle:
        data = handle.read(MAX_GLB + 1)
    require(28 <= len(data) <= MAX_GLB, "invalid GLB size")
    magic, version, length = struct.unpack_from("<4sII", data)
    require(magic == b"glTF" and version == 2 and length == len(data), "invalid GLB header")
    json_length, kind = struct.unpack_from("<I4s", data, 12)
    at = 20 + json_length
    require(kind == b"JSON" and json_length % 4 == 0 and at + 8 <= length, "invalid GLB JSON chunk")
    root = load_json(data[20:at])
    bin_length, kind = struct.unpack_from("<I4s", data, at)
    require(kind == b"BIN\0" and bin_length % 4 == 0 and at+8+bin_length == length, "invalid GLB BIN chunk")
    binary = memoryview(data)[at+8:]
    require(root["asset"]["version"] == "2.0", "GLB asset is not 2.0")
    if root.get("extensionsRequired") or root.get("animations") or root.get("skins"):
        raise UnsupportedGeometry("GLB extensions, animation and skinning require a separate verifier")
    buffers = root["buffers"]
    require(len(buffers) == 1 and "uri" not in buffers[0], "GLB must have one embedded buffer")
    byte_length = buffers[0]["byteLength"]
    require(type(byte_length) is int and 0 <= bin_length - byte_length <= 3, "invalid buffer length")
    nodes = root["nodes"]
    require(0 < len(nodes) <= 4096, "invalid node count")
    scene = _index(root.get("scene", 0), root["scenes"], "scene")
    accessors, views, meshes = (root[k] for k in ("accessors", "bufferViews", "meshes"))
    require(all(len(a) <= 32768 for a in (accessors, views, meshes)), "GLB table too large")
    objects, visited = {}, set()
    budget = 4_000_000

    def accessor(number, points):
        a = _index(number, accessors, "accessor")
        if "sparse" in a or a.get("normalized"):
            raise UnsupportedGeometry("sparse/normalized accessors are outside the GLB profile")
        v = _index(a["bufferView"], views, "bufferView")
        require(v["buffer"] == 0 and not v.get("extensions"), "invalid bufferView")
        component = a["componentType"]
        if points:
            require(a["type"] == "VEC3" and component == 5126, "POSITION must be float VEC3")
            count_per_point, dtype = 3, np.dtype("<f4")
        else:
            require(a["type"] == "SCALAR" and component in (5121, 5123, 5125), "invalid index accessor")
            count_per_point, dtype = 1, np.dtype({5121: "u1", 5123: "<u2", 5125: "<u4"}[component])
        size = dtype.itemsize * count_per_point
        start, count, length = v.get("byteOffset", 0), a["count"], v["byteLength"]
        inner, stride = a.get("byteOffset", 0), v.get("byteStride", size)
        require(all(type(x) is int for x in (start, count, length, inner, stride))
                and 0 < count <= 6_000_000 and 0 <= start <= start+length <= byte_length
                and 0 <= inner and size <= stride <= 252 and stride % dtype.itemsize == 0
                and (start+inner) % dtype.itemsize == 0
                and inner + (count-1)*stride + size <= length, "GLB accessor outside buffer")
        return np.ndarray((count, count_per_point), dtype=dtype, buffer=binary,
                          offset=start+inner, strides=(stride, dtype.itemsize))

    def visit(number, parent, depth):
        nonlocal budget
        node = _index(number, nodes, "node")
        require(number not in visited and depth < 64, "GLB cycle, shared node or excessive nesting")
        visited.add(number)
        world = parent @ _transform(node)
        require(np.isfinite(world).all(), "transformation overflow")
        if "mesh" in node:
            mesh = _index(node["mesh"], meshes, "mesh")
            extras = node.get("extras", {})
            identifier, requirement = extras.get("id"), extras.get("requirementId")
            require(uuid_string(identifier) and identifier not in objects, "missing/duplicate object ID")
            require(requirement is None or uuid_string(requirement), "invalid requirement binding")
            primitives = mesh["primitives"]
            require(0 < len(primitives) <= 64, "invalid primitive count")
            vertices, faces, offset = [], [], 0
            for primitive in primitives:
                if primitive.get("mode", 4) != 4 or primitive.get("targets") or primitive.get("extensions"):
                    raise UnsupportedGeometry("only uncompressed, static triangles are supported")
                points = accessor(primitive["attributes"]["POSITION"], True)
                if "indices" in primitive:
                    indices = accessor(primitive["indices"], False).ravel()
                else:
                    indices = np.arange(len(points), dtype=np.int64)
                require(len(indices) % 3 == 0 and int(indices.max()) < len(points), "invalid triangle indices")
                budget -= len(points) + len(indices)
                require(budget >= 0, "expanded scene exceeds geometry budget")
                # Only drawn vertices may establish dimensions. Repeated or collinear
                # vertices fail instead of padding an object's bounds.
                used, renumber = np.unique(indices, return_inverse=True)
                positions = points[used].astype(float) @ world[:3, :3].T + world[:3, 3]
                require(np.isfinite(positions).all() and (np.abs(positions) < 10_000).all(),
                        "invalid world position")
                triangles = renumber.reshape((-1, 3))
                t = positions[triangles]
                require((np.linalg.norm(np.cross(t[:, 1]-t[:, 0], t[:, 2]-t[:, 0]), axis=1) > 1e-14).all(),
                        "degenerate triangles")
                vertices.append(positions)
                faces.append(triangles + offset)
                offset += len(positions)
            objects[identifier] = Geometry(identifier, np.concatenate(vertices), np.concatenate(faces), requirement)
        for child in node.get("children", []):
            visit(child, world, depth+1)

    for number in scene["nodes"]:
        visit(number, np.eye(4), 0)
    require(bool(objects), "empty active GLB geometry")
    return objects


def read_fastener_envelope(geometry, guide_normal, guide_plane, guide_axis):
    """Reconstruct an envelope axis from two fan caps and check its actual surface."""
    faces, ps = geometry.triangles, geometry.vertices
    if not 34 <= len(ps) <= 258:
        raise UnsupportedGeometry("fastener requires two meshed circular caps")
    incidence = np.bincount(faces.ravel(), minlength=len(ps))
    fans = np.where(incidence >= 16)[0]
    require(len(fans) == 2, "missing fastener caps")
    c0, c1 = map(int, fans)
    if abs(ps[c1, guide_axis]-guide_plane) < abs(ps[c0, guide_axis]-guide_plane):
        c0, c1 = c1, c0
    direction = ps[c1] - ps[c0]
    length = np.linalg.norm(direction)
    require(length > 1e-6, "collapsed fastener")
    axis = direction / length
    require(float(axis @ guide_normal) > 0, "fastener is on the opposite side of the installation plane")
    rings, radii = [], []
    for center in (c0, c1):
        ring = set(faces[np.any(faces == center, axis=1)].ravel()) - {center}
        require(len(ring) >= 16 and len(ring) == incidence[center], "disconnected cap fan")
        delta = ps[sorted(ring)] - ps[center]
        axial = delta @ axis
        radius = np.linalg.norm(delta - axial[:, None]*axis, axis=1)
        require(np.max(np.abs(axial)) < 2e-6 and np.ptp(radius) < 2e-6 and np.min(radius) > 1e-6,
                "fastener caps are non-planar or non-circular")
        # Verify circular coverage so a partial arc cannot masquerade as a diameter.
        u = delta[0] / radius[0]
        angles = np.sort(np.arctan2(delta @ np.cross(axis, u), delta @ u))
        gaps = np.diff(np.r_[angles, angles[0] + 2*np.pi])
        require(max(gaps) <= np.pi/4, "incomplete fastener circumference")
        rings.append(ring)
        radii.extend(radius)
    require(not (rings[0] & rings[1]) and len(rings[0] | rings[1]) + 2 == len(ps)
            and np.ptp(radii) < 2e-6, "invalid cylindrical body")
    edges = Counter(tuple(sorted((int(face[i]), int(face[(i+1) % 3]))))
                    for face in faces for i in range(3))
    require(all(n == 2 for n in edges.values()), "fastener surface is not closed")
    return ps[c0], axis, float(length * 1000), float(np.mean(radii) * 2000)
