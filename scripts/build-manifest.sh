#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
macos_dir="${1:-dist/macos}"
windows_dir="${2:-dist/windows}"
out_dir="${3:-dist/publish}"
download_base_url="${DOWNLOAD_BASE_URL:-https://xygate.xyz/downloads}"
download_base_url="${download_base_url%/}"
fallback_base_urls="${FALLBACK_BASE_URLS:-}"
published_at="${PUBLISHED_AT:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"

for cmd in python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Missing required command: $cmd" >&2
    exit 1
  fi
done

if [[ ! -d "$macos_dir" ]]; then
  echo "macOS artifacts directory not found: $macos_dir" >&2
  exit 1
fi
if [[ ! -d "$windows_dir" ]]; then
  echo "Windows artifacts directory not found: $windows_dir" >&2
  exit 1
fi

python3 - "$script_dir" "$macos_dir" "$windows_dir" "$out_dir" "$download_base_url" "$fallback_base_urls" "$published_at" <<'PY'
import hashlib
import importlib.util
import json
import os
import re
import shutil
import sys
import urllib.parse
import zipfile

(
    script_dir,
    macos_dir,
    windows_dir,
    out_dir,
    download_base_url,
    fallback_base_urls_raw,
    published_at,
) = sys.argv[1:]

fallback_bases = [u.strip().rstrip("/") for u in fallback_base_urls_raw.split(",") if u.strip()]


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def load_msix_version_reader():
    spec = importlib.util.spec_from_file_location(
        "read_windows_msix_version",
        os.path.join(script_dir, "read-windows-msix-version.py"),
    )
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def inspect_msix(path):
    name = os.path.basename(path)
    match = re.match(r"^OpenAI\.Codex_([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)_(x64|arm64)__.*\.Msix$", name, re.I)
    if not match:
        raise SystemExit(f"Unexpected MSIX filename: {name}")
    msix_version, arch = match.group(1), match.group(2).lower()

    requires_admin = False
    with zipfile.ZipFile(path) as zf:
        manifest_names = [n for n in zf.namelist() if n.lower() == "appxmanifest.xml"]
        if manifest_names:
            xml_text = zf.read(manifest_names[0]).decode("utf-8", errors="ignore")
            if "packagedServices" in xml_text or "localSystemServices" in xml_text:
                requires_admin = True
        else:
            raise SystemExit(f"Missing AppxManifest.xml in {name}")

    return msix_version, arch, requires_admin


def build_artifact_urls(version, filename):
    encoded = urllib.parse.quote(filename)
    path = f"/codex/{urllib.parse.quote(version)}/{encoded}"
    return f"{download_base_url}{path}", [f"{base}{path}" for base in fallback_bases]


meta_path = os.path.join(macos_dir, "macos-metadata.json")
if not os.path.isfile(meta_path):
    raise SystemExit(f"Missing macOS metadata file: {meta_path}")
with open(meta_path, "r", encoding="utf-8") as f:
    mac_meta = json.load(f)

version = (
    mac_meta.get("commonShortVersion")
    or mac_meta.get("macos", {}).get("arm64", {}).get("bundleShortVersion")
    or ""
).strip()
if not version or not re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]*$", version):
    raise SystemExit(f"Invalid Codex version from macos-metadata.json: {version!r}")

arm_dmg = os.path.join(macos_dir, "Codex-mac-arm64.dmg")
x64_dmg = os.path.join(macos_dir, "Codex-mac-x64.dmg")
for p in (arm_dmg, x64_dmg):
    if not os.path.isfile(p):
        raise SystemExit(f"Missing macOS installer: {p}")

msix_files = sorted(
    os.path.join(windows_dir, f)
    for f in os.listdir(windows_dir)
    if f.lower().endswith(".msix")
)
if not msix_files:
    raise SystemExit(f"No MSIX files found in {windows_dir}")

