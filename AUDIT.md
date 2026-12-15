# Audit (2026-12-13, muse/codex-review)

> 2026-12-14 5.3.0 清偿轮：已按外部评审 + `FOLLOW-UP.md` 分三批处理安全债与结构债，
> 本地 `xtool-net dev build --ipa -c release` 编译/打包零错误零警告。Linux 环境缺 Apple
> `Security`/`CryptoKit`，`cd ADBKit && swift test` 仍需在 macOS/CI 跑。详细说明见
> `FOLLOW-UP.md` 顶部「2026-12-14 5.3.0 清偿轮」。

状态对照代码：

| # | Item | Status | Evidence / 未修原因与风险 |
|---|------|--------|----------|
| 1 | TLS cert pinning (TOFU) | ~~NOT DONE~~ DONE (5.3.0，2026-12-15 修正配对证书误 pin) | 配对不 pin 配对端口临时证书，配对成功后清该 host 旧 pin；`ADBServerIdentityStore` 按归一化 host 存调试证书指纹；`ADBTransportSTLS` 比对不一致抛 `serverCertificateMismatch` 并停自动重连，提供一键清除旧配对重配入口；首次连接调试端口握手成功后才落盘并提示；清除配对数据一并清 pin。局限：仅覆盖 Swift 通道，scrcpy-mobile C 通道未管；按 host 绑定，IP 变更按首次连接 TOFU。 |
| 2 | upgradeToTLS 50ms sleep | ~~NOT DONE~~ DONE (5.3.0) | `ADBTransportSTLS` 用 `ADBTLSHandshakeWaiter` 等 serverTrust challenge 完成/取消/15s 超时，已删除 50ms sleep。 |
| 3 | Private key on disk | PARTIAL → 已强化 (5.3.0) | 身份本体在 Keychain（新键 `WhenUnlockedThisDeviceOnly`）；镜像临时 adbkey 回读确认不进备份、目录 0700、文件 0600 + completeFileProtection，失败拒绝启动。仍落盘的原因：adb-mobile 预编译固定读 `Documents/.android/adbkey`，需改 ScrcpyBridge/adb-mobile 才能内存传密钥；镜像运行期间残留风险已写入 FOLLOW-UP。 |
| 4 | Split AdbModel god object | ~~NOT DONE~~ DONE (5.3.0) | 拆出 `ConnectionStore` / `FileStore` / `AppStore` / `LogcatStore` / `TransferStore` + `DeviceModel` 扩展；`AdbModel` 保留转发与共享 UI；`AdbView.swift` 拆出 `AdbModel.swift` / `AdbSections.swift`，约 1620 行。 |
| 5 | sheet 枚举化 | NOT DONE | 本轮未在范围；`closeOtherSheets(except:)` 字符串互斥和 View 闭包仍在。风险：新增 sheet 易漏互斥/同帧 present。 |
| 6 | 裸 Task 收敛 | PARTIAL | 全仓 `Task.detached` 已清零并收回结构化并发/非隔离 async；UI 操作仍有不少 `Task {}` 未绑定生命周期。风险：页面关闭后短任务继续运行。 |
| 7 | shell exit code 判定 | NOT DONE | 仍靠 `Success`/`__RC__0`/错误文案匹配。风险：厂商 ROM/非英文文案误判；ADBKit 已有 shell v2 exit 事件可后续统一。 |
| 8 | 时长格式化抽公共 | DONE (前轮) | `FileFormat.clock` 统一 `SOAP.timecode`/`Double.timecode`。 |
| 9 | MirrorView 裸数字状态 + 轮询 | NOT DONE | scrcpy 状态仍裸数字、窗口/端口仍短轮询。风险：慢/快设备产生延迟或多余轮询。 |
| 10 | Swift 6 严格并发 | PARTIAL | generation 统一为 `GenerationCounter`；所有 `@unchecked Sendable` 逐项补不变量注释；`ADBPtySession` 改 actor、`ADBPairing` 去掉标注。仍停留在 Swift 5 模式 + NSLock，尚未整体迁 actor。 |
| 11 | APK URL streaming | DONE (5.2.4/5.2.5) | 文档已标历史。 |
| 12 | 录屏健壮性 | PARTIAL | 临时文件名改 UUID 前缀、清理失败显性化；仍无进度流/完整超时收尾。 |
| 13 | @Observable 迁移 | NOT DONE | Store 拆分已就位但现在经 `objectWillChange` 全量转发；后续可改按属性追踪。 |
| 14 | Vendor LFS | NOT DONE | Vendor 仍在 git，仓库体积大。 |
| 15 | App 层单测 | NOT DONE | 仅补 ADBKit `CryptoTests` / `PinningTests` / `GenerationCounterTests`；App 层无测试。 |
| 16 | 死代码扫描非阻断 | NOT DONE | `scripts/dead-code.py` 仍 `exit(1)` 当疑似数 >3；未改 CI 门槛。 |
| 17 | xtool.yml placeholder bundleID | DONE | `com.ydero3452.adbtoolkit`。 |

## 其他未修项（原因与风险）

- `MediaPrep` 并发去重：同一文件并发准备可能重复导出；风险是双倍耗时/临时文件。
- 预览“存到相册”保存下采样副本而不是原图：画质损失。
- `enqueueFile`/`writeTempFile` 主线程同步拷贝大文件：大视频入队可能卡主线程。
- `deleteStoredIdentity` “删完再查”非原子：失败可能留下部分 Keychain 状态。
- 同一设备 Stop 与在途 `SetAVTransportURI` 未按设备串行：极端时序可能停止后又被旧请求起播。
- 手写 SPAKE2/Ed25519 非恒定时间：CryptoKit/swift-crypto 无 SPAKE2 原始群运算、SwiftPM 无成熟替代、已链接 OpenSSL 无公开 SPAKE2；风险与局域网一次性配对的暴露面已写入 `FOLLOW-UP.md`。

## Naming
Display name / package / target / bundleID 已统一为 Adb Toolkit / AdbToolkit /
com.ydero3452.adbtoolkit；`CHANGES.md`/`FOLLOW-UP.md` 仅保留历史引用。测试代码路径里残留的
`pingtou` 标签已在 5.3.0 改为正式前缀。

## Reinvented wheels / hand-written
Already good: SwiftTerm (terminal), UPnPCast (DLNA), FlyingFox (HTTP), scrcpy-mobile (mirror/ADB C channel).
5.3.0 评估了 SPAKE2/Ed25519 换库：暂无可直接替换的成熟 Swift 方案，保留手写并记录风险。
Candidates to replace/consolidate next: 手写时长/大小格式化（部分已合到 `FileFormat`）、
SSDP/Bonjour harvesting vs UPnPCast discovery、MD3Kit 自定义组件 vs 原生等价控件。

## Safe to fix now (done previously)
1. Rename PingTou -> AdbToolkit everywhere current.
2. Formal bundleID.
3. AGENTS.md rules for coding agents.
4. This audit + doc status correction.
