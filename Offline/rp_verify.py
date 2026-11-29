"""Independent geometry acceptance. The model plan supplies no expected values."""
from math import acos, degrees
from pathlib import Path

import numpy as np

from rp_contract import Inputs, fastener_spec, number, object_operation
from rp_geometry import AXES, UnsupportedGeometry, read_fastener_envelope, read_scene
from rp_package import file_hash, require


def _row(identifier, required, status, reason="", **details):
    return dict(id=identifier, required=required, status=status, reason=reason, **details)


def _numeric(expected, actual, tolerance):
    delta = float(actual - expected)
    return abs(delta) <= tolerance + 1e-7, dict(expected=expected, actual=float(actual),
                                              delta=delta, tolerance=tolerance)


def _plane(feature, geometry):
    identifier = feature["objectId"]
    if identifier not in geometry:
        raise ValueError(f"bound object missing in GLB: {identifier}")
    return geometry[identifier].plane(feature["axis"], feature["side"])


def _measurement(m, inputs, geometry):
    if m.get("state") != "recorded" or m.get("source") != "manual_measured":
        raise LookupError("an accepted independent reference and documented tolerance are required")
    if not isinstance(m.get("instrument"), dict) or not m["instrument"].get("type"):
        raise LookupError("measurement instrument is missing")
    uncertainty = m.get("uncertaintyMM")
    if uncertainty is not None:
        require(number(uncertainty), "invalid instrument uncertainty")
    kind = m.get("kind")
    references = m.get("referenceFeatureIds", [])
    expected, tolerance, unit = m.get("valueMM"), m.get("toleranceMM"), "mm"
    if kind == "object_extent":
        obj = geometry.get(m.get("objectId"))
        require(obj is not None and m.get("axis") in AXES, "missing object or invalid measurement axis")
        actual = (obj.plane(m["axis"], "max") - obj.plane(m["axis"], "min")) * 1000
    elif kind in ("plane_distance", "feature_position", "angle"):
        minimum = 1 if kind == "feature_position" else 2
        if len(references) != minimum or len(set(references)) != minimum:
            raise LookupError("confirmed geometric reference features are missing")
        features = [inputs.feature(r) for r in references]
        positions = [_plane(f, geometry) for f in features]
        if kind == "plane_distance":
            if features[0]["axis"] != features[1]["axis"]:
                raise LookupError("the matched planes are not parallel")
            actual = abs(positions[0]-positions[1]) * 1000
        elif kind == "feature_position":
            actual = positions[0] * 1000
        else:
            expected, tolerance, unit = m.get("valueDeg"), m.get("toleranceDeg"), "deg"
            normals = [np.eye(3)[AXES[f["axis"]]]*(1 if f["side"] == "max" else -1) for f in features]
            actual = degrees(acos(float(np.dot(*normals))))
    else:
        raise LookupError("the measurement needs an independent geometric binding supported by the verifier")
    if tolerance is None or expected is None:
        raise LookupError("authoritative value or tolerance is missing")
    require(number(expected, high=180 if unit == "deg" else 100_000_000,
                   signed=kind in ("feature_position", "angle")) and
            (unit != "deg" or 0 <= expected <= 180)
            and number(tolerance, high=180 if unit == "deg" else 1000), "invalid value or tolerance")
    if unit == "mm" and uncertainty is not None and uncertainty > tolerance:
        raise LookupError("reference uncertainty exceeds requested tolerance")
    ok, evidence = _numeric(expected, actual, tolerance)
    return ok, {"measurement": kind, "unit": unit, "role": m["role"],
                "referenceUncertaintyMM": uncertainty, **evidence}


def _check_requirement(request, inputs, baseline, designed):
    if request.get("operation") in ("move", "remove"):
        subject, expected, tolerance = object_operation(request, inputs)
        if baseline is None:
            raise LookupError("as-built geometry is unavailable")
        previous, current = baseline.get(subject), designed.get(subject)
        require(previous is not None, "object missing from as-built geometry")
        if expected is None:
            return current is None, {"scope": "remove", "objectId": subject}
        require(current is not None, "moved object is missing from designed geometry")
        require(np.array_equal(previous.triangles, current.triangles) and
                previous.vertices.shape == current.vertices.shape and
                np.allclose(previous.vertices-previous.center, current.vertices-current.center, atol=1e-5, rtol=0),
                "the move changed the object's geometry")
        offset = float(np.linalg.norm(current.center-expected))*1000
        ok, evidence = _numeric(0, offset, tolerance)
        return ok, {"scope": "move", "objectId": subject, "unit": "mm", "worldM": current.center.tolist(), **evidence}
    axis_expected, normal, base, offsets, params = fastener_spec(request, inputs)
    matches = [g for g in designed.values() if g.requirement_id == request["id"]]
    require(len(matches) == request["quantity"],
            f"fastener count {len(matches)} differs from {request['quantity']}")
    if request["quantity"] != 1:
        raise LookupError("multiple fasteners need separate offset evidence")
    at = _plane(base, designed)
    tolerance = request["toleranceMM"]
    axis_index = AXES[base["axis"]]
    point, axis, length, diameter = read_fastener_envelope(matches[0], normal, at, axis_index)
    dot = float(np.clip(axis @ axis_expected, -1, 1))
    evidence = {}

    def record(name, expected, actual, limit):
        ok, measurement = _numeric(expected, actual, limit)
        evidence[name] = {**measurement, "pass": ok}

    record("designationDiameterMM", 4, diameter, tolerance)
    record("lengthMM", params["lengthMM"], length, tolerance)
    record("angleDeg", 0, degrees(acos(dot)), params["angleToleranceDeg"])
    record("basePlaneMM", 0, (point[axis_index]-at) * 1000, tolerance)
    for f, expected in offsets:
        delta = _plane(f, designed) - point[AXES[f["axis"]]]
        record(f["id"], expected, delta * (1000 if f["side"] == "max" else -1000), tolerance)
    evidence["quantity"] = {"expected": request["quantity"], "actual": len(matches), "pass": True}
    return all(e["pass"] for e in evidence.values()), {
        "scope": "installation_envelope", "objectId": matches[0].id,
        "worldM": point.tolist(), "checks": evidence,
    }


