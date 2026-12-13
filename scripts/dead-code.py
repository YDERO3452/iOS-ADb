#!/usr/bin/env python3
"""扫 Swift 源码里定义了但全项目只出现一次的 func，提示可能的死代码。

只做提示，不做阻断：协议实现、@objc 回调、XCTest 用例会有误报，
需要人工看一眼再决定删不删。
"""
import os, re, sys, collections

ROOTS = ["Sources", "ADBKit/Sources"]
TESTS = []
SKIP_DIRS = {".build", "Vendor", "Resources"}

# 系统回调 / 协议实现，由框架在运行时调用，静态扫不到
SYSTEM_CALLBACKS = {
    "netService", "netServiceDidResolveAddress", "netServiceDidStop",
    "documentPicker", "documentPickerWasCancelled", "documentPickerDidPickDocumentsAt",
    "makeUIView", "updateUIView", "dismantleUIView", "makeCoordinator",
    "viewForZooming", "numberOfPreviewItems", "previewController",
    "makeBody", "body", "makeCoordinator",
    # SwiftTerm TerminalViewDelegate callbacks, invoked by the library
    "setTerminalTitle", "hostCurrentDirectoryUpdate", "scrolled",
    "requestOpenLink", "clipboardCopy", "iTermContent", "rangeChanged",
}

decl = re.compile(
    r"(?:^|\n)\s*(?:@[A-Za-z_][\w\.]*\s+)*"
    r"(?:public|internal|private|fileprivate|open|static|class|final|mutating|nonisolated|async|throws|\s)*"
    r"func\s+([A-Za-z_][\w]*)"
    r"\s*(?:<[^>]*>)?\s*\("
)
skip_modifiers = ("@objc", "@IBAction", "override", "public", "open")

files, names = [], collections.defaultdict(list)
for root in ROOTS + TESTS:
    if not os.path.isdir(root):
        continue
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
        for fn in filenames:
            if fn.endswith(".swift"):
                files.append(os.path.join(dirpath, fn))

texts = {}
for f in files:
    texts[f] = open(f, encoding="utf-8", errors="ignore").read()

for f, t in texts.items():
    for m in decl.finditer(t):
        name = m.group(1)
        line = t[:m.start()].count("\n") + 1
        if any(k in m.group(0) for k in skip_modifiers):
            continue
        if name in SYSTEM_CALLBACKS:
            continue
        names[name].append((f, line))

ref_count = collections.Counter()
all_text = "\n".join(texts.values())
for name in names:
    ref_count[name] = len(re.findall(r"\b" + re.escape(name) + r"\b", all_text))

suspects = [(n, loc) for n, loc in names.items() if ref_count[n] <= 1]
suspects.sort(key=lambda x: x[1][0][0])

print(f"扫描 {len(files)} 个文件，func 定义 {sum(len(v) for v in names.values())} 处")
print(f"疑似零引用：{len(suspects)} 处\n")
for name, loc in suspects:
    f, line = loc[0]
    print(f"  {f}:{line}  {name}")
# 阈值放在 3：系统回调和协议实现偶尔会漏进白名单，留一点容差，
# 多到 4 处以上说明新写的东西没接线，值得拦一下。
sys.exit(1 if len(suspects) > 3 else 0)
