#!/usr/bin/env bash
set -euo pipefail

module_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
output_dir=""
https_only=0
for arg in "$@"; do
  case "$arg" in
    --https-only) https_only=1 ;;
    -*) printf 'Unknown option: %s\n' "$arg" >&2; exit 2 ;;
    *)
      if [[ -n "$output_dir" ]]; then
        printf 'Usage: %s [--https-only] [output-dir]\n' "$0" >&2
        exit 2
      fi
      output_dir="$arg"
      ;;
  esac
done

caller_dir="$PWD"
cd "$module_dir"
output_dir="${output_dir:-"$module_dir/dist"}"
mkdir -p "$output_dir"
output_dir="$(cd -- "$output_dir" && pwd)"
stage="$(mktemp -d "$output_dir/.pxlocal-build.XXXXXX")"
download=""
trap 'rm -rf "$stage"; if [[ -n "$download" ]]; then rm -f "$download"; fi' EXIT

ldflags='-s -w -H=windowsgui'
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

GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -trimpath \
  -ldflags "$ldflags" -o "$stage/FlyxMesh.exe" .
chmod 755 "$stage/FlyxMesh.exe"

name="FlyxMesh-windows-amd64.zip"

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
  local target="$1" repo="$2" version="$3" asset="$4" cache_name="$5" archive_sha="$6"
  local cache="$module_dir/.cache"
  mkdir -p "$cache"
  if [[ ! -f "$cache/$cache_name" ]] || ! check_sha256 "$cache/$cache_name" "$archive_sha"; then
    download="$(mktemp "$cache/.$target.XXXXXX")"
    curl --fail --location --silent --show-error --retry 2 \
      "https://github.com/$repo/releases/download/$version/$asset" -o "$download"
    check_sha256 "$download" "$archive_sha"
    mv -f "$download" "$cache/$cache_name"
    download=""
  fi
}

extract_core_entry() {
  local cache_name="$1" entry="$2" destination="$3" sha="$4"
  python3 - "$module_dir/.cache/$cache_name" "$destination" "$entry" <<'PYUNZIP'
from pathlib import Path
import shutil
import sys
from zipfile import ZipFile

with ZipFile(sys.argv[1]) as archive, archive.open(sys.argv[3]) as source:
    with Path(sys.argv[2]).open("wb") as target:
        shutil.copyfileobj(source, target)
PYUNZIP
  check_sha256 "$destination" "$sha"
}

install_core() {
  local target="$1" repo="$2" version="$3" asset="$4" cache_name="$5"
  local entry="$6" archive_sha="$7" binary_sha="$8" override="$9"
  local override_sha="${10:-$binary_sha}"
  local destination="$stage/cores/$target.exe"
  if [[ -n "$override" ]]; then
    if [[ "$override" != /* ]]; then
      override="$caller_dir/$override"
    fi
    cp -- "$override" "$destination"
    check_sha256 "$destination" "$override_sha"
  else
    ensure_core_archive "$target" "$repo" "$version" "$asset" "$cache_name" "$archive_sha"
    extract_core_entry "$cache_name" "$entry" "$destination" "$binary_sha"
  fi
  chmod 755 "$destination"
}

if (( https_only )); then
  name="FlyxMesh-windows-amd64-https-only.zip"
else
  mkdir -p "$stage/cores"
  install_core mihomo MetaCubeX/mihomo v1.19.34 \
    mihomo-windows-amd64-compatible-v1.19.34.zip mihomo-windows-amd64-compatible-v1.19.34.zip \
    mihomo-windows-amd64-compatible.exe \
    cd6738d4648cc1a5f48049a1343b697ab510889d648f045c5c780fc1ab443a79 \
    5a0231811a80b27477ebdee15684b41946d01afbd2114534e9a4b256125ca147 "${MIHOMO_BIN:-}" "${MIHOMO_SHA256:-}"
  install_core sing-box SagerNet/sing-box v1.14.7 \
    sing-box-1.14.7-windows-amd64.zip sing-box-1.14.7-windows-amd64.zip \
    sing-box-1.14.7-windows-amd64/sing-box.exe \
    61b1041bf371c8c275fca15987419110a1a4f4fae3221d89b40c6b4b84cb9924 \
    314ef85ceff7a847c8c44d99cbfabfb906b1c00e227655ad38b1dbbb2aa563a3 "${SINGBOX_BIN:-}" "${SINGBOX_SHA256:-}"
  xray_version=v26.11.9
  xray_cache="Xray-$xray_version-windows-64.zip"
  xray_archive_sha=1262522266337b824f07beb8e1375786b437683b3890105469088f8e17e0a69d
  install_core xray XTLS/Xray-core "$xray_version" \
    Xray-windows-64.zip "$xray_cache" xray.exe "$xray_archive_sha" \
    1ca7a2cf61ba2c5d20b21a80d405b57933939751081cb289f07bd8ddf7cc3185 "${XRAY_BIN:-}" "${XRAY_SHA256:-}"
  if [[ -n "${XRAY_BIN:-}" ]]; then
    ensure_core_archive xray XTLS/Xray-core "$xray_version" Xray-windows-64.zip "$xray_cache" "$xray_archive_sha"
  fi
  extract_core_entry "$xray_cache" geosite.dat "$stage/cores/geosite.dat" \
    daaae9760ab5e687845817967257a6e9883d42ac9c09f4b774a32bd5cb39b4d7
  extract_core_entry "$xray_cache" geoip.dat "$stage/cores/geoip.dat" \
    283119b5c7679d3cc9a750e1b6da693ecfd42e5d5036b57f0c2d0505f76e36f4
fi

python3 - "$stage" "$name" "$https_only" "$output_dir" <<'PYZIP'
from pathlib import Path
import sys
from zipfile import ZIP_DEFLATED, ZipFile

stage = Path(sys.argv[1])
package = stage / sys.argv[2]
files = {"FlyxMesh.exe": stage / "FlyxMesh.exe", "使用说明.txt": Path("使用说明.txt")}
if sys.argv[3] == "0":
    for entry in ("mihomo.exe", "sing-box.exe", "xray.exe", "geosite.dat", "geoip.dat"):
        name = f"cores/{entry}"
        files[name] = stage / name
with ZipFile(package, "w", ZIP_DEFLATED, compresslevel=6) as archive:
    for name, source in files.items():
        archive.write(source, name)
with ZipFile(package) as archive:
    if archive.namelist() != list(files) or archive.testzip() is not None:
        sys.exit("Unexpected ZIP entries or corrupt files")

destination = Path(sys.argv[4]) / package.name
existing_names = {path.name for path in destination.parent.iterdir()}
previous = stage / "previous.zip"
# On a case-insensitive filesystem, rename the uppercase entry out of the
# way first so the published entry receives the desired capitalization.
if package.name not in existing_names and destination.is_file():
    destination.rename(previous)
try:
    package.replace(destination)
except OSError:
    if previous.exists():
        previous.rename(destination)
    raise
legacy_names = {
    "FLYXMESH-windows-amd64.zip", "FLYXMESH-windows-amd64-https-only.zip",
    "PxLocal-windows-amd64.zip", "PxLocal-windows-amd64-https-only.zip",
}
for path in sorted(destination.parent.iterdir()):
    if path.name in legacy_names:
        print(f"旧版压缩包仍在目录中，请使用新包：{path.name}", file=sys.stderr)
print(destination)
PYZIP
