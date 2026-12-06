#!/usr/bin/env python3
"""Generate the checked-in iOS project and icon with Python and macOS tools."""

import hashlib
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
PROJECT = ROOT / "FlyxMesh.xcodeproj"
BRAND = ROOT.parent / "pxlocal-client/web/brand.svg"
objects = {}


class Ref(str):
    """An unquoted OpenStep property-list identifier."""


def add(key, kind, **fields):
    ident = Ref(hashlib.sha256(key.encode()).hexdigest()[:24].upper())
    if ident in objects:
        raise ValueError(f"Duplicate project object: {key}")
    objects[ident] = {"isa": Ref(kind), **fields}
    return ident


def render(value, depth=0):
    indent = "\t" * depth
    if isinstance(value, Ref):
        return value
    if isinstance(value, dict):
        return "{\n" + "".join(
            f"{indent}\t{render(key)} = {render(val, depth + 1)};\n"
            for key, val in value.items()
        ) + indent + "}"
    if isinstance(value, list):
        return "(\n" + "".join(
            f"{indent}\t{render(item, depth + 1)},\n" for item in value
        ) + indent + ")"
    return json.dumps(value, ensure_ascii=False)


def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    if isinstance(data, str):
        data = data.encode()
    if not path.exists() or path.read_bytes() != data:
        path.write_bytes(data)


