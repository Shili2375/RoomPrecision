import hashlib
import struct
import tempfile
import unittest
from pathlib import Path

from room_project import model, summary, verify_model
from rp_contract import Inputs
from rp_geometry import read_scene
from rp_model import build_geometries, read_plan, write_glb
from rp_package import MAGIC, contents, inspect, json_bytes, load_json, read_json, write_package
from synthetic_project import create, ident


class ProjectTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.scan, self.plan = create(self.root)
        self.result = self.root / "model.rpresult"

    def test_synthetic_round_trip_and_independent_check(self):
        report = model(self.scan, self.plan, self.result)
        self.assertEqual(report["status"], "PASS", report)
        self.assertEqual(sum(i["required"] for i in report["checks"]), 11)
        self.assertEqual(verify_model(self.scan, self.result), report)
        with contents(self.result) as (root, m, _):
            baseline = read_scene(root / "model/as_built.glb")
            designed = read_scene(root / "model/designed.glb")
            self.assertEqual(m["state"], "PASS")
            self.assertEqual(len(designed)-len(baseline), 1)
            for key, digest in report["modelHashes"].items():
                self.assertEqual(hashlib.sha256((root / f"model/{key}.glb").read_bytes()).hexdigest(), digest)
        repeated = self.root / "repeat.rpresult"
        model(self.scan, self.plan, repeated)
        self.assertEqual(self.result.read_bytes(), repeated.read_bytes())

    def test_missing_fastener_length_is_unknown(self):
        scan, plan = create(self.root / "incomplete", incomplete=True)
        report = model(scan, plan, self.result)
        self.assertEqual(report["status"], "UNKNOWN")
        self.assertTrue(any(row["id"] == ident("screw") and row["status"] == "UNKNOWN" for row in report["checks"]))

    def test_wrong_door_width_and_table_position_and_missing_screw(self):
        plan = read_json(self.plan)
        door, table = (next(o for o in plan["objects"] if o["objectId"] == ident(name))
                       for name in ("door", "desktop"))
        door["sizeMM"][0] += 5
        table["centerM"][0] += 0.01
        plan["requirementIds"] = []
        self.plan.write_bytes(json_bytes(plan))
        report = model(self.scan, self.plan, self.result)
        self.assertEqual(report["status"], "FAIL")
        failed = {row["id"] for row in report["checks"] if row["status"] == "FAIL"}
        self.assertTrue({ident("door_width"), ident("desk_left"), ident("screw")} <= failed)

    def test_geometry_tamper_shifted_fastener(self):
        with contents(self.scan) as (root, m, digest):
            inputs = Inputs.read(root)
            plan = read_plan(self.plan, m, digest, inputs)
            baseline, target, _ = build_geometries(plan, inputs)
            target[-1][1][:, 2] += 0.002
            a, b = self.root / "a.glb", self.root / "b.glb"
            write_glb(a, baseline)
            write_glb(b, target)
        report = verify_model(self.scan, a, b)
        self.assertEqual(report["status"], "FAIL")
        screw = next(row for row in report["checks"] if row["id"] == ident("screw"))
        self.assertAlmostEqual(screw["checks"][ident("desktop/z/max")]["actual"], 28, places=3)

    def test_geometry_axis_swap_and_duplicate_id_fail(self):
        with contents(self.scan) as (root, m, digest):
            inputs = Inputs.read(root)
            plan = read_plan(self.plan, m, digest, inputs)
            baseline, _, _ = build_geometries(plan, inputs)
            a = self.root / "a.glb"
            for _, vertices, _, _ in baseline:
                vertices[:, [0, 2]] = vertices[:, [2, 0]]
            write_glb(a, baseline)
            self.assertEqual(verify_model(self.scan, a)["status"], "FAIL")
            write_glb(a, baseline + [baseline[0]])
            with self.assertRaisesRegex(ValueError, "duplicate"):
                read_scene(a)

    def test_plan_never_accepts_code_or_held_out_measurement(self):
        plan = read_json(self.plan)
        plan["shell"] = "arbitrary"
        self.plan.write_bytes(json_bytes(plan))
        with self.assertRaisesRegex(ValueError, "invalid model plan"):
            model(self.scan, self.plan, self.result)
        del plan["shell"]
        plan["objects"][0]["constraintIds"].append(ident("door_width"))
        self.plan.write_bytes(json_bytes(plan))
        with self.assertRaisesRegex(ValueError, "approved fitting"):
            model(self.scan, self.plan, self.result)

    def test_strict_json_and_container_corruption(self):
        with self.assertRaises(ValueError):
            load_json(b'{"a":1,"a":2}')
        with self.assertRaises(ValueError):
            load_json(b'{"a":1e3000}')
        corrupted = self.root / "corrupt.rpscan"
        raw = self.scan.read_bytes()
        corrupted.write_bytes(raw[:-1] + bytes([raw[-1] ^ 1]))
        target = self.root / "output"
        with self.assertRaisesRegex(ValueError, "SHA-256"):
            inspect(corrupted, target)
        self.assertFalse(target.exists())
        corrupted.write_bytes(raw + b"\x00")
        with self.assertRaisesRegex(ValueError, "trailing"):
            inspect(corrupted)

    def test_paths_and_limits_checked_before_writing_files(self):
        manifest, _ = inspect(self.scan)
        malicious = self.root / "malicious.rpscan"
        for spelling in ("../escape", "x\\y", "x/CoN.txt", "x/item.", "x//y"):
            manifest["files"][0]["path"] = spelling
            encoded = json_bytes(manifest)
            malicious.write_bytes(MAGIC + struct.pack("<Q", len(encoded)) + encoded)
            with self.assertRaisesRegex(ValueError, "unsafe"):
                inspect(malicious, self.root / "target")
        manifest["files"][0]["path"] = manifest["files"][1]["path"].upper()
        encoded = json_bytes(manifest)
        malicious.write_bytes(MAGIC + struct.pack("<Q", len(encoded)) + encoded)
        with self.assertRaisesRegex(ValueError, "conflicting"):
            inspect(malicious)
        malicious.write_bytes(MAGIC + struct.pack("<Q", 10**12))
        with self.assertRaisesRegex(ValueError, "manifest size"):
            inspect(malicious)

    def test_summary_has_own_fingerprint_and_removes_notes(self):
        redacted = self.root / "summary.rpscan"
        _, digest = summary(self.scan, redacted)
        with contents(redacted) as (root, meta, fingerprint):
            self.assertEqual(meta["kind"], "summary")
            self.assertEqual(fingerprint, digest)
            self.assertNotIn("originalNote", read_json(root / "annotations/design_requests.json")[0])
        with self.assertRaisesRegex(ValueError, "different project"):
            model(redacted, self.plan, self.result)
        plan = read_json(self.plan)
        plan["manifestHash"] = digest
        self.plan.write_bytes(json_bytes(plan))
        self.assertEqual(model(redacted, self.plan, self.result)["status"], "PASS")

    def test_move_and_remove_observed_objects(self):
        with contents(self.scan) as (root, manifest, _):
            design_path = "annotations/design_requests.json"
            original = read_json(root / design_path)
            before = read_json(self.plan)
            for operation in ("move", "remove"):
                identifier = ident(operation+"_door")
                request = dict(id=identifier, objectId=ident("door"), operation=operation, required=True,
                               state="recorded", toleranceMM=0.1,
                               parameters={"targetWorldM": [2.5, 1.05, 0.1]} if operation == "move" else {})
                (root / design_path).write_bytes(json_bytes(original+[request]))
                entries = {e["path"]: (root/e["path"], e["mediaType"], e["role"]) for e in manifest["files"]}
                scan = self.root / f"{operation}.rpscan"
                _, fingerprint = write_package(scan, manifest, entries)
                plan = dict(before, manifestHash=fingerprint, requirementIds=before["requirementIds"]+[identifier])
                self.plan.write_bytes(json_bytes(plan))
                report = model(scan, self.plan, self.result)
                self.assertEqual(report["status"], "PASS", report)
                with contents(self.result) as (out, _, _):
                    preview = read_scene(out / "model/designed.glb")
                    if operation == "remove":
                        self.assertNotIn(ident("door"), preview)
                    else:
                        self.assertAlmostEqual(preview[ident("door")].center[0], 2.5)


if __name__ == "__main__":
    unittest.main()
