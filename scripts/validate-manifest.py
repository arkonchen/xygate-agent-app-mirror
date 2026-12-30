#!/usr/bin/env python3
import datetime as dt
import json
import os
import re
import sys

HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
VERSION_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
MSIX_VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$")
UTC_ISO_RE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")

REQUIRED_ARTIFACTS = ("macos-arm64", "macos-x64", "windows-x64")
ALLOWED_ARTIFACTS = {"macos-arm64", "macos-x64", "windows-x64", "windows-arm64"}


def fail(msg):
    print(f"Manifest validation failed: {msg}", file=sys.stderr)
    raise SystemExit(1)


def check_artifact(name, data, is_windows):
    if not isinstance(data, dict):
        fail(f"artifacts.{name} must be an object")

    required = {"filename", "url", "fallbackUrls", "sha256", "size"}
    if is_windows:
        required |= {"msixVersion", "requiresAdmin"}

    missing = sorted(required - set(data.keys()))
    if missing:
        fail(f"artifacts.{name} missing required fields: {missing}")

    extra = sorted(set(data.keys()) - required)
    if extra:
        fail(f"artifacts.{name} has unexpected fields: {extra}")

    filename = data["filename"]
    if not isinstance(filename, str) or not filename or "/" in filename or "\\" in filename:
        fail(f"artifacts.{name}.filename is invalid: {filename!r}")

    url = data["url"]
    if not isinstance(url, str) or not url.startswith("https://"):
        fail(f"artifacts.{name}.url must be an https URL: {url!r}")

    fallback_urls = data["fallbackUrls"]
    if not isinstance(fallback_urls, list) or any(
        not isinstance(u, str) or not u.startswith("https://") for u in fallback_urls
    ):
        fail(f"artifacts.{name}.fallbackUrls must be an array of https URLs")

    sha256 = data["sha256"]
    if not isinstance(sha256, str) or not HEX64_RE.match(sha256):
        fail(f"artifacts.{name}.sha256 must be 64 lowercase hex chars: {sha256!r}")

    size = data["size"]
    if not isinstance(size, int) or isinstance(size, bool) or size <= 0:
        fail(f"artifacts.{name}.size must be a positive integer: {size!r}")

    if is_windows:
        msix_version = data["msixVersion"]
        if not isinstance(msix_version, str) or not MSIX_VERSION_RE.match(msix_version):
            fail(f"artifacts.{name}.msixVersion is invalid: {msix_version!r}")
        if not isinstance(data["requiresAdmin"], bool):
            fail(f"artifacts.{name}.requiresAdmin must be a boolean")


def parse_checksums(path):
    entries = {}
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            parts = line.split(None, 1)
            if len(parts) != 2:
                fail(f"Malformed line in checksums file: {line!r}")
            digest, filename = parts[0].strip().lower(), parts[1].strip().lstrip("*")
            if not HEX64_RE.match(digest):
                fail(f"Invalid digest in checksums file: {digest!r}")
            entries[filename] = digest
    return entries


def main(argv):
    if len(argv) not in (2, 3):
        fail("Usage: validate-manifest.py <manifest.json> [SHA256SUMS.txt]")

    manifest_path = argv[1]
    checksums_path = argv[2] if len(argv) == 3 else None

    with open(manifest_path, "r", encoding="utf-8") as f:
        manifest = json.load(f)

    if not isinstance(manifest, dict):
        fail("Root value must be an object")

    expected_top = {"schemaVersion", "app", "version", "publishedAt", "artifacts"}
    if set(manifest.keys()) != expected_top:
        fail(f"Top-level keys must be {sorted(expected_top)}, got {sorted(manifest.keys())}")

    if manifest["schemaVersion"] != 1 or isinstance(manifest["schemaVersion"], bool):
        fail(f"schemaVersion must be 1, got {manifest['schemaVersion']!r}")

    if manifest["app"] != "codex":
        fail(f"app must be 'codex', got {manifest['app']!r}")

    if not isinstance(manifest["version"], str) or not VERSION_RE.match(manifest["version"]):
        fail(f"version is invalid: {manifest['version']!r}")

    published_at = manifest["publishedAt"]
    if not isinstance(published_at, str) or not UTC_ISO_RE.match(published_at):
        fail(f"publishedAt must be ISO-8601 UTC string: {published_at!r}")
    dt.datetime.strptime(published_at, "%Y-%m-%dT%H:%M:%SZ")

    artifacts = manifest["artifacts"]
    if not isinstance(artifacts, dict):
        fail("artifacts must be an object")

    for req in REQUIRED_ARTIFACTS:
        if req not in artifacts:
            fail(f"Missing required artifact: {req}")

    unexpected = sorted(set(artifacts.keys()) - ALLOWED_ARTIFACTS)
    if unexpected:
        fail(f"Unexpected artifact keys: {unexpected}")

    for name, data in artifacts.items():
        check_artifact(name, data, is_windows=name.startswith("windows-"))

    if checksums_path:
        if not os.path.isfile(checksums_path):
            fail(f"Checksums file not found: {checksums_path}")
        checksums = parse_checksums(checksums_path)
        for name, data in artifacts.items():
            fn = data["filename"]
            if fn not in checksums:
                fail(f"Artifact {name} ({fn}) missing from {checksums_path}")
            if checksums[fn] != data["sha256"]:
                fail(
                    f"Checksum mismatch for {fn}: manifest={data['sha256']} file={checksums[fn]}"
                )

    print(f"OK: {manifest_path} ({manifest['version']}, {len(artifacts)} artifacts)")


if __name__ == "__main__":
    main(sys.argv)
