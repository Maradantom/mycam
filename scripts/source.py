"""Fabrique la source AltStore / SideStore à partir de l'IPA : python3 source.py app.ipa proprietaire/depot"""
import datetime
import json
import os
import plistlib
import re
import subprocess
import sys
import zipfile

ipa, repo = sys.argv[1:3]
with zipfile.ZipFile(ipa) as archive:
    name = next(n for n in archive.namelist() if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n))
    info = plistlib.loads(archive.read(name))
version = info["CFBundleShortVersionString"]
notes = subprocess.run(["git", "log", "-1", "--format=%B"], capture_output=True, text=True).stdout.strip()

json.dump({
    "name": "Apps de Tom",
    "identifier": "fr.maradantom.apps",
    "apps": [{
        "name": info.get("CFBundleDisplayName", "MyCam"),
        "bundleIdentifier": info["CFBundleIdentifier"],
        "developerName": "Tom",
        "subtitle": "Caméra manuelle pour iPhone",
        "localizedDescription": "ISO, vitesse, mise au point, RAW, log, LUT et bracketing.",
        "iconURL": f"https://raw.githubusercontent.com/{repo}/main/MyCam/Assets.xcassets/AppIcon.appiconset/icon.png",
        "tintColor": "FFB021",
        "versions": [{
            "version": version,
            "buildVersion": info["CFBundleVersion"],
            "date": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "localizedDescription": notes,
            "downloadURL": f"https://github.com/{repo}/releases/download/v{version}/{os.path.basename(ipa)}",
            "size": os.path.getsize(ipa),
            "minOSVersion": info["MinimumOSVersion"],
        }],
        "appPermissions": {
            "entitlements": [],
            "privacy": {k: v for k, v in info.items() if k.endswith("UsageDescription")},
        },
    }],
}, sys.stdout, ensure_ascii=False, indent=2)
