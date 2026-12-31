#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
product_id="${MS_STORE_PRODUCT_ID:-9PLM9XGG6VKS}"
package_identity="${MS_STORE_PACKAGE_IDENTITY:-OpenAI.Codex}"
display_catalog_url="https://displaycatalog.mp.microsoft.com/v7.0/products/${product_id}?market=US&languages=en-US,en,neutral"
arm_dmg_url="https://persistent.oaistatic.com/codex-app-prod/Codex.dmg"
x64_dmg_url="https://persistent.oaistatic.com/codex-app-prod/Codex-latest-x64.dmg"
arm_appcast_url="https://persistent.oaistatic.com/codex-app-prod/appcast.xml"
x64_appcast_url="https://persistent.oaistatic.com/codex-app-prod/appcast-x64.xml"
manifest_url="${MANIFEST_URL:-https://xygate.xyz/download/codex/latest/manifest.json}"
force_release="${FORCE_RELEASE:-false}"
out_manifest="${PROBE_MANIFEST_PATH:-probe-manifest.json}"

for cmd in curl jq python3 dotnet; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Missing required command: $cmd" >&2
    exit 1
  fi
done

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

curl_args=(
  --retry 5
  --retry-delay 2
  --retry-max-time 180
  --connect-timeout 20
  --max-time 120
  --retry-all-errors
)

fetch_headers() {
  local label="$1"
  local url="$2"
  local out="$3"
  echo "Probing headers for $label: $url" >&2
  curl -fsSI -L "${curl_args[@]}" "$url" >"$out"
}

fetch_file() {
  local label="$1"
  local url="$2"
  local out="$3"
  echo "Fetching $label: $url" >&2
  curl -fsSL "${curl_args[@]}" -o "$out" "$url"
}

fetch_file "macOS arm64 appcast" "$arm_appcast_url" "$tmp_dir/appcast-arm64.xml"
fetch_file "macOS x64 appcast" "$x64_appcast_url" "$tmp_dir/appcast-x64.xml"
fetch_headers "macOS arm64 DMG" "$arm_dmg_url" "$tmp_dir/dmg-arm64.headers"
fetch_headers "macOS x64 DMG" "$x64_dmg_url" "$tmp_dir/dmg-x64.headers"
fetch_file "Microsoft Store DisplayCatalog" "$display_catalog_url" "$tmp_dir/displaycatalog.json"

resolve_store_arch() {
  local arch="$1"
  local out_file="$2"
  local required="$3"
  if dotnet run --project "$script_dir/store-link/StoreLink.csproj" -- "$product_id" "$arch" "$package_identity" >"$out_file" 2>"$out_file.err"; then
    return 0
  fi
  if [[ "$required" == "true" ]]; then
    echo "Failed to resolve Microsoft Store $arch package:" >&2
    cat "$out_file.err" >&2
    exit 1
  fi
  echo "Warning: optional Windows $arch package not resolved:" >&2
  cat "$out_file.err" >&2
  : >"$out_file"
}

resolve_store_arch x64 "$tmp_dir/store-x64.txt" true
resolve_store_arch arm64 "$tmp_dir/store-arm64.txt" false

remote_manifest_status="$(curl -sSL --retry 2 --connect-timeout 15 --max-time 30 -o "$tmp_dir/remote-manifest.json" -w '%{http_code}' "$manifest_url" || echo "000")"
if [[ "$remote_manifest_status" != "200" ]]; then
  echo "No existing remote manifest at $manifest_url (HTTP $remote_manifest_status); treating as initial bootstrap." >&2
  : >"$tmp_dir/remote-manifest.json"
fi

python3 - "$tmp_dir" "$out_manifest" "$force_release" "$arm_dmg_url" "$x64_dmg_url" "$arm_appcast_url" "$x64_appcast_url" "$package_identity" <<'PY'
import datetime as dt
import json
import os
import re
import sys
import urllib.parse
import xml.etree.ElementTree as ET

(
    tmp_dir,
    out_manifest,
    force_release_str,
    arm_dmg_url,
    x64_dmg_url,
    arm_appcast_url,
    x64_appcast_url,
    package_identity,
) = sys.argv[1:]

force_release = force_release_str.lower() in ("1", "true", "yes")


