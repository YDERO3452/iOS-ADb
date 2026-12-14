# Audit (2026-12-13, muse/codex-review)

> 2026-12-14 更新：时长/大小/MIME 去重与 WebDAV XML 解析已完成，另外修了一批状态竞争和取消
> 问题；逐项清单见 `FOLLOW-UP.md` 顶部。下表的 5-10 行保留的是 12-13 时的状态。

Verified against code, not just docs. FOLLOW-UP.md section 2 status:

| # | Item | Status | Evidence |
|---|------|--------|----------|
| 1 | TLS cert pinning (TOFU) | NOT DONE | ADBPairing.swift:236 completionHandler(true); ADBTransportSTLS.swift:407 URLCredential(trust:) unconditional |
| 2 | upgradeToTLS 50ms sleep | NOT DONE | ADBTransportSTLS.swift:166 Task.sleep 50ms |
| 3 | Private key on disk | PARTIAL | isExcludedFromBackup done; key still in Documents/.android (scrcpy-mobile constraint) |
| 4 | Split AdbModel god object | NOT DONE | AdbView.swift ~1100-line model, many @Published |
| 5-10 | sheet enum / bare Task / exit code / duration fmt / MirrorView / Swift 6 concurrency | MOSTLY NOT DONE | needs per-item pass; do not claim done |
| 11 | APK URL streaming | DONE (5.2.4/5.2.5) | docs already mark historical |
| 12-16 | recording robustness / @Observable / LFS / app tests / dead-code non-blocking | NOT DONE | Vendor still in git (139MB repo) |
| 17 | xtool.yml placeholder bundleID | DONE in this branch | com.example.PingTou -> com.ydero3452.adbtoolkit |

## Naming
Display name was already "Adb Toolkit", but package/product/target/directory/entry type/pack.py/README still said PingTou. Renamed to AdbToolkit in this branch. CHANGES.md/FOLLOW-UP.md keep PingTou only as historical references.

## Reinvented wheels / hand-written
Already good: SwiftTerm (terminal), UPnPCast (DLNA), FlyingFox (HTTP), scrcpy-mobile (mirror/ADB C channel).
Candidates to replace/consolidate next: hand-rolled duration/size formatting (use Foundation formatters), SSDP/Bonjour harvesting vs UPnPCast discovery, MD3Kit custom components vs SwiftUI native where equivalent. Each needs behavior comparison before swapping; none swapped blindly in this branch.

## Safe to fix now (done here)
1. Rename PingTou -> AdbToolkit everywhere current.
2. Formal bundleID.
3. AGENTS.md rules for coding agents.
4. This audit + doc status correction.
