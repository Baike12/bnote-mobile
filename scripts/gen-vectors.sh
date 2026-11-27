#!/usr/bin/env bash
# Regenerates protocol/vectors/*.json and the manifest with the Swift generator.
#
#   ./scripts/gen-vectors.sh              # write protocol/vectors
#   ./scripts/gen-vectors.sh <dir>        # write elsewhere (e.g. a temp dir)
#
# The generator is deterministic: running it on unchanged inputs must leave
# `git diff protocol/vectors` empty. Then run `scripts/sync-vectors.sh` to copy
# the files into the Rust and iOS test bundles.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${1:-$here/protocol/vectors}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$out"
swiftc -O "$here/protocol/vectors/gen/main.swift" -o "$work/gen"
"$work/gen" --out "$out"