win_by_arch = {}
for p in msix_files:
    msix_version, arch, requires_admin = inspect_msix(p)
    win_by_arch[arch] = {
        "path": p,
        "filename": os.path.basename(p),
        "msixVersion": msix_version,
        "requiresAdmin": requires_admin,
    }

if "x64" not in win_by_arch:
    raise SystemExit("Windows x64 MSIX is required but missing.")

# Optionally log Windows internal version when app.asar/package.json is present.
reader = load_msix_version_reader()
try:
    with zipfile.ZipFile(win_by_arch["x64"]["path"]) as zf:
        win_internal_version = ""
        for asar_name in reader.app_asar_names(zf):
            win_internal_version = reader.package_version_from_asar(zf, asar_name)
            if win_internal_version:
                break
        if not win_internal_version:
            for pkg_name in reader.direct_package_json_names(zf):
                win_internal_version = reader.package_version_direct(zf, pkg_name)
                if win_internal_version:
                    break
        if win_internal_version and win_internal_version != version:
            print(
                f"Notice: macOS version={version} differs from Windows internal version={win_internal_version}",
                file=sys.stderr,
            )
except Exception as exc:
    print(f"Notice: skipped Windows internal version check ({exc})", file=sys.stderr)

version_dir = os.path.join(out_dir, "codex", version)
latest_dir = os.path.join(out_dir, "codex", "latest")
if os.path.exists(version_dir):
    shutil.rmtree(version_dir)
os.makedirs(version_dir, exist_ok=True)
os.makedirs(latest_dir, exist_ok=True)

artifacts = {}
checksum_lines = []


def stage_file(key, src_path, filename, extra=None):
    dst_path = os.path.join(version_dir, filename)
    shutil.copy2(src_path, dst_path)
    digest = sha256_file(dst_path)
    size = os.path.getsize(dst_path)
    url, fallback_urls = build_artifact_urls(version, filename)
    entry = {
        "filename": filename,
        "url": url,
        "fallbackUrls": fallback_urls,
        "sha256": digest,
        "size": size,
    }
    if extra:
        entry.update(extra)
    artifacts[key] = entry
    checksum_lines.append(f"{digest}  {filename}")


stage_file("macos-arm64", arm_dmg, "Codex-mac-arm64.dmg")
stage_file("macos-x64", x64_dmg, "Codex-mac-x64.dmg")
for arch in ("x64", "arm64"):
    if arch not in win_by_arch:
        continue
    info = win_by_arch[arch]
    stage_file(
        f"windows-{arch}",
        info["path"],
        info["filename"],
        extra={
            "msixVersion": info["msixVersion"],
            "requiresAdmin": info["requiresAdmin"],
        },
    )

checksums_text = "\n".join(checksum_lines) + "\n"
version_checksums_path = os.path.join(version_dir, "SHA256SUMS.txt")
latest_checksums_path = os.path.join(latest_dir, "SHA256SUMS.txt")
with open(version_checksums_path, "w", encoding="utf-8") as f:
    f.write(checksums_text)
with open(latest_checksums_path, "w", encoding="utf-8") as f:
    f.write(checksums_text)

manifest = {
    "schemaVersion": 1,
    "app": "codex",
    "version": version,
    "publishedAt": published_at,
    "artifacts": artifacts,
}

manifest_text = json.dumps(manifest, indent=2, sort_keys=False) + "\n"
version_manifest_path = os.path.join(version_dir, "manifest.json")
latest_manifest_path = os.path.join(latest_dir, "manifest.json")
with open(version_manifest_path, "w", encoding="utf-8") as f:
    f.write(manifest_text)
with open(latest_manifest_path, "w", encoding="utf-8") as f:
    f.write(manifest_text)

print(f"Staged version {version} in {version_dir}")
PY

python3 "$script_dir/validate-manifest.py" \
  "$out_dir/codex/latest/manifest.json" \
  "$out_dir/codex/latest/SHA256SUMS.txt"