def parse_headers(path):
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        raw = f.read().replace("\r\n", "\n")
    blocks = re.split(r"(?=^HTTP/[0-9.]+[ \t]+[0-9]+)", raw, flags=re.M)
    last = blocks[-1] if blocks else raw
    headers = {}
    for line in last.splitlines()[1:]:
        if ":" not in line:
            continue
        k, v = line.split(":", 1)
        headers[k.strip().lower()] = v.strip()
    cl = headers.get("content-length", "0")
    try:
        content_length = int(cl)
    except ValueError:
        content_length = 0
    return {
        "etag": headers.get("etag", "").strip('"'),
        "lastModified": headers.get("last-modified", ""),
        "contentLength": content_length,
    }


def parse_appcast(path, arch_label):
    tree = ET.parse(path)
    root = tree.getroot()
    sparkle_ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
    items = root.findall("./channel/item")
    if not items:
        raise SystemExit(f"No <item> entries found in {arch_label} appcast.")

    item = items[0]
    enclosure = item.find("enclosure")
    if enclosure is None:
        raise SystemExit(f"Missing <enclosure> in {arch_label} appcast item.")

    enclosure_url = enclosure.attrib.get("url", "").strip()
    if not enclosure_url.startswith("https://"):
        raise SystemExit(f"Invalid enclosure URL in {arch_label} appcast: {enclosure_url!r}")

    source_basename = urllib.parse.unquote(urllib.parse.urlsplit(enclosure_url).path.rsplit("/", 1)[-1])
    if not source_basename.endswith(".zip"):
        raise SystemExit(f"Unexpected enclosure basename in {arch_label} appcast: {source_basename!r}")

    try:
        enclosure_length = int(enclosure.attrib.get("length", "0"))
    except ValueError:
        enclosure_length = 0

    short_version = (
        item.findtext(f"{{{sparkle_ns}}}shortVersionString")
        or enclosure.attrib.get(f"{{{sparkle_ns}}}shortVersionString")
        or ""
    ).strip()
    bundle_version = (
        item.findtext(f"{{{sparkle_ns}}}version")
        or enclosure.attrib.get(f"{{{sparkle_ns}}}version")
        or ""
    ).strip()

    if not short_version:
        raise SystemExit(f"Missing sparkle:shortVersionString in {arch_label} appcast.")

    safe_ver = re.sub(r"[^A-Za-z0-9._-]", "-", short_version)
    mirror_basename = f"Codex-mac-{arch_label}-{safe_ver}.zip"

    return {
        "shortVersionString": short_version,
        "bundleVersion": bundle_version,
        "enclosureUrl": enclosure_url,
        "enclosureLength": enclosure_length,
        "sourceBasename": source_basename,
        "mirrorEnclosureBasename": mirror_basename,
        "deltas": [],
    }


def extract_msix_version(moniker, identity):
    prefix = identity + "_"
    if not moniker.lower().startswith(prefix.lower()):
        raise SystemExit(f"Package moniker {moniker!r} does not match {identity!r}")
    rest = moniker[len(prefix):]
    return rest.split("_", 1)[0]


def parse_store_line(path, identity):
    if not os.path.exists(path):
        return None
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line.lower().startswith((identity + "_").lower()):
                parts = line.split("\t", 1)
                if len(parts) == 2 and parts[1].startswith(("http://", "https://")):
                    moniker = parts[0].strip()
                    print(f"Resolved store package: {moniker}", file=sys.stderr)
                    return {
                        "packageMoniker": moniker,
                        "msixVersion": extract_msix_version(moniker, identity),
                        "downloadable": True,
                        "contentLength": 0,
                        "catalog": {},
                    }
    return None


def find_catalog_packages(catalog_path):
    with open(catalog_path, "r", encoding="utf-8") as f:
        data = json.load(f)
    result = {}

    def walk(node):
        if isinstance(node, dict):
            pfn = node.get("PackageFullName")
            if isinstance(pfn, str) and pfn.lower().startswith((package_identity + "_").lower()):
                result[pfn.lower()] = {
                    "packageFullName": pfn,
                    "contentLength": int(node.get("MaxDownloadSizeInBytes") or 0),
                    "hash": str(node.get("Hash") or ""),
                    "hashAlgorithm": str(node.get("HashAlgorithm") or ""),
                }
            for v in node.values():
                walk(v)
        elif isinstance(node, list):
            for v in node:
                walk(v)

    walk(data)
    return result


