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

mihomo_bin="${MIHOMO_BIN:-}"
if [[ -n "$mihomo_bin" && "$mihomo_bin" != /* ]]; then
  mihomo_bin="$PWD/$mihomo_bin"
fi
cd "$module_dir"
output_dir="${output_dir:-"$module_dir/dist"}"
mkdir -p "$output_dir"
output_dir="$(cd -- "$output_dir" && pwd)"
stage="$(mktemp -d "$output_dir/.pxlocal-build.XXXXXX")"
download=""
trap 'rm -rf "$stage"; if [[ -n "$download" ]]; then rm -f "$download"; fi' EXIT

GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -trimpath \
  -ldflags '-s -w -H=windowsgui' -o "$stage/FLYXMESH.exe" .

version="v1.19.34"
asset="mihomo-windows-amd64-compatible-$version.zip"
archive_sha="cd6738d4648cc1a5f48049a1343b697ab510889d648f045c5c780fc1ab443a79"
binary_sha="5a0231811a80b27477ebdee15684b41946d01afbd2114534e9a4b256125ca147"
name="FLYXMESH-windows-amd64.zip"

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

if (( https_only )); then
  name="FLYXMESH-windows-amd64-https-only.zip"
else
  mkdir -p "$stage/cores"
  if [[ -n "$mihomo_bin" ]]; then
    cp -- "$mihomo_bin" "$stage/cores/mihomo.exe"
  else
    cache="$module_dir/.cache"
    mkdir -p "$cache"
    if [[ ! -f "$cache/$asset" ]] || ! check_sha256 "$cache/$asset" "$archive_sha"; then
      download="$(mktemp "$cache/.mihomo.XXXXXX")"
      curl --fail --location --silent --show-error --retry 2 \
        "https://github.com/MetaCubeX/mihomo/releases/download/$version/$asset" -o "$download"
      check_sha256 "$download" "$archive_sha"
      mv -f "$download" "$cache/$asset"
      download=""
    fi
    python3 - "$cache/$asset" "$stage/cores/mihomo.exe" <<'PYUNZIP'
from pathlib import Path
import shutil
import sys
from zipfile import ZipFile

with ZipFile(sys.argv[1]) as archive, archive.open("mihomo-windows-amd64-compatible.exe") as binary:
    with Path(sys.argv[2]).open("wb") as target:
        shutil.copyfileobj(binary, target)
PYUNZIP
  fi
  check_sha256 "$stage/cores/mihomo.exe" "$binary_sha"
fi

python3 - "$stage" "$name" "$https_only" <<'PYZIP'
from pathlib import Path
import sys
from zipfile import ZIP_DEFLATED, ZipFile

stage = Path(sys.argv[1])
package = stage / sys.argv[2]
files = {"FLYXMESH.exe": stage / "FLYXMESH.exe", "使用说明.txt": Path("使用说明.txt")}
if sys.argv[3] == "0":
    files["cores/mihomo.exe"] = stage / "cores/mihomo.exe"
with ZipFile(package, "w", ZIP_DEFLATED, compresslevel=6) as archive:
    for name, source in files.items():
        archive.write(source, name)
with ZipFile(package) as archive:
    if archive.namelist() != list(files) or archive.testzip() is not None:
        sys.exit("Unexpected ZIP entries or corrupt files")
PYZIP
mv -f "$stage/$name" "$output_dir/$name"
printf '%s\n' "$output_dir/$name"
