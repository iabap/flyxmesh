#!/usr/bin/env python3
"""Generate unified updates.json and iOS altstore-source.json from GitHub Releases.

Usage:
    python3 scripts/publish-update-manifest.py --output-dir /tmp/flyx-manifest
    python3 scripts/publish-update-manifest.py --publish
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import urllib.request

DEFAULT_REPO = "iabap/flyxmesh"
MANIFEST_TAG = "updates-manifest"
SEMVER_RE = re.compile(r"^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$")


def run_gh(*args: str) -> str:
    proc = subprocess.run(["gh", *args], check=True, capture_output=True, text=True)
    return proc.stdout


def semver_key(version: str) -> tuple[int, int, int, int, str]:
    match = SEMVER_RE.match(version.strip())
    if not match:
        return (-1, -1, -1, -1, "")
    major, minor, patch = int(match.group(1)), int(match.group(2)), int(match.group(3))
    pre = match.group(4) or ""
    # Stable release sorts after prerelease of the same version.
    return (major, minor, patch, 1 if not pre else 0, pre)


def fetch_asset_text(repo: str, asset_id: int) -> str:
    return run_gh("api", "-H", "Accept: application/octet-stream", f"repos/{repo}/releases/assets/{asset_id}")


def parse_sha256sums(text: str) -> dict[str, str]:
    sums: dict[str, str] = {}
    for line in text.splitlines():
        parts = line.strip().split()
        if len(parts) >= 2 and re.fullmatch(r"[0-9a-fA-F]{64}", parts[0]):
            filename = parts[-1].lstrip("*")
            sums[filename] = parts[0].lower()
    return sums


def fetch_releases(repo: str) -> list[dict]:
    raw = run_gh("api", f"repos/{repo}/releases?per_page=100")
    return json.loads(raw)


def select_latest(releases: list[dict], prefix: str) -> dict | None:
    candidates: list[tuple[tuple[int, int, int, int, str], dict]] = []
    for rel in releases:
        if rel.get("draft") or rel.get("prerelease"):
            continue
        tag = rel.get("tag_name", "")
        if not tag.startswith(prefix):
            continue
        ver = tag[len(prefix) :]
        if not SEMVER_RE.match(ver):
            continue
        candidates.append((semver_key(ver), rel))
    if not candidates:
        return None
    candidates.sort(key=lambda item: item[0], reverse=True)
    return candidates[0][1]


def extract_assets(repo: str, rel: dict, mapping: dict[str, str]) -> dict[str, dict]:
    by_name = {a["name"]: a for a in rel.get("assets", [])}
    sums: dict[str, str] = {}
    if "SHA256SUMS.txt" in by_name:
        sums = parse_sha256sums(fetch_asset_text(repo, by_name["SHA256SUMS.txt"]["id"]))
    result: dict[str, dict] = {}
    for key, filename in mapping.items():
        asset = by_name.get(filename)
        if not asset:
            continue
        result[key] = {
            "name": filename,
            "url": asset["browser_download_url"],
            "sha256": sums.get(filename, ""),
            "size": asset.get("size", 0),
        }
    return result


def build_manifest(
    repo: str,
    releases: list[dict],
    android_version_code: int | None = None,
    ios_build_number: int | None = None,
) -> tuple[dict, dict]:
    manifest_base = f"https://github.com/{repo}/releases/download/{MANIFEST_TAG}"
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    manifest: dict = {
        "schema": 1,
        "generated_at": now,
        "repository": repo,
    }

    desktop_rel = select_latest(releases, "client-")
    if desktop_rel:
        version = desktop_rel["tag_name"].removeprefix("client-")
        manifest["desktop"] = {
            "version": version,
            "tag": desktop_rel["tag_name"],
            "published_at": desktop_rel.get("published_at", ""),
            "release_url": desktop_rel.get("html_url", ""),
            "notes": (desktop_rel.get("body") or "").strip(),
            "assets": extract_assets(
                repo,
                desktop_rel,
                {
                    "windows-amd64": "FlyxMesh-windows-amd64.zip",
                    "windows-amd64-https-only": "FlyxMesh-windows-amd64-https-only.zip",
                    "darwin-arm64": "FlyxMesh-darwin-arm64.zip",
                    "darwin-arm64-https-only": "FlyxMesh-darwin-arm64-https-only.zip",
                    "darwin-amd64": "FlyxMesh-darwin-amd64.zip",
                    "darwin-amd64-https-only": "FlyxMesh-darwin-amd64-https-only.zip",
                },
            ),
        }

    android_rel = select_latest(releases, "android-")
    if android_rel:
        version = android_rel["tag_name"].removeprefix("android-")
        android_entry: dict = {
            "version": version,
            "tag": android_rel["tag_name"],
            "published_at": android_rel.get("published_at", ""),
            "release_url": android_rel.get("html_url", ""),
            "notes": (android_rel.get("body") or "").strip(),
            "assets": extract_assets(
                repo,
                android_rel,
                {
                    "arm64": f"FlyxMesh-android-{version}-arm64.apk",
                    "universal": f"FlyxMesh-android-{version}-universal.apk",
                    "https-only": f"FlyxMesh-android-{version}-https-only.apk",
                },
            ),
        }
        if android_version_code is not None:
            android_entry["version_code"] = android_version_code
        manifest["android"] = android_entry

    ios_rel = select_latest(releases, "ios-")
    altstore_versions: list[dict] = []
    if ios_rel:
        version = ios_rel["tag_name"].removeprefix("ios-")
        ios_entry: dict = {
            "version": version,
            "tag": ios_rel["tag_name"],
            "published_at": ios_rel.get("published_at", ""),
            "release_url": ios_rel.get("html_url", ""),
            "notes": (ios_rel.get("body") or "").strip(),
            "altstore_source_url": f"{manifest_base}/altstore-source.json",
            "assets": extract_assets(
                repo,
                ios_rel,
                {
                    "full": f"FlyxMesh-ios-{version}.ipa",
                    "https-only": f"FlyxMesh-ios-{version}-https-only.ipa",
                },
            ),
        }
        if ios_build_number is not None:
            ios_entry["build_number"] = ios_build_number
        manifest["ios"] = ios_entry

    # Build AltStore / SideStore v2 source containing up to 8 recent iOS releases.
    ios_releases = [
        (semver_key(rel["tag_name"].removeprefix("ios-")), rel)
        for rel in releases
        if not rel.get("draft")
        and not rel.get("prerelease")
        and rel.get("tag_name", "").startswith("ios-")
        and SEMVER_RE.match(rel["tag_name"].removeprefix("ios-"))
    ]
    ios_releases.sort(key=lambda item: item[0], reverse=True)
    for _, rel in ios_releases[:8]:
        ver_raw = rel["tag_name"].removeprefix("ios-")
        ver_clean = ver_raw.lstrip("vV")
        full_name = f"FlyxMesh-ios-{ver_raw}.ipa"
        asset = next((a for a in rel.get("assets", []) if a["name"] == full_name), None)
        if not asset:
            continue
        altstore_versions.append(
            {
                "version": ver_clean,
                "date": rel.get("published_at", now),
                "localizedDescription": (rel.get("body") or f"FlyxMesh iOS {ver_raw}").strip(),
                "downloadURL": asset["browser_download_url"],
                "size": asset.get("size", 0),
                "minOSVersion": "17.0",
            }
        )

    altstore = {
        "name": "FlyxMesh",
        "subtitle": "FlyxMesh iOS 官方更新源",
        "description": "FlyxMesh 多内核代理客户端（支持 HTTPS / Mihomo / sing-box / Xray）",
        "identifier": "io.flyxmesh.source",
        "sourceURL": f"{manifest_base}/altstore-source.json",
        "website": f"https://github.com/{repo}",
        "tintColor": "#2563EB",
        "apps": [
            {
                "name": "FlyxMesh",
                "bundleIdentifier": "io.flyxmesh.ios",
                "developerName": "FlyxMesh",
                "subtitle": "多内核网络代理客户端",
                "localizedDescription": "支持原生 HTTPS、Mihomo、sing-box 与 Xray 四内核，内置策略组、连通检测与分流规则。",
                "iconURL": f"https://raw.githubusercontent.com/{repo}/main/ios-client/App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png",
                "tintColor": "#2563EB",
                "category": "utilities",
                "versions": altstore_versions,
                "appPermissions": {
                    "entitlements": [
                        "com.apple.developer.networking.networkextension",
                        "com.apple.security.application-groups",
                    ],
                    "privacy": {
                        "NSCameraUsageDescription": "用于扫描节点与订阅二维码",
                    },
                },
            }
        ],
        "news": [],
    }
    return manifest, altstore


def publish_release(repo: str, manifest_path: Path, altstore_path: Path) -> None:
    check = subprocess.run(
        ["gh", "release", "view", MANIFEST_TAG, "--repo", repo],
        capture_output=True,
        text=True,
    )
    if check.returncode != 0:
        run_gh(
            "release",
            "create",
            MANIFEST_TAG,
            "--repo",
            repo,
            "--target",
            "main",
            "--latest=false",
            "--title",
            "FlyxMesh Update Manifest",
            "--notes",
            "自动维护的四端更新清单（`updates.json`）与 iOS AltStore / SideStore 订阅源（`altstore-source.json`）。",
            str(manifest_path),
            str(altstore_path),
        )
    else:
        run_gh(
            "release",
            "upload",
            MANIFEST_TAG,
            "--repo",
            repo,
            "--clobber",
            str(manifest_path),
            str(altstore_path),
        )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=DEFAULT_REPO, help="GitHub repository (owner/name)")
    parser.add_argument("--output-dir", type=Path, help="Directory to write updates.json and altstore-source.json")
    parser.add_argument("--android-version-code", type=int, help="Optional Android versionCode for latest release")
    parser.add_argument("--ios-build-number", type=int, help="Optional iOS CFBundleVersion for latest release")
    parser.add_argument("--publish", action="store_true", help=f"Upload manifests to rolling release tag {MANIFEST_TAG}")
    args = parser.parse_args()

    releases = fetch_releases(args.repo)
    manifest, altstore = build_manifest(
        args.repo,
        releases,
        android_version_code=args.android_version_code,
        ios_build_number=args.ios_build_number,
    )

    if args.output_dir:
        out_dir = args.output_dir
        out_dir.mkdir(parents=True, exist_ok=True)
        cleanup = None
    else:
        cleanup = tempfile.TemporaryDirectory(prefix="flyx-manifest-")
        out_dir = Path(cleanup.name)

    try:
        manifest_path = out_dir / "updates.json"
        altstore_path = out_dir / "altstore-source.json"
        manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        altstore_path.write_text(json.dumps(altstore, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(f"Generated {manifest_path} and {altstore_path}")
        if args.publish:
            publish_release(args.repo, manifest_path, altstore_path)
            print(f"Published to https://github.com/{args.repo}/releases/tag/{MANIFEST_TAG}")
    finally:
        if cleanup is not None:
            cleanup.cleanup()
    return 0


if __name__ == "__main__":
    sys.exit(main())