def list_configs(name, common):
    configs = []
    for variant in ("Debug", "Release"):
        settings = dict(common)
        if name == "Project":
            settings.update({
                "DEBUG_INFORMATION_FORMAT": "dwarf" if variant == "Debug" else "dwarf-with-dsym",
                "SWIFT_OPTIMIZATION_LEVEL": "-Onone" if variant == "Debug" else "-O",
            })
            if variant == "Debug":
                settings["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = "DEBUG"
                settings["ONLY_ACTIVE_ARCH"] = "YES"
        if name == "FlyxMeshWidget":
            settings["SWIFT_OPTIMIZATION_LEVEL"] = "-Osize"
            settings["ENABLE_DEBUG_DYLIB"] = "NO"
        configs.append(add(f"{name}:{variant}", "XCBuildConfiguration", buildSettings=settings, name=variant))
    return add(f"{name}:configs", "XCConfigurationList", buildConfigurations=configs,
               defaultConfigurationIsVisible=0, defaultConfigurationName="Release")


def phase(key, kind, files, **fields):
    return add(key, kind, buildActionMask=2147483647, files=files, runOnlyForDeploymentPostprocessing=0, **fields)


def source_group(path, target):
    refs = {}
    for file in sorted(path.rglob("*.swift")):
        relative = file.relative_to(path).as_posix()
        refs[relative] = add(f"file:{path.name}/{relative}", "PBXFileReference",
                             lastKnownFileType="sourcecode.swift", path=relative, sourceTree="<group>")
    for filename, filetype in (("Info.plist", "text.plist.xml"),
                               (f"{target}.entitlements", "text.plist.entitlements"),
                               ("Assets.xcassets", "folder.assetcatalog")):
        if (path / filename).exists():
            refs[filename] = add(f"file:{path.name}/{filename}", "PBXFileReference",
                                 lastKnownFileType=filetype, path=filename, sourceTree="<group>")

    def group(folder, entries):
        children = []
        folders = {}
        for name, reference in entries.items():
            directory, separator, child = name.partition("/")
            if separator:
                folders.setdefault(directory, {})[child] = reference
            else:
                children.append(reference)
        children.extend(group(f"{folder}/{name}", items) for name, items in sorted(folders.items()))
        return add(f"group:{folder}", "PBXGroup", children=children,
                   name=folder.split("/")[-1], sourceTree="<group>",
                   **({"path": path.name} if folder == path.name else {}))

    return group(path.name, refs), refs


def release_versions():
    version = os.environ.get("APP_VERSION", "1.3.0").removeprefix("v")
    build_number = os.environ.get("APP_BUILD_NUMBER", "1")
    if not re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", version):
        raise SystemExit("APP_VERSION must be X.Y.Z (optionally prefixed with v)")
    if not re.fullmatch(r"[0-9]+", build_number):
        raise SystemExit("APP_BUILD_NUMBER must be an integer")
    return version, build_number


def project(version, build_number):
    app_group, app_files = source_group(ROOT / "App", "FlyxMesh")
    tunnel_group, tunnel_files = source_group(ROOT / "TunnelExtension", "FlyxMeshTunnel")
    widget_group, widget_files = source_group(ROOT / "WidgetExtension", "FlyxMeshWidget")
    package = add("package:FlyxMeshKit", "XCLocalSwiftPackageReference", relativePath="Packages/FlyxMeshKit")

    app_product = add("product:App", "PBXFileReference", explicitFileType="wrapper.application",
                      includeInIndex=0, path="FlyxMesh.app", sourceTree="BUILT_PRODUCTS_DIR")
    tunnel_product = add("product:Tunnel", "PBXFileReference", explicitFileType="wrapper.app-extension",
                         includeInIndex=0, path="FlyxMeshTunnel.appex", sourceTree="BUILT_PRODUCTS_DIR")
    widget_product = add("product:Widget", "PBXFileReference", explicitFileType="wrapper.app-extension",
                         includeInIndex=0, path="FlyxMeshWidget.appex", sourceTree="BUILT_PRODUCTS_DIR")
    products = add("group:Products", "PBXGroup", children=[app_product, tunnel_product, widget_product],
                   name="Products", sourceTree="<group>")
    shared_lock = add("file:SharedStateLock", "PBXFileReference", lastKnownFileType="sourcecode.swift",
                      path="Packages/FlyxMeshKit/Sources/FlyxMeshKit/Storage/SharedStateLock.swift",
                      sourceTree="SOURCE_ROOT")
    main = add("group:Main", "PBXGroup", children=[app_group, tunnel_group, widget_group, shared_lock, products],
               sourceTree="<group>")

    def file_build(target, name, ref, **settings):
        return add(f"build:{target}:{name}", "PBXBuildFile", fileRef=ref,
                   **({"settings": settings} if settings else {}))

    def native_target(name, folder, bundle, files, product, is_extension, depends=(), extra_phases=(), link_kit=True):
        frameworks = []
        pkg_deps = []
        if link_kit:
            package_product = add(f"product:Kit:{name}", "XCSwiftPackageProductDependency",
                                  package=package, productName="FlyxMeshKit")
            frameworks.append(add(f"build:Kit:{name}", "PBXBuildFile", productRef=package_product))
            pkg_deps.append(package_product)
        sources = [file_build(name, path, ref) for path, ref in files.items() if path.endswith(".swift")]
        resources = [file_build(name, path, ref) for path, ref in files.items() if path.endswith(".xcassets")]
        settings = {
            "CODE_SIGN_ENTITLEMENTS": f"{folder}/{name}.entitlements",
            "CODE_SIGN_STYLE": "Automatic",
            "GENERATE_INFOPLIST_FILE": "NO",
            "INFOPLIST_FILE": f"{folder}/Info.plist",
            "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/Frameworks"] +
                                      (["@executable_path/../../Frameworks"] if is_extension else []),
            "PRODUCT_BUNDLE_IDENTIFIER": bundle,
            "PRODUCT_NAME": "$(TARGET_NAME)",
            "SKIP_INSTALL": "YES" if is_extension else "NO",
        }
        if is_extension:
            settings["APPLICATION_EXTENSION_API_ONLY"] = "YES"
        else:
            settings["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = "$(inherited) FLYXMESH_APP"
        if "Assets.xcassets" in files:
            settings["ASSETCATALOG_COMPILER_APPICON_NAME"] = "AppIcon"
            settings["ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME"] = "AccentColor"
        return add(f"target:{name}", "PBXNativeTarget", buildConfigurationList=list_configs(name, settings),
                   buildPhases=[phase(f"{name}:Sources", "PBXSourcesBuildPhase", sources),
                                phase(f"{name}:Frameworks", "PBXFrameworksBuildPhase", frameworks),
                                phase(f"{name}:Resources", "PBXResourcesBuildPhase", resources), *extra_phases],
                   buildRules=[], dependencies=list(depends), name=name, productName=name,
                   productReference=product, packageProductDependencies=pkg_deps,
                   productType=f"com.apple.product-type.{'app-extension' if is_extension else 'application'}")

    project_id = Ref(hashlib.sha256(b"project").hexdigest()[:24].upper())
    activity_attributes = widget_files["FlyxMeshActivityAttributes.swift"]
    tunnel_sources = {**tunnel_files, "FlyxMeshActivityAttributes.swift": activity_attributes}
    tunnel = native_target("FlyxMeshTunnel", "TunnelExtension", "io.flyxmesh.ios.tunnel",
                           tunnel_sources, tunnel_product, True)
    widget_sources = {
        **widget_files, "FlyxBrandMark.swift": app_files["Theme/FlyxBrandMark.swift"],
        "Assets.xcassets": app_files["Assets.xcassets"],
        "SharedStateLock.swift": shared_lock,
    }
    widget = native_target("FlyxMeshWidget", "WidgetExtension", "io.flyxmesh.ios.widget",
                           widget_sources, widget_product, True, link_kit=False)
    dependencies = []
    embed_files = []
    for key, target, product in (("Tunnel", tunnel, tunnel_product), ("Widget", widget, widget_product)):
        proxy = add(f"proxy:{key}", "PBXContainerItemProxy", containerPortal=project_id,
                    proxyType=1, remoteGlobalIDString=target, remoteInfo=f"FlyxMesh{key}")
        dependencies.append(add(f"dependency:{key}", "PBXTargetDependency", target=target, targetProxy=proxy))
        embed_files.append(file_build("App", f"Embed{key}", product, ATTRIBUTES=["RemoveHeadersOnCopy"]))
    embed = phase("EmbedTunnel", "PBXCopyFilesBuildPhase", embed_files, dstPath="", dstSubfolderSpec=13,
                  name="Embed App Extensions")
    app_sources = {
        **app_files,
        "ToggleProxyIntent.swift": widget_files["ToggleProxyIntent.swift"],
        "WidgetStore.swift": widget_files["WidgetStore.swift"],
        "SharedStateLock.swift": shared_lock,
        "FlyxMeshActivityAttributes.swift": activity_attributes,
        "TunnelActivityState.swift": tunnel_files["TunnelActivityState.swift"],
    }
    app = native_target("FlyxMesh", "App", "io.flyxmesh.ios", app_sources, app_product, False, dependencies, [embed])

    settings = {
        "CLANG_ENABLE_MODULES": "YES", "CURRENT_PROJECT_VERSION": build_number, "MARKETING_VERSION": version,
        "IPHONEOS_DEPLOYMENT_TARGET": "17.0", "SDKROOT": "iphoneos", "SWIFT_VERSION": "5.0",
        "ENABLE_USER_SCRIPT_SANDBOXING": "YES", "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator",
        "OTHER_LDFLAGS": ["$(inherited)", "-lresolv", "-framework", "UIKit"],
        "SUPPORTS_MACCATALYST": "NO", "TARGETED_DEVICE_FAMILY": "1,2",
    }
    capabilities = {"SystemCapabilities": {"com.apple.ApplicationGroups.iOS": {"enabled": 1},
                                            "com.apple.NetworkExtensions.iOS": {"enabled": 1}}}
    add("project", "PBXProject", attributes={"BuildIndependentTargetsInParallel": 1,
        "LastUpgradeCheck": "1620", "TargetAttributes": {app: capabilities, tunnel: capabilities, widget: capabilities}},
        buildConfigurationList=list_configs("Project", settings), compatibilityVersion="Xcode 15.0",
        developmentRegion="zh-Hans", hasScannedForEncodings=0, knownRegions=["zh-Hans", "en", "Base"],
        mainGroup=main, packageReferences=[package], productRefGroup=products,
        projectDirPath="", projectRoot="", targets=[app, tunnel, widget])
    pbx = dict(archiveVersion=1, classes={}, objectVersion=60, objects=objects, rootObject=project_id)
    write(PROJECT / "project.pbxproj", "// !$*UTF8*$!\n" + render(pbx) + "\n")

    app_reference = (f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{app}" '
                     'BuildableName="FlyxMesh.app" BlueprintName="FlyxMesh" '
                     'ReferencedContainer="container:FlyxMesh.xcodeproj"/>')
    write(PROJECT / "xcshareddata/xcschemes/FlyxMesh.xcscheme", f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1620" version="1.7">
  <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
    <BuildActionEntries>
      <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
        {app_reference}
      </BuildActionEntry>
    </BuildActionEntries>
  </BuildAction>
  <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES"/>
  <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0">
    <BuildableProductRunnable runnableDebuggingMode="0">{app_reference}</BuildableProductRunnable>
  </LaunchAction>
  <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES">
    <BuildableProductRunnable runnableDebuggingMode="0">{app_reference}</BuildableProductRunnable>
  </ProfileAction>
  <AnalyzeAction buildConfiguration="Debug"/>
  <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
""")


def icon():
    # Core Graphics flattens the SVG raster over white for an opaque App Store icon.
    script = """
import Foundation
import CoreGraphics
import ImageIO

let input = URL(fileURLWithPath: CommandLine.arguments[1])
let output = URL(fileURLWithPath: CommandLine.arguments[2])
let source = CGImageSourceCreateWithURL(input as CFURL, nil)!
let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let bitmap = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8,
                       bytesPerRow: 0, space: colorSpace,
                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
let rect = CGRect(x: 0, y: 0, width: 1024, height: 1024)
bitmap.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
bitmap.fill(rect)
bitmap.draw(image, in: rect)
let encoder = CGImageDestinationCreateWithURL(output as CFURL, "public.png" as CFString, 1, nil)!
CGImageDestinationAddImage(encoder, bitmap.makeImage()!, nil)
precondition(CGImageDestinationFinalize(encoder))
"""
    with tempfile.TemporaryDirectory() as work:
        raster = Path(work) / "raster.png"
        output = Path(work) / "icon.png"
        subprocess.run(["sips", "-s", "format", "png", "-z", "1024", "1024", BRAND,
                        "--out", raster], check=True, stdout=subprocess.DEVNULL)
        subprocess.run(["swift", "-", raster, output], input=script, text=True, check=True)
        png = output.read_bytes()
    if png[:8] != b"\x89PNG\r\n\x1a\n" or struct.unpack(">II", png[16:24]) != (1024, 1024) or png[25] != 2:
        raise ValueError("App icon must be an opaque 1024 × 1024 RGB PNG")
    write(ROOT / "App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png", png)


if __name__ == "__main__":
    version, build_number = release_versions()
    icon()
    project(version, build_number)
    subprocess.run(["plutil", "-lint", PROJECT / "project.pbxproj"], check=True)
