"""Make gomobile's framework bundles shallow and patch Xcode 27 nullability."""

import pathlib
import plistlib
import shutil
import sys

root = pathlib.Path(sys.argv[1])
name = sys.argv[2]
version = sys.argv[3].removeprefix("v")
manifest = root / "Info.plist"
metadata = plistlib.loads(manifest.read_bytes())
for library in metadata["AvailableLibraries"]:
    framework = root / library["LibraryIdentifier"] / library["LibraryPath"]
    versioned = framework / "Versions/A"
    if versioned.is_dir():
        for item in ("Headers", "Modules", name):
            (framework / item).unlink()
            (versioned / item).rename(framework / item)
        (framework / "Resources").unlink(missing_ok=True)
        shutil.rmtree(framework / "Versions")
    library["BinaryPath"] = f"{framework.name}/{name}"
    info = {
        "CFBundleExecutable": name,
        "CFBundleIdentifier": f"io.flyxmesh.{name.lower()}",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": name,
        "CFBundlePackageType": "FMWK",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": "1",
        "MinimumOSVersion": "17.0",
    }
    (framework / "Info.plist").write_bytes(plistlib.dumps(info))
    for header in (framework / "Headers").glob("*.objc.h"):
        text = header.read_text()
        patched = text.replace("- (nullable instancetype)init;", "- (nonnull instancetype)init;")
        if patched != text:
            header.write_text(patched)

manifest.write_bytes(plistlib.dumps(metadata))
