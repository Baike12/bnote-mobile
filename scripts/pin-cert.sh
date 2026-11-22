#!/usr/bin/env bash
# Fetches the deployed leaf certificate, verifies the SPKI pin, and writes the
# iOS constant plus an installable certificate profile.
#
#   scripts/pin-cert.sh                 # check against the committed pin
#   scripts/pin-cert.sh --write         # rotate the constant and vectors
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
host="${BNOTE_RELAY_HOST:-101.96.243.197}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

scp -q "root@${host}:/etc/nginx/ssl/lexqa-selfsigned.crt" "$work/cert.pem"
openssl x509 -in "$work/cert.pem" -outform der -out "$work/cert.der"

pin="$(openssl x509 -in "$work/cert.pem" -pubkey -noout \
  | openssl pkey -pubin -outform der \
  | openssl dgst -sha256 -binary | base64)"
cert_sha="$(openssl dgst -sha256 -binary "$work/cert.der" | base64)"

echo "SPKI pin: ${pin}"
echo "cert SHA256: ${cert_sha}"

swift_file="$here/ios/BnoteMobile/Core/Security/PinnedCert.swift"
if [[ "${1:-}" == "--write" ]]; then
  python3 - "$swift_file" "$pin" <<'PY'
import re, sys
path, pin = sys.argv[1], sys.argv[2]
text = open(path).read()
text = re.sub(r'spkiSHA256Base64 = "[^"]*"', f'spkiSHA256Base64 = "{pin}"', text)
open(path, "w").write(text)
PY
  echo "updated $swift_file (regenerate protocol/vectors/tls-pin.json too)"
else
  grep -q "$pin" "$swift_file" || {
    echo "PIN MISMATCH: deployed certificate changed; run with --write and rebuild the app" >&2
    exit 1
  }
fi

# An unsigned profile is enough to install a root certificate on iOS: the user
# approves it in Settings, then turns on full trust.
base64 -i "$work/cert.der" -o "$work/cert.b64"
cat > "$work/profile.mobileconfig" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>PayloadContent</key>
  <array>
    <dict>
      <key>PayloadCertificateFileName</key>
      <string>lexqa-selfsigned.crt</string>
      <key>PayloadContent</key>
      <data>$(tr -d '\n' < "$work/cert.b64")</data>
      <key>PayloadDescription</key>
      <string>bnote 自建中继证书</string>
      <key>PayloadDisplayName</key>
      <string>bnote Relay CA</string>
      <key>PayloadIdentifier</key>
      <string>com.baike.bnote.cert</string>
      <key>PayloadType</key>
      <string>com.apple.security.root</string>
      <key>PayloadUUID</key>
      <string>6D2C1B7A-5F8E-4C3A-9B1D-2E4F6A8C0B1D</string>
      <key>PayloadVersion</key>
      <integer>1</integer>
    </dict>
  </array>
  <key>PayloadDisplayName</key>
  <string>bnote Relay Certificate</string>
  <key>PayloadIdentifier</key>
  <string>com.baike.bnote.profile</string>
  <key>PayloadType</key>
  <string>Configuration</string>
  <key>PayloadUUID</key>
  <string>1A2B3C4D-5E6F-4A7B-8C9D-0E1F2A3B4C5D</string>
  <key>PayloadVersion</key>
  <integer>1</integer>
</dict>
</plist>
EOF

mkdir -p "$here/build"
cp "$work/profile.mobileconfig" "$here/build/bnote-cert.mobileconfig"
echo "wrote $here/build/bnote-cert.mobileconfig"
