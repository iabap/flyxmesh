#!/usr/bin/env bash
set -euo pipefail

singbox_version=v1.14.7
mihomo_version=v1.19.34
xray_version=v26.11.9
gomobile_version=v0.1.13
ios_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
destination="${1:-$ios_dir/Packages/FlyxMeshKit/FlyxCore.xcframework}"
mkdir -p "$(dirname "$destination")"
destination="$(cd "$(dirname "$destination")" && pwd)/$(basename "$destination")"
work="$(mktemp -d "${TMPDIR:-/tmp}/flyxmesh-core.XXXXXXXX")"
stage=""
trap 'rm -rf "$work"; if [[ -n "$stage" ]]; then rm -rf "$stage"; fi' EXIT

xcrun --sdk iphoneos --show-sdk-path >/dev/null
xcrun --sdk iphonesimulator --show-sdk-path >/dev/null
cp -R "$ios_dir/Core/flyxcore/." "$work/"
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
go get "github.com/sagernet/gomobile/bind@$gomobile_version" "github.com/sagernet/gomobile/bind/objc@$gomobile_version"
go install "github.com/sagernet/gomobile/cmd/gomobile@$gomobile_version"
go install "github.com/sagernet/gomobile/cmd/gobind@$gomobile_version"
gomobile init
# The two Tailscale forks register the same expvar metrics on startup. Disable
# Mihomo's optional Tailscale outbound while retaining gVisor and WireGuard.
gomobile bind -target ios,iossimulator -libname=FlyxCore -o FlyxCore.xcframework -iosversion=17.0 \
    -tags-not-macos=with_low_memory -trimpath -buildvcs=false \
    -tags with_gvisor,with_quic,with_wireguard,with_utls,with_clash_api,with_dhcp,grpcnotrace,no_tailscale \
    -ldflags "-X github.com/sagernet/sing-box/constant.Version=${singbox_version#v} -s -w" \
    github.com/sagernet/sing-box/experimental/libbox flyxcore/flyxmihomo flyxcore/flyxxray flyxcore/flyxsingbox

python3 "$ios_dir/scripts/normalize-mobile-framework.py" FlyxCore.xcframework FlyxCore "$singbox_version"
stage="$(mktemp -d "$(dirname "$destination")/.flyxcore.XXXXXXXX")"
ditto FlyxCore.xcframework "$stage/FlyxCore.xcframework"

# The staged bundle lives on the destination volume, so replacing an installed
# framework can use macOS's atomic directory swap.
python3 - "$stage/FlyxCore.xcframework" "$destination" <<'PYBUILD'
import ctypes
import os
import sys

staged, destination = sys.argv[1:]
if not os.path.lexists(destination):
    os.rename(staged, destination)
else:
    libc = ctypes.CDLL(None, use_errno=True)
    swap = libc.renamex_np
    swap.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    swap.restype = ctypes.c_int
    if swap(os.fsencode(staged), os.fsencode(destination), 0x00000002) != 0:  # RENAME_SWAP
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), destination)
PYBUILD
printf '%s\n' "$destination"
