# AGENTS.md — rules for coding agents working in this repo

Project: Adb Toolkit, an xtool SwiftPM iOS app (no .xcodeproj). Build IPA via GitHub Actions macOS + `xtool dev build --ipa -c release`. Signing is done by the owner; never add signing credentials.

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
