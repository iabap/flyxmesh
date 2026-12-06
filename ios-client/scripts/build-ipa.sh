#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: build-ipa.sh [--version vX.Y.Z] [--build-number N] [--https-only]
                    [--skip-libbox-build] [--output-dir DIR]

Build an unsigned Release IPA for iOS devices. The default build includes Libbox.
Defaults: version v1.0.0, build number 1, output directory ios-client/dist.
EOF
}

fail() {
    printf 'build-ipa: %s\n' "$*" >&2
    exit 1
}

ios_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
version=v1.0.0
build_number=1
https_only=false
skip_libbox_build=false
output_dir="$ios_dir/dist"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version|--build-number|--output-dir)
            [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || fail "$1 requires a value"
            case "$1" in
                --version) version="$2" ;;
                --build-number) build_number="$2" ;;
                --output-dir) output_dir="$2" ;;
            esac
            shift 2
            ;;
        --https-only) https_only=true; shift ;;
        --skip-libbox-build) skip_libbox_build=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) fail "Unknown option: $1" ;;
    esac
done

[[ "$version" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || fail 'Expected --version vX.Y.Z'
[[ "$build_number" =~ ^[0-9]+$ ]] || fail 'Expected an integer for --build-number'

package_dir="$ios_dir/Packages/FlyxMeshKit"
libbox=""
suffix=""
if [[ "$https_only" == true ]]; then
    suffix="-https-only"
else
    for candidate in "$package_dir/Libbox.xcframework" "$package_dir/build/Libbox.xcframework"; do
        if [[ -f "$candidate/Info.plist" ]]; then
            libbox="$candidate"
            break
        fi
    done
    if [[ -z "$libbox" ]]; then
        [[ "$skip_libbox_build" == false ]] || fail 'Libbox.xcframework is missing. Run scripts/build-libbox.sh or use --https-only.'
        libbox="$package_dir/Libbox.xcframework"
        bash "$ios_dir/scripts/build-libbox.sh" "$libbox"
        [[ -f "$libbox/Info.plist" ]] || fail 'Libbox build did not produce an XCFramework'
    fi
fi

stage="$(mktemp -d "${TMPDIR:-/tmp}/flyxmesh-ipa.XXXXXXXX")"
output_stage=""
cleanup() {
    rm -rf -- "$stage"
    if [[ -n "$output_stage" ]]; then rm -rf -- "$output_stage"; fi
}
trap cleanup EXIT

# Stage the sources and the generator's icon input so the build has its own
# project and SwiftPM graph, even when the checkout has a Libbox framework.
build_dir="$stage/ios-client"
build_package="$build_dir/Packages/FlyxMeshKit"
mkdir -p "$build_package" "$build_dir/scripts" "$stage/pxlocal-client/web" "$stage/linkmaps"
ditto "$ios_dir/App" "$build_dir/App"
ditto "$ios_dir/TunnelExtension" "$build_dir/TunnelExtension"
ditto "$package_dir/Sources" "$build_package/Sources"
ditto "$package_dir/Tests" "$build_package/Tests"
cp "$package_dir/Package.swift" "$build_package/"
cp "$ios_dir/scripts/generate-xcodeproj.py" "$build_dir/scripts/"
cp "$ios_dir/../pxlocal-client/web/brand.svg" "$stage/pxlocal-client/web/"
if [[ -n "$libbox" ]]; then
    ditto "$libbox" "$build_package/Libbox.xcframework"
fi

APP_VERSION="${version#v}" APP_BUILD_NUMBER="$build_number" python3 "$build_dir/scripts/generate-xcodeproj.py"
xcodebuild -project "$build_dir/FlyxMesh.xcodeproj" -scheme FlyxMesh -configuration Release \
    -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath "$stage/derivedData" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" \
    LD_GENERATE_MAP_FILE=YES "LD_MAP_FILE_PATH=$stage/linkmaps/\$(TARGET_NAME)-\$(CURRENT_ARCH).txt" build

app="$stage/Payload/FlyxMesh.app"
tunnel="$app/PlugIns/FlyxMeshTunnel.appex"
product="$stage/derivedData/Build/Products/Release-iphoneos/FlyxMesh.app"
[[ -d "$product" ]] || fail 'Release build did not produce FlyxMesh.app'
ditto "$product" "$app"
find "$app" -depth \( -name _CodeSignature -o -name embedded.mobileprovision -o -name .DS_Store \) -exec rm -rf {} +

# Xcode may emit an unused stub Libbox.framework when statically linking the XCFramework.
# Drop it if neither executable dynamically links it so sideload signers have fewer bundles to re-sign.
if [[ -d "$app/Frameworks/Libbox.framework" ]] &&
   ! xcrun otool -L "$app/FlyxMesh" "$tunnel/FlyxMeshTunnel" | grep -q "Libbox.framework"; then
    rm -rf "$app/Frameworks/Libbox.framework"
    rmdir "$app/Frameworks" 2>/dev/null || true
fi

verify_bundle() {
    local bundle="$1" name="$2" executable info archs platform link_map
    executable="$bundle/$name"
    info="$bundle/Info.plist"
    [[ -x "$executable" ]] || fail "Missing executable: $executable"
    archs="$(xcrun lipo -archs "$executable")"
    [[ " $archs " == *" arm64 "* && "$archs" != *x86_64* ]] || fail "Unexpected architectures for $name: $archs"
    platform="$(xcrun vtool -arch arm64 -show-build "$executable")"
    grep -Eq '^[[:space:]]*platform[[:space:]]+IOS[[:space:]]*$' <<< "$platform" || fail "$name is not an iOS device binary"
    [[ -f "$info" ]] || fail "Missing Info.plist: $info"
    [[ "$(plutil -extract CFBundleShortVersionString raw -o - "$info")" == "${version#v}" &&
       "$(plutil -extract CFBundleVersion raw -o - "$info")" == "$build_number" ]] || fail "Version mismatch in $info"

    if [[ "$https_only" == false ]]; then
        link_map="$stage/linkmaps/$name-arm64.txt"
        if ! { [[ -f "$link_map" ]] && sed '/^# Dead Stripped Symbols:/,$d' "$link_map" |
            grep -E '[[:space:]]_LibboxSetup$' >/dev/null; }; then
            fail "Libbox was not statically linked into $name"
        fi
    fi

    # Some toolchains add a linker signature even with Xcode signing disabled.
    if codesign -d "$executable" >/dev/null 2>&1; then
        codesign --remove-signature "$executable"
    fi
}
verify_bundle "$app" FlyxMesh
verify_bundle "$tunnel" FlyxMeshTunnel

mkdir -p -- "$output_dir"
output_dir="$(cd -- "$output_dir" && pwd)"
output_stage="$(mktemp -d "$output_dir/.flyxmesh-ipa.XXXXXXXX")"
ipa="FlyxMesh-ios-$version$suffix.ipa"
(cd "$stage" && zip -q -r -y -9 "$output_stage/$ipa" Payload)

# Serialize publication so concurrent builds in one directory share a valid checksum list.
python3 - "$output_stage/$ipa" "$output_dir" <<'PY'
import fcntl
import hashlib
import os
from pathlib import Path
import sys

staged, output = map(Path, sys.argv[1:])
destination = output / staged.name
checksum_file = staged.with_name("SHA256SUMS.txt")

directory = os.open(output, os.O_RDONLY)
try:
    fcntl.flock(directory, fcntl.LOCK_EX)
    archives = {archive.name: archive for archive in output.glob("FlyxMesh-ios-*.ipa")}
    archives[staged.name] = staged
    checksums = {}
    with checksum_file.open("w", encoding="utf-8") as manifest:
        for name, archive in sorted(archives.items()):
            digest = hashlib.sha256()
            with archive.open("rb") as source:
                for chunk in iter(lambda: source.read(1024 * 1024), b""):
                    digest.update(chunk)
            checksums[name] = digest.hexdigest()
            manifest.write(f"{checksums[name]}  {name}\n")
    staged.replace(destination)
    checksum_file.replace(output / checksum_file.name)
    print(f"IPA: {destination}")
    print(f"{checksums[staged.name]}  {destination}")
finally:
    os.close(directory)
PY
