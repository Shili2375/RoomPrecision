"""Shared interpretation of RoomPrecision survey and design records."""
from dataclasses import dataclass
import numpy as np

from rp_geometry import AXES
from rp_package import read_json, require, uuid_string


def number(value, low=0, high=100_000, *, signed=False):
    return type(value) in (int, float) and ((-high <= value) if signed else (low < value)) and value <= high


def vector(value, bound=10_000):
    return isinstance(value, list) and len(value) == 3 and all(number(v, high=bound, signed=True) for v in value)


def _table(root, name, maximum):
    file = root / name
    if not file.is_file():
        return {}
    items = read_json(file)
    require(isinstance(items, list) and len(items) <= maximum, f"invalid table: {name}")
    table = {}
    for item in items:
        require(isinstance(item, dict) and uuid_string(item.get("id")) and item["id"] not in table,
                f"invalid or duplicate ID in {name}")
        table[item["id"]] = item
    return table


@dataclass
class Inputs:
    objects: dict
    features: dict
    anchors: dict
    measurements: dict
    requirements: dict

    @classmethod
    def read(cls, root):
        items = cls(
            _table(root, "objects/object_registry.json", 250),
            _table(root, "objects/feature_registry.json", 1500),
            _table(root, "annotations/spatial_points.json", 4096),
            _table(root, "measurements/dimensions.json", 512),
            _table(root, "annotations/design_requests.json", 250),
        )
        validation = _table(root, "measurements/validation.json", 512)
        require(not items.measurements.keys() & validation.keys(), "measurement reused for fitting and validation")
        require(all(m.get("role") != "validation" for m in items.measurements.values())
                and all(m.get("role") == "validation" for m in validation.values()), "misfiled validation measurement")
        items.measurements.update(validation)
        for item in list(items.measurements.values()) + list(items.requirements.values()):
            require(type(item.get("required")) is bool, f"missing required flag: {item['id']}")
        for m in items.measurements.values():
            require(m.get("role") in ("observation", "calibration", "validation"), "invalid measurement role")
        return items

    def feature(self, identifier):
        f = self.features.get(identifier)
        if f is None or f.get("state") != "confirmed":
            raise LookupError(f"unconfirmed feature: {identifier}")
        require(f.get("axis") in AXES and f.get("side") in ("min", "max") and f.get("objectId") in self.objects,
                f"invalid feature binding: {identifier}")
        return f


def fastener_spec(request, inputs):
    """Yield authoritative, explicit installation-envelope inputs. A threaded part
    specification requires a separate CAD/inspection path."""
    if request.get("state") != "recorded" or request.get("operation") != "add_fastener":
        raise LookupError("design directive needs confirmation or an unsupported adapter")
    params = request.get("parameters", {})
    if params.get("geometryScope") != "installation_envelope":
        raise LookupError("thread/profile and manufacturing verification require a CAD adapter")
    anchor = inputs.anchors.get(request.get("anchorId"), {})
    if (anchor.get("state") != "bound" or anchor.get("objectId") != request.get("objectId")
            or anchor.get("objectLocalM") is None):
        raise LookupError("installation anchor needs a valid object binding")
    installation = inputs.feature(params.get("baseFeatureId"))
    if installation["objectId"] != request.get("objectId"):
        raise LookupError("installation surface belongs to another object")
    axis = params.get("axisLocal")
    if (params.get("designation") != "M4" or not number(params.get("lengthMM"))
            or not vector(axis, 1) or abs(float(np.linalg.norm(axis))-1) > 1e-5
            or not number(request.get("toleranceMM"), high=100)
            or not number(params.get("angleToleranceDeg"), high=45)
            or type(request.get("quantity")) is not int or not 1 <= request["quantity"] <= 16):
        raise LookupError("designation, length, unit axis, tolerance or quantity is missing/unsupported")
    require(params.keys() <= {"geometryScope", "baseFeatureId", "designation", "lengthMM",
                              "axisLocal", "angleToleranceDeg"}, "unsupported fastener parameter")
    base_axis = AXES[installation["axis"]]
    normal = np.eye(3)[base_axis] * (1 if installation["side"] == "max" else -1)
    require(float(np.dot(axis, normal)) > 0, "installation axis points into the mounting surface")
    offsets = request.get("offsets")
    if not isinstance(offsets, list) or len(offsets) != 2:
        raise LookupError("two reference-edge offsets are required")
    guides = []
    for offset in offsets:
        f = inputs.feature(offset.get("referenceFeatureId"))
        require(f["objectId"] == request["objectId"] and number(offset.get("valueMM")),
                "invalid fastener offset")
        guides.append((f, offset["valueMM"]))
    require(len({base_axis, *(AXES[f["axis"]] for f, _ in guides)}) == 3, "reference edges must span the surface")
    return np.asarray(axis), normal, installation, guides, params


def object_operation(request, inputs):
    if request.get("state") != "recorded" or request.get("operation") not in ("move", "remove"):
        raise LookupError("object directive needs confirmation or an unsupported adapter")
    obj = inputs.objects.get(request.get("objectId"), {})
    if obj.get("state") != "confirmed":
        raise LookupError("confirm the affected object before moving or removing it")
    if request["operation"] == "remove":
        return obj["id"], None, None
    target = request.get("parameters", {}).get("targetWorldM")
    tolerance = request.get("toleranceMM")
    if not vector(target) or not number(tolerance, high=1000):
        raise LookupError("moving an existing object requires an explicit center and tolerance")
    return obj["id"], np.asarray(target, dtype=float), tolerance
