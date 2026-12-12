#!/usr/bin/env python3
"""Verify release archives and their embedded control pages."""

import argparse
from pathlib import Path
import plistlib
import stat
import struct
from zipfile import ZipFile

MODULE = Path(__file__).resolve().parents[1]
WEB_FILES = ("index.html", "app.js", "style.css", "brand.svg", "flag-tw.svg",
             "popover.html", "popover.css", "popover.js", "TwemojiCountryFlags.woff2")


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def check_executable(package, entry, target):
    info = package.getinfo(entry)
    require(info.create_system == 3 and stat.S_IMODE(info.external_attr >> 16) == 0o755,
            f"{package.filename}: incorrect Unix permissions on {entry}")
    binary = package.read(entry)
    if target == "windows-amd64":
        offset, = struct.unpack_from("<I", binary, 0x3C)
        signature = binary[:2] == b"MZ" and binary[offset:offset + 6] == b"PE\0\0\x64\x86"
    else:
        cpu_type = 0x0100000C if target == "darwin-arm64" else 0x01000007
        signature = binary[:8] == struct.pack("<II", 0xFEEDFACF, cpu_type)
    require(signature, f"{package.filename}: {entry} is not a {target} executable")
    return binary


def check_package(directory, target, https_only):
    name = f"FlyxMesh-{target}{'-https-only' if https_only else ''}.zip"
    is_windows = target == "windows-amd64"
    prefix = "" if is_windows else "FlyxMesh.app/Contents/MacOS/"
    suffix = ".exe" if is_windows else ""
    app = f"{prefix}FlyxMesh{suffix}"
    core_names = [] if https_only else [f"{prefix}cores/{core}{suffix}" for core in ("mihomo", "sing-box", "xray")]
    expected = {app, "使用说明.txt", *core_names}
    if not https_only:
        expected.update(f"{prefix}cores/{asset}.dat" for asset in ("geosite", "geoip"))
    plist = "FlyxMesh.app/Contents/Info.plist"
    icon = "FlyxMesh.app/Contents/Resources/FlyxMesh.icns"
    if not is_windows:
        expected.update((plist, icon))

    with ZipFile(directory / name) as package:
        require(len(package.namelist()) == len(expected) and set(package.namelist()) == expected,
                f"{name}: unexpected ZIP contents")
        require(package.testzip() is None, f"{name}: corrupt ZIP")
        require(package.read("使用说明.txt") == (MODULE / "使用说明.txt").read_bytes(), f"{name}: stale guide")
        binary = check_executable(package, app, target)
        for asset in WEB_FILES:
            require((MODULE / "web" / asset).read_bytes() in binary, f"{name}: embedded {asset} does not match")
        for core in core_names:
            check_executable(package, core, target)
        if not is_windows:
            info = plistlib.loads(package.read(plist))
            require(info["CFBundleIdentifier"] == "io.flyxmesh.client"
                    and info["CFBundleExecutable"] == "FlyxMesh"
                    and info["CFBundleIconFile"] == "FlyxMesh"
                    and info["LSMinimumSystemVersion"] == "12.0", f"{name}: unexpected Info.plist")
            icon_data = package.read(icon)
            require(icon_data[:8] == struct.pack(">4sI", b"icns", len(icon_data))
                    and icon_data == (MODULE / "icon_darwin.icns").read_bytes(),
                    f"{name}: invalid or stale application icon")
    print(f"Verified {name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="Output directory containing the ZIPs")
    parser.add_argument("targets", nargs="+", choices=("windows-amd64", "darwin-arm64", "darwin-amd64"))
    args = parser.parse_args()
    for target in args.targets:
        for https_only in (False, True):
            check_package(args.directory, target, https_only)


if __name__ == "__main__":
    main()