def _read(path, rows, identifier):
    try:
        return read_scene(path)
    except UnsupportedGeometry as error:
        rows.append(_row(identifier, True, "UNKNOWN", str(error)))
    except (ValueError, OSError, TypeError, KeyError, IndexError, OverflowError) as error:
        rows.append(_row(identifier, True, "FAIL", str(error)))
    return None


def _items(records, callback, rows):
    for identifier, record in records.items():
        required = record["required"]
        try:
            ok, evidence = callback(record)
            rows.append(_row(identifier, required, "PASS" if ok else "FAIL", **evidence))
        except (UnsupportedGeometry, LookupError) as error:
            rows.append(_row(identifier, required, "UNKNOWN", str(error)))
        except (ValueError, TypeError, KeyError) as error:
            rows.append(_row(identifier, required, "FAIL", str(error)))


def verify(root, manifest, fingerprint, as_built, designed=None, unresolved=()):
    inputs = Inputs.read(root)
    rows = []
    if manifest.get("conversionEvidence", {}).get("status") == "UNKNOWN":
        rows.append(_row("source_conversion", True, "UNKNOWN", "third-party unit and pose evidence remains unverified"))
    baseline = _read(as_built, rows, "as_built_glb")
    target = _read(designed, rows, "designed_glb") if designed else None
    if baseline is not None:
        if any(g.requirement_id is not None for g in baseline.values()):
            rows.append(_row("as_built_design_separation", True, "FAIL", "design geometry in observed model"))
        for identifier in sorted(inputs.objects.keys() - baseline.keys()):
            obj = inputs.objects[identifier]
            rows.append(_row(identifier, bool(obj.get("required")), "FAIL", "registered object missing in model"))
        for identifier in sorted(inputs.objects.keys() & baseline.keys()):
            obj = inputs.objects[identifier]
            if obj.get("required") is True and obj.get("state") != "confirmed":
                rows.append(_row(identifier, True, "UNKNOWN", "required object and reference geometry need confirmation"))
    if baseline is not None and target is not None:
        editable = set()
        for request in inputs.requirements.values():
            if request["operation"] not in ("move", "remove"):
                continue
            try:
                subject, _, _ = object_operation(request, inputs)
                if subject in editable:
                    rows.append(_row(request["id"], True, "FAIL", "conflicting move/removal directives for one object"))
                editable.add(subject)
            except LookupError:
                continue
        # Detect unapproved model changes even where no dimension was recorded.
        for identifier, g in baseline.items():
            if identifier in editable:
                continue
            h = target.get(identifier)
            if h is None or not np.array_equal(g.vertices, h.vertices) or not np.array_equal(g.triangles, h.triangles):
                rows.append(_row(identifier, True, "FAIL", "undeclared change between as-built and designed models"))
        for identifier in sorted(target.keys() - baseline.keys()):
            requirement = target[identifier].requirement_id
            if requirement not in inputs.requirements:
                rows.append(_row(identifier, True, "FAIL", "unbound added geometry"))
        for identifier in baseline.keys() & target.keys():
            if target[identifier].requirement_id is not None:
                rows.append(_row(identifier, True, "FAIL", "as-built object received a design object binding"))

    def measure(record):
        target_name = record.get("target", "as_built")
        require(target_name in ("as_built", "designed"), "invalid measurement target")
        scene = baseline if target_name == "as_built" else target
        if scene is None:
            raise LookupError("target geometry is unavailable")
        return _measurement(record, inputs, scene)

    def requirement(record):
        if target is None:
            raise LookupError("designed geometry is unavailable")
        return _check_requirement(record, inputs, baseline, target)

    _items(inputs.measurements, measure, rows)
    _items(inputs.requirements, requirement, rows)
    for i, item in enumerate(unresolved):
        rows.append(_row(f"plan_unknown_{i+1}", item["required"], "UNKNOWN", item["description"]))
    if not any(r["required"] for r in (*inputs.measurements.values(), *inputs.requirements.values())):
        rows.append(_row("acceptance_scope", True, "UNKNOWN", "no mandatory survey or design requirements"))
    required_states = {r["status"] for r in rows if r["required"]}
    status = "FAIL" if "FAIL" in required_states else "UNKNOWN" if "UNKNOWN" in required_states else "PASS"

    def digest(path):
        return file_hash(path) if path and Path(path).is_file() else None

    return dict(schemaVersion=1, projectId=manifest["projectId"], captureRevision=manifest["captureRevision"],
                inputManifestHash=fingerprint, modelHashes={"as_built": digest(as_built), "designed": digest(designed)},
                verifier="RoomPrecision-GLB-v1", status=status, checks=rows)
