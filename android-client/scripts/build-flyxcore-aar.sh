#!/usr/bin/env bash
set -euo pipefail

singbox_version=v1.14.7
mihomo_version=v1.19.34
xray_version=v26.11.9
gomobile_version=v0.1.13

android_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
repo_root="$(cd "$android_dir/.." && pwd)"
flyxcore_src="$repo_root/ios-client/Core/flyxcore"
destination="${1:-$android_dir/app/libs/flyxcore.aar}"
targets="${FLYX_ANDROID_TARGETS:-android/arm64,android/amd64}"
android_api="${FLYX_ANDROID_API:-26}"

mkdir -p "$(dirname "$destination")"
destination="$(cd "$(dirname "$destination")" && pwd)/$(basename "$destination")"

if [[ -z "${ANDROID_HOME:-}" ]]; then
    if [[ -d "$HOME/Library/Android/sdk" ]]; then
        export ANDROID_HOME="$HOME/Library/Android/sdk"
    elif [[ -d "$HOME/Android/Sdk" ]]; then
        export ANDROID_HOME="$HOME/Android/Sdk"
    fi
fi
export ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}"

if [[ -z "${ANDROID_NDK_HOME:-}" && -n "${ANDROID_HOME:-}" && -d "$ANDROID_HOME/ndk" ]]; then
    latest_ndk="$(ls -1 "$ANDROID_HOME/ndk" | sort -V | tail -n 1 || true)"
    if [[ -n "$latest_ndk" ]]; then
        export ANDROID_NDK_HOME="$ANDROID_HOME/ndk/$latest_ndk"
    fi
fi

if [[ -z "${ANDROID_HOME:-}" || ! -d "$ANDROID_HOME" ]]; then
    echo "error: ANDROID_HOME is not set or does not exist" >&2
    exit 1
fi
if [[ -z "${ANDROID_NDK_HOME:-}" || ! -d "$ANDROID_NDK_HOME" ]]; then
    echo "error: ANDROID_NDK_HOME is not set or does not exist" >&2
    exit 1
fi
if [[ -z "${JAVA_HOME:-}" ]] && command -v /usr/libexec/java_home >/dev/null 2>&1; then
    export JAVA_HOME="$(/usr/libexec/java_home)"
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/flyxmesh-android-core.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT

cp -R "$flyxcore_src/." "$work/"
git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$singbox_version" https://github.com/SagerNet/sing-box.git "$work/sing-box"
git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$xray_version" https://github.com/XTLS/Xray-core.git "$work/xray-core"

cat > "$work/go.mod" <<EOF
module flyxcore

go 1.25

require (
    github.com/metacubex/mihomo $mihomo_version
    github.com/sagernet/gomobile $gomobile_version
    github.com/sagernet/sing-box $singbox_version
    github.com/xtls/xray-core v0.0.0
)

replace github.com/sagernet/sing-box => ./sing-box
replace github.com/xtls/xray-core => ./xray-core
EOF

export GOMODCACHE="$(go env GOMODCACHE)"
export GOPATH="$work/go"
export GOBIN="$GOPATH/bin"
export PATH="$GOBIN:$PATH"

cd "$work"
go mod tidy
go get "github.com/sagernet/gomobile/bind@$gomobile_version" "github.com/sagernet/gomobile/bind/java@$gomobile_version"
go install "github.com/sagernet/gomobile/cmd/gomobile@$gomobile_version"
go install "github.com/sagernet/gomobile/cmd/gobind@$gomobile_version"
gomobile init

# Build Android AAR with 16 KB page-size alignment for Android 15+ compatibility.
export CGO_LDFLAGS="-Wl,-z,max-page-size=16384"

gomobile bind \
    -target "$targets" \
    -androidapi "$android_api" \
    -javapkg io.flyxmesh.core \
    -libname flyxcore \
    -o "$work/flyxcore.aar" \
    -trimpath -buildvcs=false \
    -tags with_gvisor,with_quic,with_wireguard,with_utls,with_clash_api,with_dhcp,grpcnotrace,no_tailscale \
    -ldflags "-X github.com/sagernet/sing-box/constant.Version=${singbox_version#v} -s -w -checklinkname=0" \
    github.com/sagernet/sing-box/experimental/libbox \
    flyxcore/flyxmihomo \
    flyxcore/flyxxray \
    flyxcore/flyxsingbox

cp "$work/flyxcore.aar" "$destination"
printf '%s\n' "$destination"
