#!/usr/bin/env bash
# Installs the relay locations into the existing 443 server and reloads nginx.
#
# It is deliberately conservative: it backs up the resolved config, inserts a
# single include line, runs `nginx -t`, and restores the backup if the test
# fails. The 443 certificate and every other location are untouched.
#
# Run on the VPS as root.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
sites="/etc/nginx/sites-enabled/lexqa.conf"
resolved="$(readlink -f "$sites")"
stamp="$(date +%Y%m%d-%H%M%S)"
backup="${resolved}.bak-${stamp}"

cp -a "$resolved" "$backup"
echo "backup: $backup"

install -m 0644 "$here/nginx/upgrade-map.conf" /etc/nginx/conf.d/bnote-relay-upgrade.conf
install -m 0644 "$here/nginx/bnote-relay.conf" /etc/nginx/snippets/bnote-relay.conf

python3 - "$resolved" <<'PY'
import sys

path = sys.argv[1]
text = open(path).read()
if "bnote-relay.conf" in text:
    print("include already present")
    raise SystemExit(0)

# Find the `server {` block that listens on 443 and insert the include before
# its closing brace. Brace counting ignores braces in comments/strings, which
# this file does not use inside the server block.
start = text.find("listen 443")
if start < 0:
    raise SystemExit("no listen 443 in " + path)
open_brace = text.rfind("server", 0, start)
if open_brace < 0:
    raise SystemExit("no server block before listen 443")
brace = text.find("{", open_brace)
if brace < 0:
    raise SystemExit("malformed server block")

depth = 0
end = None
for index in range(brace, len(text)):
    char = text[index]
    if char == "{":
        depth += 1
    elif char == "}":
        depth -= 1
        if depth == 0:
            end = index
            break
if end is None:
    raise SystemExit("unbalanced server block")

include = "\n    # bnote mobile relay (WebSocket, HTTP/1.1)\n    include /etc/nginx/snippets/bnote-relay.conf;\n"
text = text[:end] + include + text[end:]
open(path, "w").write(text)
print("include inserted into", path)
PY

if ! nginx -t; then
  echo "nginx -t failed; restoring $backup" >&2
  cp -a "$backup" "$resolved"
  exit 1
fi

systemctl reload nginx
echo "nginx reloaded"
curl -fsS --cacert /etc/nginx/ssl/lexqa-selfsigned.crt \
  "https://101.96.243.197/bnote-relay/healthz" && echo
