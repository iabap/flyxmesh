#!/usr/bin/env bash
set -euo pipefail

usage() { printf 'Usage: %s [--arch arm64|amd64] [--https-only] [output-dir]\n' "$0" >&2; exit 2; }

module_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
caller_dir="$PWD"
arch=""
output_dir=""
https_only=0
while (( $# )); do
  case "$1" in
    --arch)
      (( $# >= 2 )) || usage
      [[ "$2" == arm64 || "$2" == amd64 ]] || usage
      arch="$2"
      shift
      ;;
    --https-only) https_only=1 ;;
    -*) usage ;;
    *)
      [[ -z "$output_dir" ]] || usage
      output_dir="$1"
      ;;
  esac
  shift
done
if [[ -z "$arch" ]]; then
  case "$(uname -m)" in
    arm64|aarch64) arch=arm64 ;;
    x86_64|amd64) arch=amd64 ;;
    *) printf 'Unsupported host architecture; use --arch arm64 or --arch amd64\n' >&2; exit 2 ;;
  esac
fi

ldflags='-s -w'
if (( https_only )); then
  ldflags+=' -X main.appVariant=https-only'
else
  ldflags+=' -X main.appVariant=full'
fi
if [[ -n "${APP_VERSION:-}" ]]; then
  if [[ ! "$APP_VERSION" =~ ^[A-Za-z0-9.+-]+$ ]]; then
    printf 'Invalid APP_VERSION: %s\n' "$APP_VERSION" >&2
    exit 2
  fi
  ldflags+=" -X main.appVersion=$APP_VERSION"
fi

output_dir="${output_dir:-"$module_dir/dist"}"
mkdir -p "$output_dir"
output_dir="$(cd -- "$output_dir" && pwd)"
cd "$module_dir"
stage="$(mktemp -d "$output_dir/.pxlocal-build.XXXXXX")"
download=""
trap 'rm -rf "$stage"; if [[ -n "$download" ]]; then rm -f "$download"; fi' EXIT
contents="$stage/FlyxMesh.app/Contents"
cores="$contents/MacOS/cores"
cache="$module_dir/.cache"
mkdir -p "$contents/MacOS" "$contents/Resources"
cp icon_darwin.icns "$contents/Resources/FlyxMesh.icns"

host="$(uname -s)"
build_cgo=0
if [[ "$host" == Darwin ]]; then
  build_cgo="${CGO_ENABLED:-1}"
fi

