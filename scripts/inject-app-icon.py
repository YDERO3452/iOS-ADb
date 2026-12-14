#!/usr/bin/env python3
"""把松散 App 图标注入 xtool 产出的 IPA，并校验图标真的在包里。

xtool 的 iconPath 只把 AppIcon1024.png 原样拷进 .app，而 Info.plist 的
CFBundleIconFiles 指向 AppIcon60x60；CI 不跑 pack.py 时包里就没有
AppIcon60x60@2x/@3x，桌面和 LiveContainer 都显示空白图标。
CI 在 xtool build 之后跑这个脚本补齐并校验，缺图标直接让构建失败。
"""

import os
import plistlib
import shutil
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ICONS = ["AppIcon60x60@2x.png", "AppIcon60x60@3x.png", "AppIcon1024.png"]


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: inject-app-icon.py <path-to-ipa>", file=sys.stderr)
        return 2
    ipa = os.path.abspath(sys.argv[1])
    tmp_out = ipa + ".tmp"

    with zipfile.ZipFile(ipa) as zin:
        names = zin.namelist()
        app_prefix = next(
            (n.split(".app/")[0] + ".app/" for n in names if ".app/Info.plist" in n),
            None,
        )
        if app_prefix is None:
            print("no .app/Info.plist in IPA", file=sys.stderr)
            return 1
        info = plistlib.loads(zin.read(app_prefix + "Info.plist"))
        icon_files = (
            info.get("CFBundleIcons", {})
            .get("CFBundlePrimaryIcon", {})
            .get("CFBundleIconFiles", [])
        )
        # 旧包里已有的同名图标会被新文件替换，避免 zip 里出现重复条目
        replace = {app_prefix + icon for icon in ICONS}
        with zipfile.ZipFile(tmp_out, "w", zipfile.ZIP_DEFLATED) as zout:
            for item in zin.infolist():
                if item.filename in replace:
                    continue
                zout.writestr(item, zin.read(item.filename))
            for icon in ICONS:
                src = os.path.join(ROOT, "Assets", icon)
                if not os.path.exists(src):
                    print(f"missing icon asset: {src}", file=sys.stderr)
                    return 1
                zout.write(src, app_prefix + icon)

    shutil.move(tmp_out, ipa)

    # 校验：Info.plist 声明的每个图标名都至少有一个对应文件在包里
    with zipfile.ZipFile(ipa) as z:
        present = set(z.namelist())
    missing = []
    for base in icon_files:
        candidates = [
            app_prefix + base + suffix
            for suffix in (".png", "@2x.png", "@3x.png")
        ]
        if not any(c in present for c in candidates):
            missing.append(base)
    if missing:
        print(f"icon files declared but absent from IPA: {missing}", file=sys.stderr)
        return 1
    print(f"icons injected into {ipa}: {ICONS} (declared: {icon_files})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
