"""Streaming reader and writer for the RoomPrecision v1 project container."""
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import stat
import struct
import tempfile
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path
from uuid import UUID

MAGIC = b"RPSCAN1\n"
BLOCK = 1024 * 1024
MAX_MANIFEST = 8 * BLOCK
MAX_FILE = 8 * 1024**3
MAX_TOTAL = 32 * 1024**3
MAX_ENTRIES = 50_000
IDENTITY = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
PART = re.compile(r"[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}", re.ASCII)
RESERVED = {"con", "prn", "aux", "nul"} | {f"{p}{i}" for p in ("com", "lpt") for i in range(10)}
DIGEST = re.compile(r"[a-f0-9]{64}", re.ASCII)
SOURCES = {"manual_measured", "sensor_observed", "algorithm_fitted", "ai_estimated", "user_design", "synthetic"}
COORDINATES = {
    "up": "Y", "handedness": "right", "matrixOrder": "column-major",
    "cameraConvention": "ARKit +Y up, -Z forward; image origin top-left",
    "roomAxes": "X/Z horizontal; Y vertical",
}
EXTERNAL_KEYS = {"sourceProvider", "sourceVersion", "sourceExportFormat", "sourceArchiveHash",
                 "importerVersion", "conversionEvidence", "transformSource"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def _no_duplicates(pairs):
    obj = {}
    for key, value in pairs:
        require(key not in obj, f"duplicate JSON key: {key}")
        obj[key] = value
    return obj


def _nonfinite(name):
    raise ValueError(f"non-finite JSON number: {name}")


def load_json(raw):
    def finite(text):
        from math import isfinite
        value = float(text)
        require(isfinite(value), f"non-finite JSON number: {text}")
        return value
    return json.loads(raw.decode("utf-8"), object_pairs_hook=_no_duplicates,
                      parse_constant=_nonfinite, parse_float=finite)


def json_bytes(obj):
    return json.dumps(obj, ensure_ascii=False, allow_nan=False, sort_keys=True,
                      separators=(",", ":")).encode("utf-8")


def read_json(path, max_bytes=8 * BLOCK):
    with Path(path).open("rb") as handle:
        data = handle.read(max_bytes + 1)
    require(0 < len(data) <= max_bytes, f"empty or oversized JSON: {path.name}")
    return load_json(data)


def uuid_string(value):
    try:
        return isinstance(value, str) and str(UUID(value)) == value
    except ValueError:
        return False


def digest_string(value):
    return isinstance(value, str) and DIGEST.fullmatch(value) is not None


def file_hash(path):
    with Path(path).open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def native_path(path):
    """Preserve validated long nested capture paths on Windows."""
    result = Path(path).absolute()
    if os.name != "nt":
        return result
    name = str(result)
    if name.startswith("\\\\?\\"):
        return result
    return Path("\\\\?\\UNC\\" + name[2:] if name.startswith("\\\\") else "\\\\?\\" + name)


def safe_path(value):
    require(isinstance(value, str) and 0 < len(value) <= 512, "invalid package path")
    parts = value.split("/")
    require(all(PART.fullmatch(p) and not p.endswith(".") and
                p.split(".")[0].lower() not in RESERVED for p in parts),
            f"unsafe package path: {value}")
    require(parts[0].lower() != "manifest.json", "manifest cannot be a payload")
    return value


def _string(value, limit=256):
    return isinstance(value, str) and 0 < len(value) <= limit and bool(value.strip())


def validate_rigid(elements):
    from math import isfinite
    require(isinstance(elements, list) and len(elements) == 16
            and all(type(x) in (int, float) and abs(x) < 10_000 and isfinite(x) for x in elements),
            "invalid transform")
    require(all(abs(elements[i] - expect) < 1e-5 for i, expect in ((3, 0), (7, 0), (11, 0), (15, 1))),
            "non-affine transform")
    basis = [elements[i:i+3] for i in (0, 4, 8)]
    for i, a in enumerate(basis):
        for j, b in enumerate(basis):
            require(abs(sum(x*y for x, y in zip(a, b)) - (i == j)) < 1e-4, "non-rigid transform")
    a, b, c = basis
    require(sum(a[i] * (b[(i+1)%3]*c[(i+2)%3] - b[(i+2)%3]*c[(i+1)%3])
                for i in range(3)) > 0.999, "left-handed transform")


def validate_manifest(m):
    required = {"schemaVersion", "kind", "projectId", "captureRevision", "createdAt", "appVersion",
                "device", "os", "unit", "coordinates", "files", "missing", "sources", "state"}
    require(isinstance(m, dict) and required <= m.keys() <= required | {"inputManifestHash", "tools"} | EXTERNAL_KEYS,
            "invalid manifest members")
    require(type(m["schemaVersion"]) is int and m["schemaVersion"] == 1, "unsupported package schema")
    require(m["kind"] in ("scan", "summary", "result") and uuid_string(m["projectId"])
            and type(m["captureRevision"]) is int and 0 <= m["captureRevision"] <= 2**31 - 1,
            "invalid package identity")
    require(all(_string(m[k]) for k in ("createdAt", "appVersion", "device", "os")), "missing provenance")
    require(datetime.fromisoformat(m["createdAt"].replace("Z", "+00:00")).utcoffset() is not None,
            "createdAt must include an offset")
    require(m["unit"] == {"geometry": "m", "measurement": "mm", "angle": "deg"}, "unsupported units")
    coords = m["coordinates"]
    require(isinstance(coords, dict) and coords.keys() == COORDINATES.keys() | {"worldFromCapture"}
            and all(coords[k] == v for k, v in COORDINATES.items()), "unsupported coordinate convention")
    if coords["worldFromCapture"] is not None:
        validate_rigid(coords["worldFromCapture"])
    require(isinstance(m["sources"], list) and 0 < len(m["sources"]) <= len(SOURCES)
            and all(isinstance(x, str) and x in SOURCES for x in m["sources"])
            and len(set(m["sources"])) == len(m["sources"]), "invalid sources")
    if m["kind"] == "result":
        require(digest_string(m.get("inputManifestHash")) and isinstance(m.get("tools"), dict)
                and bool(m["tools"]) and all(_string(k) and _string(v) for k, v in m["tools"].items())
                and m["state"] in ("PASS", "FAIL", "UNKNOWN"), "invalid result provenance")
    else:
        require(m["state"] == "draft" and "inputManifestHash" not in m and "tools" not in m,
                "invalid scan state")
    if EXTERNAL_KEYS & m.keys():
        require(EXTERNAL_KEYS <= m.keys() and digest_string(m["sourceArchiveHash"])
                and all(_string(m[k]) for k in EXTERNAL_KEYS - {"sourceArchiveHash", "conversionEvidence"})
                and isinstance(m["conversionEvidence"], dict)
                and m["conversionEvidence"].get("status") in ("SYNTHETIC", "UNKNOWN")
                and all(_string(k) and _string(v, 2048) for k, v in m["conversionEvidence"].items()),
                "invalid third-party conversion evidence")
    entries = m["files"]
    require(isinstance(entries, list) and 0 < len(entries) <= MAX_ENTRIES, "invalid entry count")
    names, parents = set(), set()
    total = 0
    for e in entries:
        require(isinstance(e, dict) and e.keys() == {"path", "bytes", "sha256", "mediaType", "role"},
                "invalid file entry")
        name = safe_path(e["path"]).lower()
        require(name not in names and name not in parents, f"conflicting file path: {name}")
        names.add(name)
        parts = name.split("/")
        for i in range(1, len(parts)):
            parent = "/".join(parts[:i])
            require(parent not in names, f"conflicting parent path: {parent}")
            parents.add(parent)
        require(type(e["bytes"]) is int and 0 < e["bytes"] <= MAX_FILE and digest_string(e["sha256"])
                and _string(e["mediaType"]) and _string(e["role"]), f"invalid entry metadata: {name}")
        total += e["bytes"]
        require(total <= MAX_TOTAL, "package exceeds size limit")
    missing = m["missing"]
    require(isinstance(missing, list) and len(missing) <= MAX_ENTRIES, "invalid missing list")
    for e in missing:
        require(isinstance(e, dict) and e.keys() == {"path", "reason"} and _string(e["reason"], 2048),
                "invalid missing item")
        name = safe_path(e["path"]).lower()
        require(name not in names, f"file both present and missing: {name}")
        names.add(name)
    return total


def _read_exact(handle, n):
    data = handle.read(n)
    require(len(data) == n, "truncated package")
    return data


def _header(handle):
    require(_read_exact(handle, len(MAGIC)) == MAGIC, "invalid package signature")
    size, = struct.unpack("<Q", _read_exact(handle, 8))
    require(0 < size <= MAX_MANIFEST, "invalid manifest size")
    raw = _read_exact(handle, size)
    manifest = load_json(raw)
    total = validate_manifest(manifest)
    require(handle.seek(0, 2) == len(MAGIC) + 8 + size + total, "truncated or trailing package data")
    handle.seek(len(MAGIC) + 8 + size)
    return manifest, hashlib.sha256(raw).hexdigest()


def _stream(handle, count, output=None):
    digest = hashlib.sha256()
    while count:
        block = _read_exact(handle, min(BLOCK, count))
        digest.update(block)
        if output is not None:
            output.write(block)
        count -= len(block)
    return digest.hexdigest()


def inspect(path, destination=None):
    """Verify every payload. Extract only into a newly-created directory."""
    with Path(path).open("rb") as source:
        manifest, fingerprint = _header(source)
        if destination is None:
            for e in manifest["files"]:
                require(_stream(source, e["bytes"]) == e["sha256"], f"SHA-256 mismatch: {e['path']}")
        else:
            dest = native_path(destination)
            free = shutil.disk_usage(dest.parent).free
            require(free >= sum(e["bytes"] for e in manifest["files"]) + 32 * BLOCK,
                    "insufficient free disk space")
            dest.mkdir(mode=0o700, exist_ok=False)
            try:
                for e in manifest["files"]:
                    target = dest.joinpath(*e["path"].split("/"))
                    target.parent.mkdir(parents=True, exist_ok=True)
                    with target.open("xb") as output:
                        require(_stream(source, e["bytes"], output) == e["sha256"],
                                f"SHA-256 mismatch: {e['path']}")
                (dest / "manifest.json").write_bytes(json_bytes(manifest))
            except BaseException:
                shutil.rmtree(dest)
                raise
        require(not source.read(1), "trailing package data")
        return manifest, fingerprint


@contextmanager
def contents(path):
    with tempfile.TemporaryDirectory(prefix="roomprecision-", dir=native_path(tempfile.gettempdir())) as temporary:
        root = Path(temporary) / "package"
        manifest, fingerprint = inspect(path, root)
        yield root, manifest, fingerprint


def write_package(path, metadata, files):
    """files maps payload path to (local file, media type, role)."""
    entries = []
    for name, (source, media, role) in sorted(files.items()):
        safe_path(name)
        st = Path(source).lstat()
        require(stat.S_ISREG(st.st_mode) and 0 < st.st_size <= MAX_FILE, f"invalid source file: {name}")
        entries.append(dict(path=name, bytes=st.st_size, sha256=file_hash(source), mediaType=media, role=role))
    manifest = dict(metadata, files=entries)
    total = validate_manifest(manifest)
    encoded = json_bytes(manifest)
    require(len(encoded) <= MAX_MANIFEST, "manifest too large")
    path = Path(path)
    require(shutil.disk_usage(path.parent).free > total + 32 * BLOCK, "insufficient free disk space")
    # Stage on the same filesystem. Publish only after every hash was rechecked.
    with tempfile.TemporaryDirectory(prefix=".rpscan-", dir=path.parent) as temporary:
        staged = Path(temporary) / "package"
        with staged.open("xb") as out:
            out.write(MAGIC + struct.pack("<Q", len(encoded)) + encoded)
            for e in entries:
                with Path(files[e["path"]][0]).open("rb") as source:
                    require(_stream(source, e["bytes"], out) == e["sha256"] and not source.read(1),
                            f"source changed during export: {e['path']}")
        staged.replace(path)
    return manifest, hashlib.sha256(encoded).hexdigest()
