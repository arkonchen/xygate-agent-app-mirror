#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

target_dir="$tmp_dir/www"
mkdir -p "$target_dir/codex/26.900.1" "$target_dir/codex/26.905.1"
touch -t 202612010000 "$target_dir/codex/26.900.1"
touch -t 202612150000 "$target_dir/codex/26.905.1"

publish_dir="$tmp_dir/publish"
mkdir -p "$publish_dir/codex/26.915.31029" "$publish_dir/codex/latest"
echo "dmg-bytes" >"$publish_dir/codex/26.915.31029/Codex-mac-arm64.dmg"
echo "deadbeef  Codex-mac-arm64.dmg" >"$publish_dir/codex/latest/SHA256SUMS.txt"
cat >"$publish_dir/codex/latest/manifest.json" <<'JSON'
{"schemaVersion":1,"app":"codex","version":"26.915.31029","publishedAt":"2026-12-31T01:00:00Z","artifacts":{}}
JSON

DEPLOY_MODE=local \
ALIYUN_TARGET_DIR="$target_dir" \
KEEP_RELEASES=2 \
bash "$script_dir/deploy-aliyun.sh" "$publish_dir"

test -f "$target_dir/codex/26.915.31029/Codex-mac-arm64.dmg"
test -f "$target_dir/codex/latest/manifest.json"
test -f "$target_dir/codex/latest/SHA256SUMS.txt"
test -d "$target_dir/codex/26.905.1"
test ! -d "$target_dir/codex/26.900.1"

# Re-running deploy for the same version must converge cleanly.
DEPLOY_MODE=local \
ALIYUN_TARGET_DIR="$target_dir" \
KEEP_RELEASES=2 \
bash "$script_dir/deploy-aliyun.sh" "$publish_dir"

test -f "$target_dir/codex/26.915.31029/Codex-mac-arm64.dmg"
test -d "$target_dir/codex/26.905.1"
test ! -d "$target_dir/codex/26.900.1"

echo "PASS: test-deploy-aliyun.sh"
