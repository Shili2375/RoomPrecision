#!/usr/bin/env python3
"""Local RoomPrecision scan, GPT plan, model and acceptance CLI."""
import argparse
from contextlib import ExitStack
from pathlib import Path
import sys
from tempfile import TemporaryDirectory

from rp_package import contents, inspect, json_bytes, read_json, require, write_package

SUMMARY_PATHS = {
    "calibration/control_points.json", "geometry/room_structure.json",
    "measurements/dimensions.json", "measurements/validation.json",
    "annotations/spatial_points.json", "annotations/design_requests.json",
    "objects/object_registry.json", "objects/feature_registry.json", "quality/coverage.json",
    "quality/field_review.json", "AI_INSTRUCTIONS.md", "schemas/model_plan.schema.json",
}
AI_GUIDE = """# RoomPrecision model handoff
Read the package manifest and survey records. Bind your JSON plan to the exact
projectId, captureRevision and SHA-256 of the embedded manifest bytes.
Use the included JSON Schema. Fit only named calibration inputs.
Preserve independent validation measurements for the external verifier.
Record missing observations, ambiguous objects and unsupported work in unknowns.
For each suggested shape, use the recorded object ID, axes and approved inputs.
A plan describes deterministic geometry. Run it with Offline/room_project.py.
A fastener envelope covers placement and nominal diameter, with no thread or head
qualification. A model qualifies only after independent validation of its scope.
"""


def _scan(manifest):
    require(manifest["kind"] in ("scan", "summary"), "expected a scan or summary package")


def _save(root, name, data):
    path = root / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return path


def _fingerprint_report(path):
    manifest, digest = inspect(path)
    return {"manifestHash": digest, "manifest": manifest}


def summary(source, output):
    with contents(source) as (root, manifest, _):
        _scan(manifest)
        files, missing = {}, manifest["missing"][:]
        with TemporaryDirectory(prefix="roomprecision-summary-") as td:
            scratch = Path(td)
            for entry in manifest["files"]:
                name = entry["path"]
                if name not in SUMMARY_PATHS:
                    missing.append({"path": name, "reason": "omitted from private-data-minimized summary"})
                    continue
                path = root / name
                if name.endswith(".json") and name != "schemas/model_plan.schema.json":
                    def prune(value):
                        if isinstance(value, list):
                            return [prune(item) for item in value]
                        if isinstance(value, dict):
                            return {k: prune(v) for k, v in value.items()
                                    if k not in {"originalNote", "note", "evidenceRefs", "attachmentPaths", "name",
                                                 "reviewer", "frameId"}}
                        return value
                    path = _save(scratch, name, json_bytes(prune(read_json(path))))
                files[name] = (path, entry["mediaType"], entry["role"])
            if "AI_INSTRUCTIONS.md" not in files:
                missing = [e for e in missing if e["path"] != "AI_INSTRUCTIONS.md"]
                files["AI_INSTRUCTIONS.md"] = (_save(scratch, "AI_INSTRUCTIONS.md", AI_GUIDE.encode()), "text/markdown", "instructions")
            # Avoid leaking the device or exact capture timestamp through a summary.
            meta = dict(manifest, kind="summary", missing=missing, device="redacted", os="redacted",
                        createdAt=manifest["createdAt"][:10] + "T00:00:00Z")
            return write_package(output, meta, files)


