#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: build-ipa.sh [--version vX.Y.Z] [--build-number N] [--https-only]
                    [--skip-core-build | --skip-libbox-build] [--output-dir DIR]

Build an unsigned Release IPA for iOS devices. The default build includes FlyxCore (Mihomo, sing-box and Xray).
Defaults: version v1.2.0, build number 1, output directory ios-client/dist.
EOF
}

fail() {
    printf 'build-ipa: %s\n' "$*" >&2
    exit 1
}

ios_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
version=v1.2.0
build_number=1
https_only=false
skip_core_build=false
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
        --skip-core-build|--skip-libbox-build) skip_core_build=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) fail "Unknown option: $1" ;;
    esac
done

[[ "$version" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || fail 'Expected --version vX.Y.Z'
[[ "$build_number" =~ ^[0-9]+$ ]] || fail 'Expected an integer for --build-number'

package_dir="$ios_dir/Packages/FlyxMeshKit"
core_framework=""
suffix=""
if [[ "$https_only" == true ]]; then
    suffix="-https-only"
else
    for candidate in "$package_dir/FlyxCore.xcframework" "$package_dir/build/FlyxCore.xcframework"; do
        if [[ -f "$candidate/Info.plist" ]] &&
            grep -Fq FlyxxrayReadTraffic "$candidate/ios-arm64/FlyxCore.framework/Headers/Flyxxray.objc.h" 2>/dev/null; then
            core_framework="$candidate"
            break
        fi
    done
    if [[ -z "$core_framework" ]]; then
        [[ "$skip_core_build" == false ]] || fail 'FlyxCore.xcframework is missing or outdated. Run scripts/build-flyxcore.sh or use --https-only.'
        core_framework="$package_dir/FlyxCore.xcframework"
        bash "$ios_dir/scripts/build-flyxcore.sh" "$core_framework"
        [[ -f "$core_framework/Info.plist" ]] || fail 'FlyxCore build did not produce an XCFramework'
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
# project and SwiftPM graph, even when the checkout has a FlyxCore or Libbox framework.
build_dir="$stage/ios-client"
build_package="$build_dir/Packages/FlyxMeshKit"
mkdir -p "$build_package" "$build_dir/scripts" "$stage/pxlocal-client/web" "$stage/linkmaps"
ditto "$ios_dir/App" "$build_dir/App"
ditto "$ios_dir/TunnelExtension" "$build_dir/TunnelExtension"
ditto "$ios_dir/WidgetExtension" "$build_dir/WidgetExtension"
ditto "$package_dir/Sources" "$build_package/Sources"
ditto "$package_dir/Tests" "$build_package/Tests"
cp "$package_dir/Package.swift" "$build_package/"
cp "$ios_dir/scripts/generate-xcodeproj.py" "$build_dir/scripts/"
cp "$ios_dir/../pxlocal-client/web/brand.svg" "$stage/pxlocal-client/web/"
if [[ -n "$core_framework" ]]; then
    ditto "$core_framework" "$build_package/FlyxCore.xcframework"
fi

APP_VERSION="${version#v}" APP_BUILD_NUMBER="$build_number" python3 "$build_dir/scripts/generate-xcodeproj.py"
resolution_options=()
if [[ -f "$package_dir/Package.resolved" ]]; then
    cp "$package_dir/Package.resolved" "$build_package/"
    xcode_swiftpm="$build_dir/FlyxMesh.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"
    mkdir -p "$xcode_swiftpm"
    cp "$package_dir/Package.resolved" "$xcode_swiftpm/"
    resolution_options=(-onlyUsePackageVersionsFromResolvedFile)
fi
xcodebuild -project "$build_dir/FlyxMesh.xcodeproj" -scheme FlyxMesh -configuration Release \
    -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath "$stage/derivedData" \
    ${resolution_options[@]+"${resolution_options[@]}"} \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" \
    LD_GENERATE_MAP_FILE=YES "LD_MAP_FILE_PATH=$stage/linkmaps/\$(TARGET_NAME)-\$(CURRENT_ARCH).txt" build

app="$stage/Payload/FlyxMesh.app"
tunnel="$app/PlugIns/FlyxMeshTunnel.appex"
widget="$app/PlugIns/FlyxMeshWidget.appex"
product="$stage/derivedData/Build/Products/Release-iphoneos/FlyxMesh.app"
[[ -d "$product" ]] || fail 'Release build did not produce FlyxMesh.app'
ditto "$product" "$app"
find "$app" -depth \( -name _CodeSignature -o -name embedded.mobileprovision -o -name .DS_Store \) -exec rm -rf {} +

verify_bundle() {
    local bundle="$1" name="$2" executable info archs platform
    executable="$bundle/$name"
    info="$bundle/Info.plist"
    [[ -x "$executable" ]] || fail "Missing executable: $executable"
    archs="$(xcrun lipo -archs "$executable")"
    [[ "$archs" == arm64 ]] || fail "Unexpected architectures for $name: $archs"
    platform="$(xcrun vtool -arch arm64 -show-build "$executable")"
    grep -Eq '^[[:space:]]*platform[[:space:]]+IOS[[:space:]]*$' <<< "$platform" || fail "$name is not an iOS device binary"
    [[ -f "$info" ]] || fail "Missing Info.plist: $info"
    [[ "$(plutil -extract CFBundleShortVersionString raw -o - "$info")" == "${version#v}" &&
       "$(plutil -extract CFBundleVersion raw -o - "$info")" == "$build_number" ]] || fail "Version mismatch in $info"

    # Some toolchains add a linker signature even with Xcode signing disabled.
    if codesign -d "$executable" >/dev/null 2>&1; then
        codesign --remove-signature "$executable"
    fi
    if codesign -d "$executable" >/dev/null 2>&1; then fail "$name still has a code signature"; fi
}
verify_bundle "$app" FlyxMesh
verify_bundle "$tunnel" FlyxMeshTunnel
verify_bundle "$widget" FlyxMeshWidget

if [[ "$https_only" == false ]]; then
    link_map="$stage/linkmaps/FlyxMeshTunnel-arm64.txt"
    [[ -f "$link_map" ]] || fail 'Missing FlyxMeshTunnel link map'
    live_symbols="$(sed '/^# Dead Stripped Symbols:/,$d' "$link_map")"
    for symbol in _LibboxSetup _FlyxmihomoStart _FlyxxrayStart; do
        grep -Eq "[[:space:]]$symbol$" <<< "$live_symbols" || fail "$symbol was not statically linked into FlyxMeshTunnel"
    done
fi

# Xcode may copy stubs for static XCFramework products. All three executables
# should use the static core, so strip unused framework bundles before packaging.
dylibs="$(xcrun otool -L "$app/FlyxMesh" "$tunnel/FlyxMeshTunnel" "$widget/FlyxMeshWidget")"
for framework in FlyxCore Libbox; do
    if grep -Fq "$framework.framework/" <<< "$dylibs"; then
        fail "Unexpected dynamic dependence on $framework.framework"
    fi
    for bundle in "$app" "$tunnel" "$widget"; do
        rm -rf -- "$bundle/Frameworks/$framework.framework"
        rmdir "$bundle/Frameworks" 2>/dev/null || true
    done
done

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
