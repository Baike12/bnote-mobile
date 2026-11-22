#!/usr/bin/env bash
# Copies the protocol vectors into the Rust crate and verifies the manifest.
#
# The Swift tests read the files from the iOS test bundle; the Rust tests read
# this copy. A hash mismatch means someone edited a vector by hand instead of
# regenerating it with `protocol/vectors/gen`.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
target="${1:-$here/../bnote/src-tauri/tests/vectors}"

python3 - "$here/protocol/vectors" "$target" <<'PY'
import hashlib, json, pathlib, shutil, sys

source = pathlib.Path(sys.argv[1])
target = pathlib.Path(sys.argv[2])
manifest = json.loads((source / "manifest.json").read_text())
target.mkdir(parents=True, exist_ok=True)

for name, expected in manifest["files"].items():
    data = (source / name).read_bytes()
    actual = hashlib.sha256(data).hexdigest()
    if actual != expected:
        raise SystemExit(f"vector {name} drifted: {actual} != {expected}")
    shutil.copyfile(source / name, target / name)

shutil.copyfile(source / "manifest.json", target / "manifest.json")
print(f"vectors synced to {target} ({len(manifest['files'])} files)")
PY