if [[ -n "${APP_RELEASE_REPOSITORY:-}" ]]; then
  if [[ ! "$APP_RELEASE_REPOSITORY" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    printf 'Invalid APP_RELEASE_REPOSITORY: %s\n' "$APP_RELEASE_REPOSITORY" >&2
    exit 2
  fi
  ldflags+=" -X main.releaseRepository=$APP_RELEASE_REPOSITORY"
fi
if [[ -n "${APP_UPDATE_MANIFEST_URL:-}" ]]; then
  ldflags+=" -X main.updateManifestURL=$APP_UPDATE_MANIFEST_URL"
fi

executable="$stage/FlyxMesh"
GOOS=darwin GOARCH="$arch" CGO_ENABLED="$build_cgo" MACOSX_DEPLOYMENT_TARGET=12.0 go build -trimpath \
  -ldflags "$ldflags" -o "$executable" .
chmod 755 "$executable"
if [[ "$host" == Darwin ]]; then
  # Sign the executable before placing it beside the portable cores and data.
  codesign --force --sign - --identifier io.flyxmesh.client "$executable"
  codesign --verify "$executable"
fi
mv "$executable" "$contents/MacOS/FlyxMesh"

check_sha256() {
  python3 - "$1" "$2" <<'PYHASH'
import hashlib
from pathlib import Path
import sys

path = Path(sys.argv[1])
with path.open("rb") as stream:
    digest = hashlib.sha256()
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(chunk)
if digest.hexdigest() != sys.argv[2]:
    sys.exit(f"SHA-256 mismatch: {path.name}")
PYHASH
}

ensure_core_archive() {
  local repo="$1" version="$2" asset="$3" cache_name="$4" archive_sha="$5"
  mkdir -p "$cache"
  if [[ ! -f "$cache/$cache_name" ]] || ! check_sha256 "$cache/$cache_name" "$archive_sha"; then
    download="$(mktemp "$cache/.core.XXXXXX")"
    curl --fail --location --silent --show-error --retry 2 \
      "https://github.com/$repo/releases/download/$version/$asset" -o "$download"
    check_sha256 "$download" "$archive_sha"
    mv -f "$download" "$cache/$cache_name"
    download=""
  fi
}

extract_core_entry() {
  local cache_name="$1" entry="$2" destination="$3" sha="$4"
  python3 - "$cache/$cache_name" "$entry" "$destination" <<'PYEXTRACT'
import gzip
from pathlib import Path
import shutil
import sys
import tarfile
from zipfile import ZipFile

archive, entry, destination = sys.argv[1:]
with Path(destination).open("wb") as target:
    if archive.endswith(".zip"):
        with ZipFile(archive) as package, package.open(entry) as source:
            shutil.copyfileobj(source, target)
    elif archive.endswith(".tar.gz"):
        with tarfile.open(archive, "r:gz") as package:
            member = package.getmember(entry)
            if not member.isfile():
                sys.exit(f"Expected a regular file in archive: {entry}")
            with package.extractfile(member) as source:
                shutil.copyfileobj(source, target)
    else:
        with gzip.open(archive, "rb") as source:
            shutil.copyfileobj(source, target)
PYEXTRACT
  check_sha256 "$destination" "$sha"
}

install_core() {
  local target="$1" repo="$2" version="$3" asset="$4" cache_name="$5"
  local entry="$6" archive_sha="$7" binary_sha="$8" override="$9"
  local override_sha="${10:-$binary_sha}" destination="$cores/$target"
  if [[ -n "$override" ]]; then
    if [[ "$override" != /* ]]; then
      override="$caller_dir/$override"
    fi
    cp -- "$override" "$destination"
    check_sha256 "$destination" "$override_sha"
  else
    ensure_core_archive "$repo" "$version" "$asset" "$cache_name" "$archive_sha"
    extract_core_entry "$cache_name" "$entry" "$destination" "$binary_sha"
  fi
  chmod 755 "$destination"
}

name="FlyxMesh-darwin-$arch.zip"
if (( https_only )); then
  name="FlyxMesh-darwin-$arch-https-only.zip"
else
  mkdir -p "$cores"
  case "$arch" in
    arm64)
      mihomo_asset=mihomo-darwin-arm64-v1.19.34.gz
      mihomo_archive_sha=1a7a20eca63fbbaec90137717465bfde488d0db2a3a79b8fadebf9b2545b6e4c
      mihomo_binary_sha=a55a9073f9b7b1fa596a82c034d2dae3407ec34732102b6e42c5513ce3033f34
      singbox_archive_sha=51856cf9ee9fcf7878bb0aadf6ac8579474a0bbf22621aa6ad5214012ddd436b
      singbox_binary_sha=853239687e4ed26465a6358542f2119183b26b491fb798435297b10417ca470f
      xray_asset=Xray-macos-arm64-v8a.zip
      xray_archive_sha=233f0c66681cd0726f81a6b2b6ed6a5710869e312047b522e46ed53035bebd26
      xray_binary_sha=1b2d5ebe3a4c332203db24b81a052c6d6688a7f80705090f031b7416013ee1b2
      ;;
    amd64)
      mihomo_asset=mihomo-darwin-amd64-v1-v1.19.34.gz
      mihomo_archive_sha=84af3a9ffd4699e02f14b89859c58b4fc380f6a2135037c6e88e6822347ae657
      mihomo_binary_sha=210b47c022e0864c1e55aee12eeacf437d9c5d2311bc0704240feeda28be5fca
      singbox_archive_sha=f43d03b64526300b6fd2137f9981302b82d62cc2b37a60ff242c458249e833d9
      singbox_binary_sha=749b7f30819ddd80dac78b378b2fd3424b0cbab2df4067890870c5f56689ae28
      xray_asset=Xray-macos-64.zip
      xray_archive_sha=488963e676e06f5e48547f9dd38116aaca8de4234959b4272ae8f284e658dfd0
      xray_binary_sha=e0421c5877c4819f672b5bc56e553502a4e14efcc17ec88691240a5d7f52cc31
      ;;
  esac
  install_core mihomo MetaCubeX/mihomo v1.19.34 "$mihomo_asset" "$mihomo_asset" \
    "" "$mihomo_archive_sha" "$mihomo_binary_sha" "${MIHOMO_BIN:-}" "${MIHOMO_SHA256:-}"
  singbox_dir="sing-box-1.14.7-darwin-$arch"
  install_core sing-box SagerNet/sing-box v1.14.7 "$singbox_dir.tar.gz" "$singbox_dir.tar.gz" \
    "$singbox_dir/sing-box" "$singbox_archive_sha" "$singbox_binary_sha" "${SINGBOX_BIN:-}" "${SINGBOX_SHA256:-}"
  xray_version=v26.11.9
  xray_cache="$xray_version-$xray_asset"
  install_core xray XTLS/Xray-core "$xray_version" "$xray_asset" "$xray_cache" \
    xray "$xray_archive_sha" "$xray_binary_sha" "${XRAY_BIN:-}" "${XRAY_SHA256:-}"
  if [[ -n "${XRAY_BIN:-}" ]]; then
    ensure_core_archive XTLS/Xray-core "$xray_version" "$xray_asset" "$xray_cache" "$xray_archive_sha"
  fi
  extract_core_entry "$xray_cache" geosite.dat "$cores/geosite.dat" \
    daaae9760ab5e687845817967257a6e9883d42ac9c09f4b774a32bd5cb39b4d7
  extract_core_entry "$xray_cache" geoip.dat "$cores/geoip.dat" \
    283119b5c7679d3cc9a750e1b6da693ecfd42e5d5036b57f0c2d0505f76e36f4
fi

python3 - "$contents/Info.plist" "${APP_VERSION:-dev}" <<'PYPLIST'
from pathlib import Path
import plistlib
import re
import sys

version_match = re.match(r"[vV]?([0-9]+\.[0-9]+\.[0-9]+)(?:$|[-+])", sys.argv[2])
version = version_match[1] if version_match else "0.0.0"
with Path(sys.argv[1]).open("wb") as stream:
    plistlib.dump({
        "CFBundleName": "FlyxMesh",
        "CFBundleIdentifier": "io.flyxmesh.client",
        "CFBundleExecutable": "FlyxMesh",
        "CFBundleIconFile": "FlyxMesh",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": version,
        "LSMinimumSystemVersion": "12.0",
        "NSHighResolutionCapable": True,
    }, stream)
PYPLIST

python3 - "$stage" "$name" "$output_dir" <<'PYZIP'
from pathlib import Path
import shutil
import stat
import sys
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

stage = Path(sys.argv[1])
bundle = stage / "FlyxMesh.app"
package = stage / sys.argv[2]

def write_entry(archive, source, name):
    entry = ZipInfo(name.as_posix())
    entry.create_system = 3
    mode = 0o755 if source.stat().st_mode & 0o111 else 0o644
    entry.external_attr = (stat.S_IFREG | mode) << 16
    entry.compress_type = ZIP_DEFLATED
    with source.open("rb") as data, archive.open(entry, "w") as target:
        shutil.copyfileobj(data, target)

with ZipFile(package, "w", ZIP_DEFLATED) as archive:
    guide = Path("使用说明.txt")
    write_entry(archive, guide, guide)
    for source in sorted(bundle.rglob("*")):
        if source.is_file():
            write_entry(archive, source, source.relative_to(stage))
with ZipFile(package) as archive:
    if archive.testzip() is not None:
        sys.exit("Corrupt ZIP")
    for entry in archive.infolist():
        if entry.filename.endswith(("/FlyxMesh", "/mihomo", "/sing-box", "/xray")):
            if entry.create_system != 3 or (entry.external_attr >> 16) & 0o777 != 0o755:
                sys.exit(f"Incorrect file mode: {entry.filename}")

destination = Path(sys.argv[3]) / package.name
package.replace(destination)
print(destination)
PYZIP
