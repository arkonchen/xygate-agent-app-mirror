#!/usr/bin/env bash
set -euo pipefail

publish_dir="${1:-dist/publish}"
deploy_mode="${DEPLOY_MODE:-ssh}"
keep_releases="${KEEP_RELEASES:-2}"
target_dir="${ALIYUN_TARGET_DIR:-/var/www/xygate-downloads}"

if ! [[ "$keep_releases" =~ ^[0-9]+$ ]] || [[ "$keep_releases" -lt 1 ]]; then
  echo "KEEP_RELEASES must be a positive integer, got: $keep_releases" >&2
  exit 1
fi

latest_manifest="$publish_dir/codex/latest/manifest.json"
latest_checksums="$publish_dir/codex/latest/SHA256SUMS.txt"
if [[ ! -f "$latest_manifest" || ! -f "$latest_checksums" ]]; then
  echo "Missing staged latest manifest or checksums under $publish_dir/codex/latest/" >&2
  exit 1
fi

version="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$latest_manifest")"
if [[ -z "$version" || "$version" == *"/"* || "$version" == *".."* ]]; then
  echo "Invalid version in manifest: $version" >&2
  exit 1
fi

version_src="$publish_dir/codex/$version"
if [[ ! -d "$version_src" ]]; then
  echo "Missing staged version directory: $version_src" >&2
  exit 1
fi

prune_script='
set -euo pipefail
codex_root="$1"
active_version="$2"
keep="$3"

cd "$codex_root"
# List version directories newest-first by mtime, skipping "latest" and staging dirs.
mapfile -t versions < <(
  find . -maxdepth 1 -mindepth 1 -type d \
    ! -name latest \
    ! -name ".staging-*" \
    -printf "%T@ %f\n" | sort -rn | awk "{print \$2}"
)

kept=0
for dir in "${versions[@]}"; do
  if [[ "$dir" == "$active_version" ]]; then
    kept=$((kept + 1))
    continue
  fi
  if [[ "$kept" -lt "$keep" ]]; then
    kept=$((kept + 1))
    continue
  fi
  echo "Pruning old release directory: $codex_root/$dir"
  rm -rf -- "$codex_root/$dir"
done
'

case "$deploy_mode" in
  local)
    codex_root="$target_dir/codex"
    staging_dir="$codex_root/.staging-${version}-$$"
    mkdir -p "$codex_root/latest"
    rm -rf "$staging_dir"
    cp -R "$version_src" "$staging_dir"
    if [[ -d "$codex_root/$version" ]]; then
      mv "$codex_root/$version" "$codex_root/.staging-old-${version}-$$"
      mv "$staging_dir" "$codex_root/$version"
      rm -rf "$codex_root/.staging-old-${version}-$$"
    else
      mv "$staging_dir" "$codex_root/$version"
    fi

    # Atomically swap latest checksums and manifest last so clients never see a partial release.
    cp "$latest_checksums" "$codex_root/latest/.SHA256SUMS.txt.tmp.$$"
    mv "$codex_root/latest/.SHA256SUMS.txt.tmp.$$" "$codex_root/latest/SHA256SUMS.txt"
    cp "$latest_manifest" "$codex_root/latest/.manifest.json.tmp.$$"
    mv "$codex_root/latest/.manifest.json.tmp.$$" "$codex_root/latest/manifest.json"

    python3 - "$codex_root" "$version" "$keep_releases" <<'PY'
import os
import shutil
import sys

codex_root, active_version, keep_raw = sys.argv[1:]
keep = int(keep_raw)
dirs = []
for name in os.listdir(codex_root):
    if name == "latest" or name.startswith(".staging-"):
        continue
    full = os.path.join(codex_root, name)
    if os.path.isdir(full):
        dirs.append((os.path.getmtime(full), name, full))

# Always keep active_version; fill remaining slots with newest other versions.
others = sorted((d for d in dirs if d[1] != active_version), reverse=True)
keep_others = max(0, keep - 1)
for _, name, full in others[keep_others:]:
    print(f"Pruning old release directory: {full}")
    shutil.rmtree(full)
PY
    echo "Local deploy complete: $codex_root/$version"
    ;;

  ssh)
    : "${ALIYUN_HOST:?ALIYUN_HOST is required for DEPLOY_MODE=ssh}"
    : "${ALIYUN_USER:?ALIYUN_USER is required for DEPLOY_MODE=ssh}"
    ssh_port="${ALIYUN_SSH_PORT:-22}"
    ssh_opts=(-p "$ssh_port" -o StrictHostKeyChecking=accept-new)
    if [[ -n "${ALIYUN_SSH_KEY_FILE:-}" ]]; then
      ssh_opts+=(-i "$ALIYUN_SSH_KEY_FILE")
    fi
    remote="${ALIYUN_USER}@${ALIYUN_HOST}"
    codex_root="${target_dir%/}/codex"
    staging_dir="$codex_root/.staging-${version}-$(date +%s)"

    ssh "${ssh_opts[@]}" "$remote" "mkdir -p '$staging_dir' '$codex_root/latest'"
    rsync -az --partial --checksum -e "ssh ${ssh_opts[*]}" "$version_src/" "${remote}:${staging_dir}/"

    ssh "${ssh_opts[@]}" "$remote" "bash -s -- '$codex_root' '$version' '$staging_dir'" <<'EOF'
set -euo pipefail
codex_root="$1"
version="$2"
staging_dir="$3"
old_dir="$codex_root/.staging-old-${version}-$$"
if [[ -d "$codex_root/$version" ]]; then
  mv "$codex_root/$version" "$old_dir"
  mv "$staging_dir" "$codex_root/$version"
  rm -rf "$old_dir"
else
  mv "$staging_dir" "$codex_root/$version"
fi
EOF

    # Upload latest metadata to temp files and rename atomically last.
    rsync -az -e "ssh ${ssh_opts[*]}" "$latest_checksums" "${remote}:${codex_root}/latest/.SHA256SUMS.txt.tmp"
    rsync -az -e "ssh ${ssh_opts[*]}" "$latest_manifest" "${remote}:${codex_root}/latest/.manifest.json.tmp"
    ssh "${ssh_opts[@]}" "$remote" "mv '${codex_root}/latest/.SHA256SUMS.txt.tmp' '${codex_root}/latest/SHA256SUMS.txt' && mv '${codex_root}/latest/.manifest.json.tmp' '${codex_root}/latest/manifest.json'"
    ssh "${ssh_opts[@]}" "$remote" "bash -s -- '$codex_root' '$version' '$keep_releases'" <<<"$prune_script"

    echo "SSH deploy complete: ${remote}:${codex_root}/${version}"
    ;;

  *)
    echo "Unsupported DEPLOY_MODE: $deploy_mode (expected ssh or local)" >&2
    exit 1
    ;;
esac
