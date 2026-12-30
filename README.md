# xygate-agent-app-mirror

Self-hosted Codex installer mirror pipeline that probes official OpenAI and Microsoft Store sources in GitHub Actions and publishes unmodified installers plus `manifest.json` to an Aliyun Nginx directory.

## Credits and isolation

Upstream probe, download, and metadata verification helpers under `scripts/` are reused under the MIT License from `Wangnov/codex-app-mirror`. See [NOTICE](./NOTICE).

This repository never references or consumes any hosted `agentsmirror.com` or CAS IHEP mirror infrastructure. All files are served exclusively from self-hosted xygate storage.

## Layout

- `schemas/manifest.schema.json`: Version 1 public manifest contract consumed by `xygate-desktop`.
- `scripts/probe-upstream.sh`: Probes OpenAI appcasts/DMGs and Microsoft Store DisplayCatalog/FE3.
- `scripts/download-macos.sh`, `scripts/read-macos-metadata.sh`: Downloads and verifies official macOS DMGs and code signatures.
- `scripts/download-windows.ps1`, `scripts/store-link/`: Resolves, downloads, and verifies official Windows MSIX packages.
- `scripts/build-manifest.sh`, `scripts/validate-manifest.py`: Generates and validates `SHA256SUMS.txt` and `manifest.json`.
- `scripts/deploy-aliyun.sh`: Atomically publishes versioned assets and swaps `latest/manifest.json` last, pruning old versions.
- `deploy/Caddyfile.downloads`: Live Caddy route snippet used on the Aliyun host (`/opt/new-api/downloads` mounted to `/srv/download`).
- `deploy/nginx-downloads.conf`: Alternative Nginx rate-limit, concurrency, Range, cache, and optional `secure_link` template.

## Required GitHub Secrets

- `ALIYUN_HOST`: Server IP or hostname.
- `ALIYUN_USER`: Dedicated deploy user with write permission only on the downloads directory.
- `ALIYUN_SSH_KEY`: Private SSH key for the deploy user.
- `ALIYUN_SSH_PORT`: Optional SSH port (defaults to `22`).
- `ALIYUN_TARGET_DIR`: Optional target root (defaults to `/opt/new-api/downloads`).

Optional repository variables: `DOWNLOAD_BASE_URL`, `MANIFEST_URL`, `FALLBACK_BASE_URLS`, `KEEP_RELEASES`.

## Local verification

```bash
bash -n scripts/*.sh
python3 -m py_compile scripts/*.py
bash scripts/test-build-manifest.sh
bash scripts/test-deploy-aliyun.sh
```
