#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

mac_dir="$tmp_dir/macos"
win_dir="$tmp_dir/windows"
out_dir="$tmp_dir/publish"
mkdir -p "$mac_dir" "$win_dir"

printf 'fake-arm64-dmg-payload' >"$mac_dir/Codex-mac-arm64.dmg"
printf 'fake-x64-dmg-payload' >"$mac_dir/Codex-mac-x64.dmg"

cat >"$mac_dir/macos-metadata.json" <<'JSON'
{
  "schemaVersion": 1,
  "commonShortVersion": "26.915.31029",
  "macos": {
    "arm64": { "bundleShortVersion": "26.915.31029" },
    "x64": { "bundleShortVersion": "26.915.31029" }
  }
}
JSON

python3 - "$win_dir" <<'PY'
import os
import sys
import zipfile

win_dir = sys.argv[1]
x64_path = os.path.join(win_dir, "OpenAI.Codex_26.915.3509.0_x64__2p2nqsd0c76g0.Msix")
with zipfile.ZipFile(x64_path, "w") as zf:
    zf.writestr(
        "AppxManifest.xml",
        "<Package><Capabilities><rescap:Capability Name='packagedServices'/></Capabilities></Package>",
    )
    zf.writestr("app/package.json", '{"version":"26.915.31029"}')

arm_path = os.path.join(win_dir, "OpenAI.Codex_26.915.3509.0_arm64__2p2nqsd0c76g0.Msix")
with zipfile.ZipFile(arm_path, "w") as zf:
    zf.writestr("AppxManifest.xml", "<Package><Capabilities/></Package>")
    zf.writestr("app/package.json", '{"version":"26.915.31029"}')
PY

DOWNLOAD_BASE_URL="https://xygate.xyz/downloads" \
FALLBACK_BASE_URLS="https://backup.xygate.xyz/downloads" \
PUBLISHED_AT="2026-12-31T01:00:00Z" \
bash "$script_dir/build-manifest.sh" "$mac_dir" "$win_dir" "$out_dir"

manifest="$out_dir/codex/latest/manifest.json"
python3 - "$manifest" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    m = json.load(f)

assert m["schemaVersion"] == 1
assert m["app"] == "codex"
assert m["version"] == "26.915.31029"
assert m["artifacts"]["windows-x64"]["requiresAdmin"] is True
assert m["artifacts"]["windows-arm64"]["requiresAdmin"] is False
assert m["artifacts"]["macos-arm64"]["fallbackUrls"] == [
    "https://backup.xygate.xyz/downloads/codex/26.915.31029/Codex-mac-arm64.dmg"
]
assert len(m["artifacts"]["macos-arm64"]["sha256"]) == 64
PY

if grep -rq "agentsmirror\.com" "$out_dir"; then
  echo "Unexpected agentsmirror.com reference in generated output." >&2
  exit 1
fi

# Confirm validator rejects tampered SHA-256 checksums.
python3 - "$manifest" "$tmp_dir/bad-manifest.json" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    m = json.load(f)
m["artifacts"]["macos-arm64"]["sha256"] = "0" * 64
with open(sys.argv[2], "w", encoding="utf-8") as f:
    json.dump(m, f)
PY

if python3 "$script_dir/validate-manifest.py" "$tmp_dir/bad-manifest.json" "$out_dir/codex/latest/SHA256SUMS.txt" >/dev/null 2>&1; then
  echo "Validator unexpectedly accepted mismatched checksum." >&2
  exit 1
fi

echo "PASS: test-build-manifest.sh"