def model(source, plan_path, output):
    from rp_contract import Inputs
    from rp_model import build_geometries, read_plan, write_glb
    from rp_verify import verify

    with contents(source) as (root, manifest, fingerprint), TemporaryDirectory(prefix="roomprecision-model-") as temp:
        _scan(manifest)
        inputs = Inputs.read(root)
        plan = read_plan(plan_path, manifest, fingerprint, inputs)
        baseline, designed, warnings = build_geometries(plan, inputs)
        work = Path(temp)
        raw, target = work / "as_built.glb", work / "designed.glb"
        write_glb(raw, baseline)
        write_glb(target, designed)
        report = verify(root, manifest, fingerprint, raw, target, plan["unknowns"])
        bindings = [{"id": identifier, "requirementId": req} for identifier, _, _, req in designed]
        files = {
            "model/as_built.glb": (raw, "model/gltf-binary", "as_built"),
            "model/designed.glb": (target, "model/gltf-binary", "designed"),
            "model/model_plan.json": (_save(work, "plan.json", json_bytes(plan)), "application/json", "model_plan"),
            "model/object_bindings.json": (_save(work, "objects.json", json_bytes(bindings)), "application/json", "bindings"),
            "model/feature_bindings.json": (_save(work, "features.json", json_bytes(list(inputs.features.values()))),
                                            "application/json", "feature_bindings"),
            "review/requirement_status.json": (_save(work, "requirements.json",
                                                   json_bytes([r for r in report["checks"] if r["id"] in inputs.requirements])),
                                               "application/json", "review"),
            "review/validation_report.json": (_save(work, "report.json", json_bytes(report)), "application/json", "validation"),
            "review/unknown_regions.json": (_save(work, "unknown.json", json_bytes({"plan": plan["unknowns"], "worker": warnings})),
                                            "application/json", "unknowns"),
        }
        curated = dict(manifest, kind="result", state=report["status"], inputManifestHash=fingerprint,
                       tools={"worker": "RoomPrecision Rule Geometry v1", "verifier": report["verifier"]},
                       missing=[{"path": "model/engineering.step", "reason": "v1 rule worker emits GLB"},
                                {"path": "model/editable.blend", "reason": "v1 rule worker emits GLB"}])
        write_package(output, curated, files)
        return report


def verify_model(source, model_path, designed=None):
    from rp_verify import verify

    with contents(source) as (root, manifest, fingerprint), ExitStack() as stack:
        _scan(manifest)
        unresolved = []
        if model_path.suffix.lower() == ".rpresult":
            require(designed is None, "cannot override a result package model")
            target, meta, _ = stack.enter_context(contents(model_path))
            require(meta["kind"] == "result" and meta["inputManifestHash"] == fingerprint
                    and meta["coordinates"] == manifest["coordinates"]
                    and all(meta[k] == manifest[k] for k in ("projectId", "captureRevision")),
                    "model package refers to a different input or coordinate frame")
            model_path, designed = target / "model/as_built.glb", target / "model/designed.glb"
            plan_path = target / "model/model_plan.json"
            if plan_path.is_file():
                unresolved = read_json(plan_path).get("unknowns", [])
        return verify(root, manifest, fingerprint, model_path, designed, unresolved)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    check = commands.add_parser("check", help="verify hashes and print manifest")
    check.add_argument("package", type=Path)
    extract = commands.add_parser("extract", help="verify and extract to a new directory")
    extract.add_argument("package", type=Path)
    extract.add_argument("directory", type=Path)
    summarize = commands.add_parser("summary", help="export metadata with no images, meshes or free-text notes")
    summarize.add_argument("source", type=Path)
    summarize.add_argument("output", type=Path)
    build = commands.add_parser("model", help="execute schema-validated rule geometry and independently verify")
    build.add_argument("source", type=Path)
    build.add_argument("plan", type=Path)
    build.add_argument("output", type=Path)
    verify = commands.add_parser("verify", help="recompute acceptance from actual output geometry")
    verify.add_argument("source", type=Path)
    verify.add_argument("model", type=Path)
    verify.add_argument("--designed", type=Path)
    options = parser.parse_args(argv)
    try:
        if options.command == "check":
            value = _fingerprint_report(options.package)
        elif options.command == "extract":
            _, fingerprint = inspect(options.package, options.directory)
            value = {"manifestHash": fingerprint, "directory": str(options.directory)}
        elif options.command == "summary":
            _, fingerprint = summary(options.source, options.output)
            value = {"manifestHash": fingerprint, "output": str(options.output)}
        elif options.command == "model":
            value = model(options.source, options.plan, options.output)
        else:
            value = verify_model(options.source, options.model, options.designed)
        sys.stdout.buffer.write(json_bytes(value) + b"\n")
        return {"PASS": 0, "FAIL": 2, "UNKNOWN": 3}.get(value.get("status"), 0)
    except (OSError, ValueError, KeyError, TypeError, OverflowError, RecursionError) as error:
        print(f"RoomPrecision: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
