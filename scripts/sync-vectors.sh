#!/usr/bin/env bash
# Copies the protocol vectors into every consumer and verifies the manifest.
#
#   ./scripts/sync-vectors.sh                 # copy to the default targets
#   ./scripts/sync-vectors.sh --check         # verify only, never write
#   ./scripts/sync-vectors.sh <dir> [<dir>…]  # copy to explicit targets
#
# Targets: bnote's Rust tests, bnote-mobile's iOS test bundle, and the Go relay
# tests. A hash mismatch means a vector was edited by hand instead of
# regenerated with `protocol/vectors/gen`.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
check=0
targets=()
for arg in "$@"; do
  case "$arg" in
    --check) check=1 ;;
    *) targets+=("$arg") ;;
  esac
done
if [ ${#targets[@]} -eq 0 ]; then
  targets=(
    "$here/../bnote/src-tauri/tests/vectors"
    "$here/ios/BnoteMobileTests/Vectors"
  )
fi

python3 - "$check" "$here/protocol/vectors" "${targets[@]}" <<'PY'
import hashlib, json, pathlib, shutil, sys

check = sys.argv[1] == "1"
source = pathlib.Path(sys.argv[2])
targets = [pathlib.Path(p) for p in sys.argv[3:]]
manifest = json.loads((source / "manifest.json").read_text())
if manifest.get("version") != 2:
    raise SystemExit(f"manifest version {manifest.get('version')!r}, want 2")

files = manifest["files"]
present = {p.name for p in source.iterdir() if p.suffix == ".json" and p.name != "manifest.json"}
if present != set(files):
    raise SystemExit(f"vector set drifted: {sorted(present)} != {sorted(files)}")

for name, expected in files.items():
    data = (source / name).read_bytes()
    actual = hashlib.sha256(data).hexdigest()
    if actual != expected:
        raise SystemExit(f"vector {name} drifted: {actual} != {expected}")
    for target in targets:
        dest = target / name
        if check:
            if not dest.exists() or dest.read_bytes() != data:
                raise SystemExit(f"{dest} is missing or stale")
        else:
            target.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source / name, dest)

for target in targets:
    dest = target / "manifest.json"
    data = (source / "manifest.json").read_bytes()
    if check:
        if not dest.exists() or dest.read_bytes() != data:
            raise SystemExit(f"{dest} is missing or stale")
    else:
        shutil.copyfile(source / "manifest.json", dest)

verb = "verified" if check else "synced"
print(f"vectors {verb}: {len(files)} files → {', '.join(str(t) for t in targets)}")
PY
