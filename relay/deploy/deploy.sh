#!/usr/bin/env bash
# Builds and starts the relay on the VPS. Run from bnote-mobile/.
#
#   relay/deploy/deploy.sh [user@host]
#
# The container listens on 127.0.0.1:8095 only; nginx terminates TLS.
set -euo pipefail

target="${1:-root@101.96.243.197}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
remote=/opt/bnote-relay

rsync -az --delete \
  --exclude '.git' \
  "$here/relay" "$target:$remote/"

ssh "$target" "set -e
  cd $remote/relay/deploy
  docker compose up -d --build
  for i in \$(seq 1 20); do
    if curl -fsS http://127.0.0.1:8095/healthz >/dev/null; then
      curl -sS http://127.0.0.1:8095/healthz; echo
      exit 0
    fi
    sleep 1
  done
  echo 'relay did not become healthy' >&2
  docker logs --tail 50 bnote-relay >&2 || true
  exit 1
"
