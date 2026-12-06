#!/usr/bin/env bash
set -euo pipefail

version=v1.14.7
gomobile_version=v0.1.13
ios_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
destination="${1:-$ios_dir/Packages/FlyxMeshKit/Libbox.xcframework}"
mkdir -p "$(dirname "$destination")"
destination="$(cd "$(dirname "$destination")" && pwd)/$(basename "$destination")"
work="$(mktemp -d "${TMPDIR:-/tmp}/flyxmesh-libbox.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT

xcrun --sdk iphoneos --show-sdk-path >/dev/null
xcrun --sdk iphonesimulator --show-sdk-path >/dev/null
git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$version" https://github.com/SagerNet/sing-box.git "$work/sing-box"
export GOMODCACHE="$(go env GOMODCACHE)"
export GOPATH="$work/go"
export GOBIN="$GOPATH/bin"
export PATH="$GOBIN:$PATH"
cd "$work/sing-box"
go install "github.com/sagernet/gomobile/cmd/gomobile@$gomobile_version"
go install "github.com/sagernet/gomobile/cmd/gobind@$gomobile_version"
gomobile init
# Keep the Apple proxy/TUN build small. In particular the upstream Chromium
# (Naive) option brings UIApplication background tasks into the extension.
gomobile bind -target ios,iossimulator -libname=box -iosversion=17.0 \
    -tags-not-macos=with_low_memory -trimpath -buildvcs=false \
    -tags with_gvisor,with_quic,with_wireguard,with_utls,with_clash_api,with_dhcp,grpcnotrace \
    -ldflags "-X github.com/sagernet/sing-box/constant.Version=${version#v} -s -w" \
    ./experimental/libbox

# Gomobile emits versioned frameworks. iOS expects a shallow framework bundle.
# Match NSObject's initializer declaration for Xcode 27's Clang importer.
python3 - Libbox.xcframework "$version" <<'PYBUILD'
import pathlib
import plistlib
import shutil
import sys

root = pathlib.Path(sys.argv[1])
manifest = root / "Info.plist"
metadata = plistlib.loads(manifest.read_bytes())
for library in metadata["AvailableLibraries"]:
    framework = root / library["LibraryIdentifier"] / library["LibraryPath"]
    versioned = framework / "Versions/A"
    for name in ("Headers", "Modules", "Libbox"):
        (framework / name).unlink()
        (versioned / name).rename(framework / name)
    (framework / "Resources").unlink()
    shutil.rmtree(framework / "Versions")
    library["BinaryPath"] = "Libbox.framework/Libbox"
    info = {
        "CFBundleExecutable": "Libbox",
        "CFBundleIdentifier": "io.flyxmesh.libbox",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "Libbox",
        "CFBundlePackageType": "FMWK",
        "CFBundleShortVersionString": sys.argv[2].removeprefix("v"),
        "CFBundleVersion": "1",
        "MinimumOSVersion": "17.0",
    }
    (framework / "Info.plist").write_bytes(plistlib.dumps(info))
    header = framework / "Headers/Libbox.objc.h"
    text = header.read_text()
    patched = text.replace("- (nullable instancetype)init;", "- (nonnull instancetype)init;")
    if patched != text:
        header.write_text(patched)

manifest.write_bytes(plistlib.dumps(metadata))
PYBUILD

test -f Libbox.xcframework/Info.plist
stage="$(mktemp -d "$(dirname "$destination")/.libbox.XXXXXXXX")"
trap 'rm -rf "$work" "$stage"' EXIT
ditto Libbox.xcframework "$stage/Libbox.xcframework"
if [[ -e "$destination" ]]; then
    mv "$destination" "$stage/previous.xcframework"
fi
if ! mv "$stage/Libbox.xcframework" "$destination"; then
    if [[ -e "$stage/previous.xcframework" ]]; then
        mv "$stage/previous.xcframework" "$destination"
    fi
    exit 1
fi
printf '%s\n' "$destination"
