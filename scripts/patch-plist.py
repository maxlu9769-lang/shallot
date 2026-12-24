#!/usr/bin/env python3
"""Completes the Info.plist that xtool writes: name, icons, orientation, file types, links.

  scripts/patch-plist.py path/to/Shallot.app/Info.plist
"""
import os
import plistlib
import sys

path = sys.argv[1]
with open(path, "rb") as f:
    plist = plistlib.load(f)

plist["UILaunchScreen"] = {}
plist["UIApplicationSceneManifest"] = {"UIApplicationSupportsMultipleScenes": False}

portrait = ["UIInterfaceOrientationPortrait"]
plist["UISupportedInterfaceOrientations"] = portrait
# iPad is used in landscape and the layout is designed for it. iPadOS only
# honours a fixed orientation for full-screen apps.
plist["UIRequiresFullScreen"] = True
plist["UISupportedInterfaceOrientations~ipad"] = [
    "UIInterfaceOrientationLandscapeLeft",
    "UIInterfaceOrientationLandscapeRight",
]

plist["CFBundleDisplayName"] = "Shallot"
plist["CFBundleName"] = "Shallot"
plist["CFBundleShortVersionString"] = "0.1.1"
plist["CFBundleVersion"] = os.environ.get("BUILD_NUMBER", "1")
plist["NSHumanReadableCopyright"] = "Copyright 2026 lyu-gd and Shallot contributors. GNU AGPL v3. Based on Bambu Studio, PrusaSlicer and Slic3r."
# Loose PNG files instead of an asset catalog: its compiler exists only on macOS.
# Keep the names in step with scripts/make-icons.py.
sizes = ["20x20", "29x29", "40x40", "60x60"]
for key, all_sizes in (("CFBundleIcons", sizes), ("CFBundleIcons~ipad", sizes + ["76x76", "83.5x83.5"])):
    plist[key] = {
        "CFBundlePrimaryIcon": {"CFBundleIconFiles": [f"AppIcon{s}" for s in all_sizes]},
        "CFBundleAlternateIcons": {
            name: {"CFBundleIconFiles": [f"Icon-{name}-{s}" for s in all_sizes]} for name in ("green", "blue", "orange", "pink", "graphite")
        },
    }
# The code is written in Chinese, but whoever speaks none of the languages is better
# served with English.
plist["CFBundleDevelopmentRegion"] = "en"
plist["CFBundleLocalizations"] = sorted(name[:-6] for name in os.listdir(os.path.dirname(os.path.abspath(path))) if name.endswith(".lproj"))
# Offers the choice of language in Settings also to those who use only one.
plist["UIPrefersShowingLanguageSettings"] = True
# Projects are ordinary files: show them in the Files app.
plist["UIFileSharingEnabled"] = True
# Translated in InfoPlist.strings.
plist["NSLocalNetworkUsageDescription"] = "To reach the printer in the same network: status, print jobs and camera."

# "Open in Bambu Studio" on MakerWorld, also when it is tapped in Safari.
plist["CFBundleURLTypes"] = [{
    "CFBundleURLName": "Studio links",
    "CFBundleTypeRole": "Viewer",
    "CFBundleURLSchemes": ["bambustudio", "bambustudioopen"],
}]

# make sure the app is not restricted to iPhone-only presentation.
families = plist.setdefault("UIDeviceFamily", [1, 2])
if 2 not in families:
    families.append(2)

# Declare the mesh/project UTIs so the Files picker can filter to STL/OBJ/3MF.
# Without an exported declaration iOS has no UTI for these extensions and the
# picker falls back to public.data (any file selectable).
plist["UTExportedTypeDeclarations"] = [
    {
        "UTTypeIdentifier": "io.github.maxlu9769-lang.shallot.stl",
        "UTTypeDescription": "STL mesh",
        "UTTypeConformsTo": ["public.data"],
        "UTTypeTagSpecification": {"public.filename-extension": ["stl"]},
    },
    {
        "UTTypeIdentifier": "io.github.maxlu9769-lang.shallot.obj",
        "UTTypeDescription": "OBJ mesh",
        "UTTypeConformsTo": ["public.data"],
        "UTTypeTagSpecification": {"public.filename-extension": ["obj"]},
    },
    {
        "UTTypeIdentifier": "io.github.maxlu9769-lang.shallot.3mf",
        "UTTypeDescription": "3MF project",
        "UTTypeConformsTo": ["public.data"],
        "UTTypeTagSpecification": {"public.filename-extension": ["3mf"]},
    },
]

# "Open with" and "share" from the Files app.
plist["LSSupportsOpeningDocumentsInPlace"] = True
plist.setdefault("CFBundleDocumentTypes", []).insert(0, {
    "CFBundleTypeName": "Shallot model",
    "CFBundleTypeRole": "Editor",
    "LSHandlerRank": "Alternate",
    "LSItemContentTypes": [
        "io.github.maxlu9769-lang.shallot.3mf",
        "io.github.maxlu9769-lang.shallot.stl",
        "io.github.maxlu9769-lang.shallot.obj",
    ],
})

# Files often have no better type than "data"; without this entry the app would not be
# offered for them. What is not a model is refused when it is opened.
plist["CFBundleDocumentTypes"].append({
    "CFBundleTypeName": "任意文件（导入模型）",
    "CFBundleTypeRole": "Editor",
    "LSHandlerRank": "Alternate",
    "LSItemContentTypes": ["public.data"],
})

with open(path, "wb") as f:
    plistlib.dump(plist, f)
print(f"patched {path}")
