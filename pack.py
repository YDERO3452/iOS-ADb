#!/usr/bin/env python3
"""把 xtool 产出的未签名 IPA 补上版本号与图标，输出 AdbToolkit-unsigned.ipa。

Info.plist 的 App 级键只有仓库根 Info.plist 一份，xtool.yml 的 infoPath 会把它
合并进 CI 产物；这里额外合并一遍是给旧版 xtool 产物兜底，然后覆盖自增 build 号。
"""

import os
import plistlib
import shutil
import zipfile

ROOT = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(ROOT, "xtool", "AdbToolkit.ipa")
OUT = os.path.join(ROOT, "AdbToolkit-unsigned.ipa")
TMP = "/tmp/adbtoolkit_pack"
ROOT_INFO = os.path.join(ROOT, "Info.plist")

# 营销版本号写在 Info.plist；构建号每次打包自动 +1
BUILD_FILE = os.path.join(ROOT, ".build-number")

def next_build(marketing_version: str) -> str:
    n = 0
    if os.path.exists(BUILD_FILE):
        try:
            n = int(open(BUILD_FILE, encoding="utf-8").read().strip())
        except ValueError:
            n = 0
    n += 1
    with open(BUILD_FILE, "w", encoding="utf-8") as f:
        f.write(str(n))
    return f"{marketing_version}.{n}"

shutil.rmtree(TMP, ignore_errors=True)
os.makedirs(TMP)
with zipfile.ZipFile(SRC) as z:
    z.extractall(TMP)

app = os.path.join(TMP, "Payload", "AdbToolkit.app")
plist_path = os.path.join(app, "Info.plist")
with open(plist_path, "rb") as f:
    info = plistlib.load(f)
with open(ROOT_INFO, "rb") as f:
    base = plistlib.load(f)

# 根 Info.plist 是唯一配置源；xtool 已经合并过一次，这里再覆盖一遍兼容旧产物
info.update(base)
MARKETING_VERSION = str(base.get("CFBundleShortVersionString", "5.2.8"))
BUILD_VERSION = next_build(MARKETING_VERSION)
info["CFBundleShortVersionString"] = MARKETING_VERSION
info["CFBundleVersion"] = BUILD_VERSION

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
