#!/usr/bin/env bash
set -euo pipefail

fail() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

usage() {
    printf 'Usage: %s --version <vX.Y.Z> --version-code <N> [--skip-core-build]\n' "$0"
}

version=""
version_code=""
skip_core=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --version|--version-code)
            [[ $# -ge 2 ]] || fail "missing value for $1"
            if [[ "$1" == --version ]]; then version="$2"; else version_code="$2"; fi
            shift 2
            ;;
        --skip-core-build) skip_core=true; shift ;;
        -h|--help) usage; exit ;;
        *) usage >&2; fail "unknown flag $1" ;;
    esac
done
[[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "version must match vX.Y.Z"
[[ "$version_code" =~ ^[1-9][0-9]{0,9}$ ]] && (( version_code <= 2100000000 )) || fail "invalid version code"

android_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$android_dir"

if [[ -z "${JAVA_HOME:-}" ]] && [[ -x /usr/libexec/java_home ]]; then
    export JAVA_HOME="$(/usr/libexec/java_home)"
fi
if [[ -z "${ANDROID_HOME:-}" && -z "${ANDROID_SDK_ROOT:-}" ]]; then
    if [[ -d "$HOME/Library/Android/sdk" ]]; then
        export ANDROID_HOME="$HOME/Library/Android/sdk"
    elif [[ -d "$HOME/Android/Sdk" ]]; then
        export ANDROID_HOME="$HOME/Android/Sdk"
    fi
fi
export ANDROID_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
[[ -d "$ANDROID_HOME/build-tools" ]] || fail "set ANDROID_HOME to an Android SDK with build-tools"
build_tools="$(find "$ANDROID_HOME/build-tools" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1)"
[[ -x "$build_tools/apksigner" && -x "$build_tools/zipalign" ]] || fail "apksigner and zipalign are required"
keytool="${JAVA_HOME:+$JAVA_HOME/bin/}keytool"

if [[ -z "${FLYX_KEYSTORE_PATH:-}" ]]; then
    previous_umask="$(umask)"
    umask 077
    mkdir -p .keystore
    export FLYX_KEYSTORE_PATH="$android_dir/.keystore/flyxmesh-release.jks"
    export FLYX_KEY_ALIAS="${FLYX_KEY_ALIAS:-flyxmesh}"
    if [[ -z "${FLYX_KEYSTORE_PASS:-}" ]]; then
        password_file="$android_dir/.keystore/flyxmesh-release.pass"
        if [[ ! -f "$password_file" ]]; then
            [[ ! -f "$FLYX_KEYSTORE_PATH" ]] || fail "existing local keystore requires FLYX_KEYSTORE_PASS"
            (set -o noclobber; openssl rand -hex 24 > "$password_file")
        fi
        IFS= read -r FLYX_KEYSTORE_PASS < "$password_file"
    fi
    export FLYX_KEYSTORE_PASS
    export FLYX_KEY_PASS="${FLYX_KEY_PASS:-$FLYX_KEYSTORE_PASS}"
    if [[ ! -f "$FLYX_KEYSTORE_PATH" ]]; then
        "$keytool" -genkeypair -storetype JKS -alias "$FLYX_KEY_ALIAS" -keyalg RSA -keysize 2048 -sigalg SHA256withRSA \
            -startdate -1d -validity 10000 \
            -dname "CN=FlyxMesh Android, O=FlyxMesh" -keystore "$FLYX_KEYSTORE_PATH" \
            -storepass:env FLYX_KEYSTORE_PASS -keypass:env FLYX_KEY_PASS
    fi
    umask "$previous_umask"
else
    [[ -f "$FLYX_KEYSTORE_PATH" ]] || fail "FLYX_KEYSTORE_PATH does not exist"
    [[ -n "${FLYX_KEYSTORE_PASS:-}" && -n "${FLYX_KEY_ALIAS:-}" && -n "${FLYX_KEY_PASS:-}" ]] ||
        fail "provide FLYX_KEYSTORE_PASS, FLYX_KEY_ALIAS and FLYX_KEY_PASS for an external keystore"
fi

if [[ "$skip_core" == false ]]; then
    bash scripts/build-flyxcore-aar.sh
fi
[[ -f app/libs/flyxcore.aar ]] || fail "app/libs/flyxcore.aar is missing"

mkdir -p dist
stage="$(mktemp -d "$android_dir/dist/.release.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
prefix="FlyxMesh-android-$version"
gradle_args=("-PflyxVersion=${version#v}" "-PflyxVersionCode=$version_code")
./gradlew "${gradle_args[@]}" :app:assembleFullRelease :app:assembleHttpsOnlyRelease
cp app/build/outputs/apk/full/release/app-full-release.apk "$stage/$prefix-universal.apk"
cp app/build/outputs/apk/httpsOnly/release/app-httpsOnly-release.apk "$stage/$prefix-https-only.apk"

./gradlew "${gradle_args[@]}" -PflyxAbi=arm64-v8a :app:assembleFullRelease
cp app/build/outputs/apk/full/release/app-full-release.apk "$stage/$prefix-arm64.apk"

for name in "$prefix-arm64.apk" "$prefix-universal.apk" "$prefix-https-only.apk"; do
    # AGP 8+ omits v1 (JAR) signing when minSdk >= 24 even if enableV1Signing = true.
    # Re-sign with apksigner so v1 + v2 + v3 are all present (needed by OEM installers/scanners)
    # while preserving 16 KB page alignment for native libraries.
    "$build_tools/zipalign" -f -P 16 4 "$stage/$name" "$stage/$name.aligned"
    mv "$stage/$name.aligned" "$stage/$name"
    "$build_tools/apksigner" sign \
        --ks "$FLYX_KEYSTORE_PATH" \
        --ks-key-alias "$FLYX_KEY_ALIAS" \
        --ks-pass env:FLYX_KEYSTORE_PASS \
        --key-pass env:FLYX_KEY_PASS \
        --min-sdk-version 21 \
        --v1-signing-enabled true \
        --v2-signing-enabled true \
        --v3-signing-enabled true \
        "$stage/$name"
    verify_out="$("$build_tools/apksigner" verify --min-sdk-version 21 --verbose "$stage/$name")"
    printf '%s\n' "$verify_out"
    grep -q "Verified using v1 scheme (JAR signing): true" <<< "$verify_out" || fail "$name missing v1 JAR signature"
    grep -q "Verified using v2 scheme (APK Signature Scheme v2): true" <<< "$verify_out" || fail "$name missing v2 signature"
    grep -q "Verified using v3 scheme (APK Signature Scheme v3): true" <<< "$verify_out" || fail "$name missing v3 signature"
    "$build_tools/zipalign" -c -P 16 4 "$stage/$name"
done

check_abis() {
    local archive="$1" expected="$2" actual
    actual="$(unzip -Z -1 "$stage/$archive" | awk -F / '$1 == "lib" && $3 == "libflyxcore.so" { print $2 }' | sort | paste -sd ',' -)"
    [[ "$actual" == "$expected" ]] || fail "$archive bundles unexpected FlyxCore ABIs: $actual"
}

check_abis "$prefix-arm64.apk" "arm64-v8a"
check_abis "$prefix-universal.apk" "arm64-v8a,x86_64"
check_abis "$prefix-https-only.apk" ""
(
    cd "$stage"
    if command -v sha256sum >/dev/null; then
        sha256sum "$prefix-arm64.apk" "$prefix-universal.apk" "$prefix-https-only.apk" > SHA256SUMS.txt
    else
        shasum -a 256 "$prefix-arm64.apk" "$prefix-universal.apk" "$prefix-https-only.apk" > SHA256SUMS.txt
    fi
)
mv "$stage/"*.apk "$stage/SHA256SUMS.txt" "$android_dir/dist/"
printf 'Signed APKs are in %s/dist\n' "$android_dir"