arm_dmg = parse_headers(os.path.join(tmp_dir, "dmg-arm64.headers"))
x64_dmg = parse_headers(os.path.join(tmp_dir, "dmg-x64.headers"))
arm_appcast = parse_appcast(os.path.join(tmp_dir, "appcast-arm64.xml"), "arm64")
x64_appcast = parse_appcast(os.path.join(tmp_dir, "appcast-x64.xml"), "x64")

catalog_map = find_catalog_packages(os.path.join(tmp_dir, "displaycatalog.json"))
win_x64 = parse_store_line(os.path.join(tmp_dir, "store-x64.txt"), package_identity)
if not win_x64:
    raise SystemExit("Microsoft Store x64 package link was not resolved.")
win_arm64 = parse_store_line(os.path.join(tmp_dir, "store-arm64.txt"), package_identity)

for entry in (win_x64, win_arm64):
    if not entry:
        continue
    cat = catalog_map.get(entry["packageMoniker"].lower())
    if cat:
        entry["catalog"] = cat
        if cat["contentLength"] > 0:
            entry["contentLength"] = cat["contentLength"]

win_architectures = {"x64": win_x64}
if win_arm64:
    win_architectures["arm64"] = win_arm64

version = arm_appcast["shortVersionString"]

remote_manifest = None
remote_path = os.path.join(tmp_dir, "remote-manifest.json")
if os.path.exists(remote_path) and os.path.getsize(remote_path) > 0:
    try:
        with open(remote_path, "r", encoding="utf-8") as f:
            remote_manifest = json.load(f)
    except json.JSONDecodeError:
        remote_manifest = None

should_release = True
skip_reason = ""
if not force_release and isinstance(remote_manifest, dict):
    remote_version = remote_manifest.get("version", "")
    remote_artifacts = remote_manifest.get("artifacts") or {}
    remote_win_x64 = (remote_artifacts.get("windows-x64") or {}).get("msixVersion", "")
    remote_win_arm64 = (remote_artifacts.get("windows-arm64") or {}).get("msixVersion", "")
    local_win_arm64 = win_arm64["msixVersion"] if win_arm64 else ""
    mac_matches = (
        remote_version == version
        and "macos-arm64" in remote_artifacts
        and "macos-x64" in remote_artifacts
    )
    win_matches = (
        remote_win_x64 == win_x64["msixVersion"]
        and (not local_win_arm64 or remote_win_arm64 == local_win_arm64)
    )
    if mac_matches and win_matches:
        should_release = False
        skip_reason = (
            f"Up to date: version={version}, "
            f"win-x64={win_x64['msixVersion']}, "
            f"win-arm64={local_win_arm64 or 'n/a'}"
        )

probe_manifest = {
    "schemaVersion": 1,
    "generatedAt": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "version": version,
    "sources": {
        "macos": {
            "arm64": {
                "url": arm_dmg_url,
                "appcastUrl": arm_appcast_url,
                "mirrorBasename": "Codex-mac-arm64.dmg",
                **arm_dmg,
                "appcast": arm_appcast,
            },
            "x64": {
                "url": x64_dmg_url,
                "appcastUrl": x64_appcast_url,
                "mirrorBasename": "Codex-mac-x64.dmg",
                **x64_dmg,
                "appcast": x64_appcast,
            },
        },
        "windows": {
            "packageMoniker": win_x64["packageMoniker"],
            "contentLength": win_x64["contentLength"],
            "architectures": win_architectures,
        },
    },
}

with open(out_manifest, "w", encoding="utf-8") as f:
    json.dump(probe_manifest, f, indent=2, sort_keys=True)
    f.write("\n")

summary = {
    "should_release": "true" if should_release else "false",
    "version": version,
    "win_x64_version": win_x64["msixVersion"],
    "win_arm64_version": win_arm64["msixVersion"] if win_arm64 else "",
    "skip_reason": skip_reason,
}

github_output = os.environ.get("GITHUB_OUTPUT")
if github_output:
    with open(github_output, "a", encoding="utf-8") as f:
        for k, v in summary.items():
            f.write(f"{k}={v}\n")

print(json.dumps(summary, indent=2))
PY
