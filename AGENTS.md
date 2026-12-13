# AGENTS.md — rules for coding agents working in this repo

Project: Adb Toolkit, an xtool SwiftPM iOS app (no .xcodeproj). Build IPA via GitHub Actions macOS + `xtool dev build --ipa -c release`. Signing is done by the owner; never add signing credentials.

## Conventions
- App 级 Info.plist 键统一放仓库根 `Info.plist`，由 `xtool.yml` 的 `infoPath` 合并；CI 直接 `xtool build`，不跑 `pack.py`。新增 mDNS 服务类型必须同步 `NSBonjourServices`，否则 browse 返回 -65555 NoAuth。
- `pack.py` 只负责自增 build 号与图标兜底，不再维护第二份 Info.plist 键。
- 日志/诊断这类可能很长的文本不要对整段 `Text` 开 `.textSelection(.enabled)`（sheet 会卡死）；正文截断显示，完整内容走复制或 `ShareLink`。

## Hard rules
- Never modify `Vendor/` (prebuilt scrcpy-mobile/FFmpeg/SDL3 libs) or license files.
- Do not reinvent wheels: prefer existing dependencies (SwiftTerm, UPnPCast, FlyingFox) and mature libraries over hand-written implementations. Justify any new dependency in the commit/report; pin versions.
- Verify before claiming: FOLLOW-UP.md / CHANGES.md may be stale. Check code first, then update docs to match reality.
- Small, reviewable changes. No drive-by refactors unrelated to the task. Refactoring is allowed when it clearly improves quality, but keep behavior identical unless the task says otherwise.
- Swift 5 language mode (see Package.swift swiftSettings). iOS 17+ / macOS 14+.
- ADBKit is a separate package; protocol-layer changes need `cd ADBKit && swift test` to pass where possible.
- Naming: the app is "Adb Toolkit". Do not reintroduce "PingTou" anywhere.
- No secrets, keys, or personal data in code, commits, or docs.
- Every change must compile-check as far as the environment allows; state clearly what was not verified (e.g. iOS-only code on Linux).
