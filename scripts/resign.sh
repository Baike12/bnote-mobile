#!/usr/bin/env bash
# Re-signs and reinstalls before the 7-day free-provisioning profile expires.
# Same build as install-device.sh; kept as its own entry point because the
# weekly ritual should not require remembering the install path.
#
#   DEVELOPMENT_TEAM=ABCDE12345 scripts/resign.sh [device-udid]
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec "$root/scripts/install-device.sh" "$@"
