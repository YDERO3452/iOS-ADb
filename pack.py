#!/usr/bin/env python3
"""把 xtool 产出的未签名 IPA 补上 Info.plist 配置与图标，输出 AdbToolkit-unsigned.ipa"""

import os
import plistlib
import shutil
import zipfile

ROOT = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(ROOT, "xtool", "AdbToolkit.ipa")
OUT = os.path.join(ROOT, "AdbToolkit-unsigned.ipa")
TMP = "/tmp/pingtou_pack"

# 营销版本号随功能大改手动升；构建号每次打包自动 +1
MARKETING_VERSION = "5.2.8"
BUILD_FILE = os.path.join(ROOT, ".build-number")

def next_build() -> str:
    n = 0
    if os.path.exists(BUILD_FILE):
        try:
            n = int(open(BUILD_FILE, encoding="utf-8").read().strip())
        except ValueError:
            n = 0
    n += 1
    with open(BUILD_FILE, "w", encoding="utf-8") as f:
        f.write(str(n))
    return f"{MARKETING_VERSION}.{n}"

shutil.rmtree(TMP, ignore_errors=True)
os.makedirs(TMP)
with zipfile.ZipFile(SRC) as z:
    z.extractall(TMP)

app = os.path.join(TMP, "Payload", "AdbToolkit.app")
plist_path = os.path.join(app, "Info.plist")
with open(plist_path, "rb") as f:
    info = plistlib.load(f)

info["CFBundleDisplayName"] = "Adb Toolkit"
info["CFBundleName"] = "AdbToolkit"
BUILD_VERSION = next_build()
info["CFBundleShortVersionString"] = MARKETING_VERSION
info["CFBundleVersion"] = BUILD_VERSION
info["NSLocalNetworkUsageDescription"] = "用于无线连接同一 Wi-Fi 下的安卓设备（ADB），以及发现电视投屏。"
info["NSBonjourServices"] = [
    "_airplay._tcp",
    "_raop._tcp",
    "_googlecast._tcp",
    "_dial._tcp",
    "_amzn-wplay._tcp",
    "_spotify-connect._tcp",
    "_viziocast._tcp",
    "_upnp._tcp",
    "_dlna._tcp",
    "_media._tcp",
    "_http._tcp",
    "_mediarenderer._tcp",
    "_adb._tcp",
    "_adb-tls-connect._tcp",
    "_adb-tls-pairing._tcp",
    "_avtransport._tcp",
]
# 设备描述是 http://192.168.x.x:49152/ 这样的裸 IP。ATS 对 IP 字面量本来就不生效，
# 局域网明文 HTTP 用 NSAllowsLocalNetworking 就够；不要再全局关掉 ATS。
info["NSAppTransportSecurity"] = {
    "NSAllowsLocalNetworking": True,
}
info["NSPhotoLibraryAddUsageDescription"] = "把截图和录屏存进相册"
info["NSPhotoLibraryUsageDescription"] = "把截图和录屏存进相册"
# 让 App 的 Documents 出现在「文件」App 里，截图/录屏不用再靠分享面板才能拿到
info["UIFileSharingEnabled"] = True
info["LSSupportsOpeningDocumentsInPlace"] = True
info["UISupportedInterfaceOrientations"] = [
    "UIInterfaceOrientationPortrait",
    "UIInterfaceOrientationLandscapeLeft",
    "UIInterfaceOrientationLandscapeRight",
]
info["CFBundleIcons"] = {
    "CFBundlePrimaryIcon": {
        "CFBundleIconFiles": ["AppIcon60x60"],
        "CFBundleIconName": "AppIcon",
    }
}
info["CFBundleIcons~ipad"] = info["CFBundleIcons"]

with open(plist_path, "wb") as f:
    plistlib.dump(info, f)

for icon in ["AppIcon60x60@2x.png", "AppIcon60x60@3x.png", "AppIcon1024.png"]:
    shutil.copy(os.path.join(ROOT, "Assets", icon), os.path.join(app, icon))

if os.path.exists(OUT):
    os.remove(OUT)
with zipfile.ZipFile(OUT, "w", zipfile.ZIP_DEFLATED) as z:
    for root, _dirs, files in os.walk(TMP):
        for name in files:
            full = os.path.join(root, name)
            z.write(full, os.path.relpath(full, TMP))

print("packed:", OUT, os.path.getsize(OUT), "version:", MARKETING_VERSION, "build:", BUILD_VERSION)
