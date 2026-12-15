# 后续优化交接清单（FOLLOW-UP）

本文档承接一次代码评审后的改动：**已完成的部分已随本次提交进入仓库**，**未完成的部分**在此逐条交接，供后续在有 Xcode / xtool 的机器上继续。

> 重要前提：本文最初是在**没有 Swift 工具链的 Linux 环境**下写的，当时所有 Swift 改动**未经编译验证**。
> **更新（5.2.5）**：这些改动已并入本地 5.2.4/5.2.5 分支，并用 xtool 完整编译、打包通过；下文保留原始交接内容。
> 其中第 11 项「APK URL 流式读取」也已在 5.2.4 实现，不再处于未完成状态。
>
> **2026-12-14 审计修复轮**：又修了一批状态竞争、取消/泄漏和重复实现（见下表）。
> **更新（5.3.0）**：该批改动已随 5.3.0 在本地用 xtool release IPA 构建通过（零错误零警告）；
> 真机回归仍需按文末步骤验证。

## 2026-12-14 5.3.0 清偿轮

本轮分三批偿还结构债与安全债，均已通过本地
`CFFIXED_USER_HOME=$PWD/.buildhome TMPDIR=$PWD/.buildtmp PATH=$HOME/workspace/tools/bin:$PATH ~/workspace/tools/xtool-net dev build --ipa -c release`
构建（零错误零警告）。本机是 Linux，`ADBKit` 依赖 Apple `Security`/`CryptoKit`，`cd ADBKit && swift test`
仍无法在本机运行；新增的 `PinningTests`、`GenerationCounterTests` 需在 macOS 或 CI 上跑。

### 本轮已完成

1. **TLS 服务端证书 pinning（TOFU）**
   - **2026-12-15 修正**：配对端口（`_adb-tls-pairing._tcp` 的 adbd 配对服务）用的是临时
     自签名证书，与调试端口（`_adb-tls-connect._tcp`）的证书不是同一张。5.3.0 曾从
     `ADBPairing.connectTLS` 提取配对端口 leaf 指纹并随 `PeerInfo` 写入 Keychain，导致正常
     配对后连接调试端口必然误报「设备身份变化」。现已移除 `PeerInfo` 的证书指纹字段。
   - 现行为：配对只负责 SPAKE2/TLS 密钥导出，不提取也不 pin 配对端口证书；手动配对与二维码
     配对成功后删除该 host 的旧指纹（`ADBServerIdentityStore.delete(for:)`）；首次连接调试
     端口在整条握手成功后按 TOFU 记录调试证书指纹并弹首次连接确认，避免把失败连接中的中间人
     写进信任表。
   - `ADBTransportSTLS` 握手时比对；不一致取消认证并抛出
     `ADBError.serverCertificateMismatch`（提示「设备身份变化，请重新配对」），同时停止自动
     重连；弹窗提供「清除旧配对并重新配对」一键入口（清除该 host 旧指纹并打开配对面板），
     二维码配对页也有同样入口。二维码页状态/按钮由同一 `Phase` 驱动，失败时不再显示「已配对」。
   - Keychain service `com.iadb.adb.server-identity`，account 为归一化 host，
     `WhenUnlockedThisDeviceOnly`。键不含端口/服务名：无线调试端口和 mDNS 实例名每次会变，
     IP 不变时调试证书稳定；IP 变化/换网后按首次连接 TOFU 重新记录，不按序列号跨 IP 绑定。
   - 「关于 › 清除配对数据」同时删除全部 pin；新增空值/错误校验，删除失败汇总上报。
   - **局限**：只覆盖 Swift `ADBTransportSTLS` 通道；scrcpy-mobile 的 adb-mobile C 通道自己做
     TLS，本次管不到，镜像通道仍没有服务端 pinning。
   - **真机验证（2026-12-15 修正后尚未做）**：① 配对新设备后应直接连上且只记录调试端口指纹；
     ② 用同网段另一台机器伪造同名 `_adb-tls-connect._tcp` 或换掉设备证书，连接应失败并提示
     「设备身份变化，请重新配对」，自动重连停止，点一键入口清旧指纹并可重配；③ 关于页清除
     配对数据后，旧 pin/私钥/历史都被清掉，需重新配对；④ 首次连接（清空 pin 后）应弹首次
     连接确认；⑤ 二维码页配对/连接/失败/已连接四种状态文案与按钮一致。

2. **`upgradeToTLS()` 固定 50ms sleep**
   - 改为 `ADBTLSHandshakeWaiter`：由 URLSession serverTrust challenge 回调在证书校验完成后
     唤醒，取消/15s 超时也会唤醒并抛错；固定延时已删除。

3. **私钥存储（scrcpy 固定路径约束下的最强保护）**
   - 主身份仍是 Keychain 里的 `SecKey`（新生成时 `WhenUnlockedThisDeviceOnly`），证书同样
     仅本机可用。
   - 镜像启动时 `prepareMirrorIdentity` 才导出临时 PEM/公钥到 `Documents/.android/`：
     每项都回读确认 `isExcludedFromBackup == true`、目录 0700、私钥/公钥 0600、
     `.completeFileProtection`；任一保护落实失败就删除残留并拒绝启动镜像。
   - 镜像停止/启动时删除磁盘副本；崩溃残留下次启动清理。
   - **做不到的部分**：scrcpy-mobile 的 adb-mobile 只认 `Documents/.android/adbkey`，且随
     `Vendor/` 预编译，不修改 ScrcpyBridge/adb-mobile 无法改成内存传密钥。因此镜像运行期间
     私钥仍会短暂落盘；`UIFileSharingEnabled` 下 Documents 暴露给「文件」App，虽然 `.android`
     是隐藏目录且有 0600 + 数据保护，仍属于残余风险。彻底方案是改 ScrcpyBridge 让 adb-mobile
     从内存接收密钥，待后续做。

4. **`try?` 吞错误显性化**
   - 用户可见路径（连接信息/应用列表、目录创建/检查、上传清理、触摸/文字输入、录屏、安装、
     冻结/恢复、应用详情、清缓存、屏幕常亮、进程结束、截图/抽帧、本机文件删除/读取、预览下载、
     镜像音量/息屏、投屏停止/续播/选片、WebDAV/进程扫描之外的批量探测等）改为 `do/catch`，
     复用控制台日志 + `AppNotice`/状态文本显示原因。
   - 纯内部清理（临时文件删除、FileHandle 关闭、流关闭、取消后的 sleep、缓存写回失败）
     保留 `try?` 并补注释说明为何可忽略。

5. **手写 SPAKE2 / Ed25519 的成熟库评估**
   - 查过现有依赖与 Apple 生态：CryptoKit / swift-crypto 提供 Ed25519 签名验签和 X25519
     密钥交换，但不暴露任意群点的标量乘/点加，无法直接实现 ADB 配对所需 SPAKE2；SwiftPM
     生态没有成熟维护的 SPAKE2 包；仓库已链接的 OpenSSL（Vendor 里为 adb-mobile 预编译）
     也没有公开 SPAKE2 API。结论：本轮不换库，保留手写实现。
   - **风险如实记录**：`EdPoint.scalarMult` 是按位分支的 double-and-add（秘密标量位控制是否
     执行 `add`），不是常数时间；`reduceModL`/域运算也存在与输入相关的执行路径。配对时
     同网段攻击者若能精确测量握手耗时，理论上可做计时侧信道分析。实际暴露面：配对只在用户
     打开安卓「无线调试 › 使用二维码/配对码」期间进行，端口短期开放，需要攻击者在同一局域网
     且主动参与握手，配对码 6 位/二维码密码一次性消耗，成功/失败后配对服务关闭；与「配对后
     冒充服务端」相比利用条件苛刻，但仍不是常数时间实现。后续若要彻底解决，应移植
     BoringSSL 的 constants-time SPAKE2 或手写常数时间 Montgomery ladder，并重新跑配对。
   - 局限仍需记住：Ed25519 只用于 SPAKE2 群运算；ADB 设备认证签名是 RSA-SHA1
     （`ADBCrypto.sign`），不是 Ed25519。

6. **拆分 `AdbModel`**
   - 新增 `ConnectionStore`（发现/连接/配对/历史/镜像身份/清配对/网段扫描）、
     `FileStore`（远端目录/路径/缩略图/本机文件）、`AppStore`（应用列表/安装/冻结/详情/权限/
     清缓存/导出）、`LogcatStore`（日志流/筛选/导出）、`TransferStore`（下载/上传/预览）。
   - `AdbModel` 保留共享终端/设备/录屏状态和转发入口（`objectWillChange` 由各 Store 转发），
     设备操作在 `DeviceModel.swift` 扩展；`AdbView.swift` 拆成 `AdbModel.swift` +
     `AdbView.swift` + `AdbSections.swift`（配对面板独立为 `AdbPairingSheet`）。
   - 行为保持不变，仅搬移代码；`AdbView.swift` 从 3160 行降到约 1620 行，模型代码
     不再堆在视图文件里。

7. **并发收敛**
   - 全仓 `Task.detached` 清零：`Discovery` 改为 `async let` 结构化并发；图片解码/字幕读盘/
     抽帧写盘改为非隔离 async 辅助函数或 `ImageDownsample.*Async`。
   - `generation` 防竞态统一为 `GenerationCounter`（ADBKit 公开，App 与
     `ADBDeviceDiscovery`、Cast 扫描/播放、连接/目录/端口扫描/应用详情/日志会话共用）。
   - 所有 `@unchecked Sendable` 均补了不变量注释；`ADBPtySession` 改 `actor` 消除了标注，
     `ADBPairing` 无状态，直接去掉 `Sendable`。

8. **其他**：`Info.plist` 营销版本升 `5.3.0`；ADBKit 俄语注释统一译为中文，业务代码中残留的
   英文注释同步中文；测试代码路径里的 `pingtou` 标签改为正式 bundle 前缀。

### 本轮未修（保留原因与风险）

- **sheet 枚举化（P1-5）**：仍未把 10+ 个 sheet 改成 `enum ActiveSheet`；现有
  `closeOtherSheets(except:)` 字符串互斥和模型反向闭包仍在。风险：新增 sheet 容易漏写互斥，
  dismiss/present 同帧问题靠延时规避。
- **裸 `Task {}` 收敛（P1-6）**：本轮只清掉 `Task.detached`，大量 UI 操作 `Task {}` 仍未
  绑定到生命周期属性；页面关闭后短任务仍可能继续跑。长任务（下载/上传/安装/预览/日志/
  重连）已有保存和取消。
- **shell exit code 判定（P1-7）**：仍靠 `Success`、`__RC__0`、`error/denied/unable`
  文本判断；厂商 ROM 改文案或非英文系统会误判。ADBKit 已有 shell v2 exit 事件，后续再统一。
- **MirrorView 状态枚举 + 固定轮询（P1-9）**：scrcpy 状态仍用裸数字和短轮询；网络慢/快时
  只是延迟或多余轮询，不影响正确性。
- **Swift 6 严格并发（P1-10）**：仍是 Swift 5 语言模式 + 锁/`@unchecked Sendable` 组合；
  已标注不变量并收敛 `ADBPtySession`，但尚未整体迁 actor，数据竞争仍靠人工审查。
- **MediaPrep 并发去重**：相同文件并发准备仍可能导出两份；风险是重复耗时/临时文件占用。
- **预览“存到相册”保存下采样副本**：图片预览存相册仍是 4096 长边图，不是原图；画质有损。
- **`enqueueFile`/`writeTempFile` 主线程拷贝大文件**：投屏入队大视频时仍可能卡主线程；
  后续需改流式复制或后台队列。
- **`deleteStoredIdentity` 非原子**：仍是先删除再检查 Keychain；失败时可能留下部分状态。
- **同一设备 Stop 与在途 `SetAVTransportURI` 串行**：极端时序下电视可能被旧请求重新起播；
  需要按设备串行投屏请求队列。
- **录屏健壮性（P2-12）**：`shell()` 已有局部超时选择，但录屏仍无进度流；远端临时文件用
  UUID 前缀降低撞名，失败清理已加强，超时/断线收尾仍可继续完善。
- **`@Observable` 迁移（P2-13）**：拆分 Store 已就位，但 SwiftUI 观察仍是 `ObservableObject`
  + 全量转发，尚未按属性追踪，性能优化留待后续。
- **Vendor LFS（P3-14）**：仓库体积仍大，未迁 LFS。
- **App 层单测（P3-15）**：仍无 App 层测试；仅补了 ADBKit 的 `PinningTests`/
  `GenerationCounterTests`。
- **死代码脚本非阻断（P3-16）**：`scripts/dead-code.py` 仍 `exit(1)` 当疑似数 >3；
  如需非阻断需单独改 CI/脚本。

## 2026-12-14 本轮修复（未编译验证）

| 位置 | 改动 |
| --- | --- |
| `WebDAV.swift` | PROPFIND 改用 `XMLParser`，不再用正则切 XML；href 保留百分号编码，修复空格/中文文件名无法下载；`browse` 加请求代号，防止旧目录结果覆盖新目录 |
| `CastModel.swift` | 投屏动作加 `playbackGeneration`，停止/切歌后在途的 `play`、换主设备、补投不再把状态点亮；轮询在 await 后复查取消，停止后不会自动续播 |
| `CastModel.swift` | 播完不循环时关掉本地媒体服务；音量滑杆拖动期间忽略轮询值，松手按起点值判断是否真的需要下发 |
| `CastModel.swift` / `FileFormat.swift` | `Double.timecode`、`SOAP.timecode` 合并到 `FileFormat.clock`；`MediaKind` 合并扩展名/MIME/DLNA flags；删除重复 `humanSize` |
| `FilePreview.swift` | 下载进度用列表里的文件大小补 total；拉图/拉文件完成后复查取消与连接代号；翻页任务可取消；`Int64` 转换改为 `clamping` |
| `TerminalPane.swift` | 重连后补发上次的行列尺寸；写泵失败时转入断开状态，不再静默吞按键 |
| `MediaPrep.swift` | 导出轮询在 sleep 期间被取消时也会 cancel 导出并删除目标文件 |
| `AdbView.swift` / `AdbExtras.swift` | 发现失败重建只保留一个任务；触摸命令串行化，连点不会乱序；输入被拒绝时保留文本框；下载进度补 total；断开时取消预览任务；换设备清空性能卡 |
| `MD3Kit.swift` | 对话框点任一动作后自动收起；删除未使用的 `MDNavigationBar`；Toast 抽成 `MDToast` |
| `SSDP.swift` | `IP_MULTICAST_IF` 改传 `in_addr`，Wi-Fi 出接口绑定真正生效 |
| `ADBKit` | 删除无用的 `skipChecksum` 状态与 `isValid(skipChecksum:)`；两个 mDNS 解析器共用 `NWEndpointHost`；DER 长度解析防溢出；GCM 失败不推进序号；Ed25519 拒绝非规范 y、`doubled()` 先归约；新增 `CryptoTests`（基点/群阶/GCM/配对码，本轮未跑 `swift test`） |

**仍待处理**：TLS pinning 与 `upgradeToTLS` 已在 5.3.0 完成；其余
`MediaPrep` 并发去重、预览图片“存到相册”保存的是下采样副本而不是原图、
`enqueueFile`/`writeTempFile` 仍在主线程同步拷贝大文件、`deleteStoredIdentity` 的“删完再查”
非原子、同一台设备上的 Stop 与在途 `SetAVTransportURI` 没有按设备串行仍未修（见 5.3.0 节）。

---

## 一、本次已完成的改动（需重点测试）

| # | 文件 | 改动 | 测试要点 |
| --- | --- | --- | --- |
| 1 | `MediaServer.swift` | 投屏本地 HTTP 路径 `/m/1`、`/m/2` 自增序号 → `/m/<UUID>` 随机 token；删掉 `counter` 字段 | 投屏能正常播；同网段访问 `/m/1` 应 404，只有拿到本次 UUID 的电视能拉流 |
| 2 | `AdbExtras.swift` `prepareMirrorIdentity` | 给 `Documents/.android` 目录加 `isExcludedFromBackup = true`，私钥不随 iCloud/iTunes 备份外泄 | **重点测镜像能正常启动**（scrcpy 仍能读到 `adbkey`）；路径本身未改（scrcpy-mobile 固定读该路径） |
| 3 | `AdbExtras.swift` `clearPairingData` | 改为「尽力清理 + 汇总失败项」：任何一步失败不再中途 `return`，全部执行完再统一报错 | 「关于」页点清除配对数据：正常应提示已清除；人为制造失败（如文件被占用）应提示哪几项没删干净，而不是静默跳过 |
| 4 | `AdbView.swift` | 应用列表、文件列表、logcat、控制台 4 处 `VStack` → `LazyVStack` | 装几百个应用 / 进上千文件的目录，滚动应明显更流畅；空态提示（"没有匹配的应用"等）仍正常显示 |
| 5 | `README.md` | 修正目录结构（`ADBCore` → 独立包 `ADBKit`）、构建命令（去掉不存在的 `setup-toolchain.sh` / `cd PingTou`）、CI 描述（实际不出 IPA）、`swift test` 路径（需 `cd ADBKit`）、"不用系统 Slider"的不实表述 | 照 README 能走通 |
| 6 | `CHANGES.md` | 顶部加时效说明：该文档记录的是 5.0.96 那次重构，结构已演进，以 README 为准 | — |

> 协议层 `ADBKit/` **未改动**，`cd ADBKit && swift test` 应照常通过（31 个用例）。

---

## 二、未完成项（按优先级）

### P0 · 安全（需编译验证，建议优先）

#### ~~1. TLS 服务端证书 pinning（TOFU）~~（5.3.0 已完成，见上）

- **现状**：`ADBTransportSTLS.swift:405-411` 对 serverTrust 无条件 `URLCredential(trust:)`；`ADBClient.swift:71` 注释自认不校验设备身份；`ADBPairing.swift:232-239` verify block 直接 `completionHandler(true)`。
- **风险**：配对后的普通连接没有服务端身份校验，同网段设备注册同名 mDNS 即可冒充已配对设备（README 自己也写了"广播名谁都能注册"）。
- **建议做法**：
  1. 配对成功时（`ADBPairing.pairValidated` 之后）从对端证书提取 SHA-256 指纹，以 `host` 或设备 id 为 key 存入 Keychain；
  2. `ADBTransportSTLS.handleChallenge` 的 serverTrust 分支提取 leaf 证书指纹，与存储值比对，不一致则 `cancelAuthenticationChallenge` 并抛出明确错误（"设备身份变化，请重新配对"）；
  3. 首次连接（无存储指纹）时按 TOFU 记录并提示用户确认。
- **注意**：提取指纹用 `SecTrustCopyCertificateChain` → `SecCertificateCopyData` → SHA256；NWConnection 侧配对走的是 `sec_protocol_metadata`，verify block 的第二个参数就是 `sec_trust_t`（当前代码用 `_` 忽略了），可从那里取。
- **局限**：只能管 Swift 的 ADB 通道，scrcpy-mobile 的 adb-mobile C 通道自己做的 TLS 管不到，文档里要如实说明。

#### ~~2. `upgradeToTLS()` 用固定 50ms sleep 赌握手~~（5.3.0 已完成，见上）

- **现状**：`ADBTransportSTLS.swift:152-164` 调 `task.startSecureConnection()` 后 `sleep(50ms)` 就认为 TLS 好了。
- **风险**：慢设备 / 高延迟 / 冷启动下 50ms 不够，随机性故障。
- **建议**：改用 `ADBURLSessionDelegateProxy` 等 streamTask 的安全连接完成事件（或握手后的首个读操作自然阻塞），用 continuation 精确唤醒，去掉固定延时。需在有 xtool 的机器上验证时序。

#### ~~3. 私钥落盘位置（本次只做了"排除备份"）~~（5.3.0 已加强并写明约束，见上）

- **现状**：`Documents/.android/adbkey` 路径受 scrcpy-mobile 限制改不了，本次已加 `isExcludedFromBackup`。
- **彻底方案**：改 `ScrcpyBridge`，让 adb-mobile 通道从内存接收密钥，不落盘。工作量大，放长期。

### P1 · 架构与可维护性（工作量大，需编译验证）

#### ~~4. 拆分 `AdbModel`（God Object）~~（5.3.0 已完成，见上）

- `AdbView.swift:8-1108` 约 1100 行、全项目 115 个 `@Published`，一个类管发现/连接/配对/文件/应用/日志/截图/录屏/安装/遥控/终端；另有 5 个 `extension AdbModel` 散在 `AdbExtras.swift` / `LocalFiles.swift` / `FilePreview.swift`。
- 建议按领域拆 `ConnectionStore` / `FileStore` / `AppStore` / `LogcatStore` / `TransferStore`，`AdbView.swift` 拆成 `AdbModel.swift` + `AdbView.swift` + `AdbSections.swift`。
- **这是其余架构改动的前置**，先做。

#### 5. sheet 枚举化

- `closeOtherSheets(except: "qr")` 用裸字符串互斥（`AdbView.swift:59-66`），同一 View 挂 10+ 个 sheet（`:1285-1311`），Model 里还存 `closeQRPairing` / `qrPairingOpen` 两个闭包反向读写 View 的 `@State`（`:69-70`、`:1313-1314`）。
- 改成 `enum ActiveSheet: Identifiable` + 单个 `@State var activeSheet` + `.sheet(item:)`，删掉 Model 里的闭包回调。

#### 6. 152 处裸 `Task {}` 收敛

- 典型：`AdbView.swift:237-241` 发现失败的重试 Task 会重复堆积（`stopDiscovery()` 取消不到它）；`:1318-1325` `.onAppear` 的 8 秒自动重连 Task 页面关了还在跑；`AdbExtras.swift:180-183` 停止录屏的裸 Task。
- 建议：长任务保存到属性并在 `disconnect` / `.onDisappear` cancel；视图级任务改用 `.task {}`。

#### 7. shell 结果改用 exit code 判定

- 现状：55 处 `try? await client.shell(...) ?? ""` 静默吞错；成功判定靠 `text.contains("Success")`（`AdbExtras.swift:348`）、`contains("__RC__0")`（`:752,757`）、`contains("error"/"denied"/"unable")`（`:238`）。厂商 ROM 改文案或非英文系统就会误判。
- 建议：封 `runShell(_:) -> (stdout, exitCode, error)`，`shellV2EventStream`（`ADBClient.swift:226`）已能拿 `ShellEvent.exit`，用它做主判据；字符串匹配只用于生成"人话提示"；整体删掉 `__RC__` 那套。

#### 8. 时长格式化抽公共（已完成）

- `SOAP.timecode` 与 `Double.timecode` 已合并到 `FileFormat.clock`。中文"X 小时 Y 分"和
  "Xh Ym" 只服务各自一处状态行，没再抽公共入口，避免为两个不同文案造一层抽象。

#### 9. `MirrorView` 裸数字状态 + 轮询

- `MirrorView.swift:145-185` `switch status` 用 `case 0/3/5/7` 表示 scrcpy 状态；`:101-111` `startRaisingWindow()` 80×250ms 短轮询；`MediaServer.swift:81-87` 150×20ms 轮询等端口。
- 建议桥接层暴露 `enum ScrcpyStatus: Int` 和窗口就绪回调；HTTPServer 用启动完成闭包/异步序列；去掉固定延时。

#### 10. Swift 6 严格并发（长期，部分进展见上）

- 工具链声明 6.0 但 `Package.swift:70`、`ADBKit/Package.swift:19` 都设 `.swiftLanguageMode(.v5)`，19 处 `@unchecked Sendable`，靠 `NSLock` 手工保护可变状态（如 `ADBTransportSTLS.swift:109` 的 `public var skipChecksum` 实际靠锁读写，接口在撒谎）。
- 逐步把 transport / router 改 `actor`，每处 `@unchecked Sendable` 补不变量注释。放最后。

### P2 · 性能与内存

#### ~~11. APK 安装改 URL 流式读取（**已在 5.2.4/5.2.5 完成，以下为历史方案**）~~

- **现状**：`AdbExtras.swift:316-320` `Data(contentsOf:)` 整包读进内存、上限 200MB；`ADBClient.swift:572` 签名是 `installApkStreaming(_ apk: Data)`。iOS 上 200MB 极易被 jetsam 杀掉。
- **方案**（未经编译验证，按此实现）：

  在 `ADBClient.swift` 把 `sendServiceBytes` 的"分块 + 等 OKAY"逻辑抽成接受 chunk 闭包的版本：

  ```swift
  private func sendServiceBytes(_ data: Data, over stream: ADBStream) async throws {
      var offset = 0
      try await sendServiceChunks(over: stream) {
          guard offset < data.count else { return nil }
          let end = min(offset + Self.syncChunkSize, data.count)
          defer { offset = end }
          return Data(data[offset..<end])
      }
  }

  /// 逐块写服务流，每块等一个 OKAY；APK 流式安装与文件上传共用。
  private func sendServiceChunks(
      over stream: ADBStream,
      nextChunk: () throws -> Data?
  ) async throws {
      let payloadLimit = min(Int(maxData), Int(ADBMessage.maxPayload))
      guard payloadLimit > 0 else {
          throw ADBError.protocolError("Invalid negotiated maxData: \(maxData)")
      }
      while let chunk = try nextChunk(), !chunk.isEmpty {
          try Task.checkCancellation()
          var offset = 0
          while offset < chunk.count {
              let end = min(offset + payloadLimit, chunk.count)
              try await stream.write(Data(chunk[offset..<end]))
              acknowledgementLoop: while true {
                  let ack = try await stream.readMessage(timeout: 30)
                  switch ack.commandType {
                  case .ready: break acknowledgementLoop
                  case .write:
                      try await stream.sendReady()
                      try stream.deferServiceMessage(ack)
                  case .close:
                      await stream.acknowledgeRemoteClose()
                      throw ADBError.connectionClosed
                  default:
                      throw ADBError.protocolError("Expected transport OKAY after WRTE")
                  }
              }
              offset = end
          }
      }
  }
  ```

  新增 URL 版本，并把原 `installApkStreaming(_ apk: Data)` 里的"读输出循环"抽成 `readInstallOutput(over:)` 复用：

  ```swift
  public func installApkStreaming(
      from url: URL, fileSize: Int64, flags: String = "-r"
  ) async throws -> String {
      let stream = try await openStream(
          destination: "exec:pm install \(flags) -S \(fileSize)")
      do {
          let handle = try FileHandle(forReadingFrom: url)
          defer { try? handle.close() }
          try await sendServiceChunks(over: stream) {
              let data = try handle.read(upToCount: Self.syncChunkSize)
              return (data?.isEmpty ?? true) ? nil : data
          }
          return try await readInstallOutput(over: stream)
      } catch {
          try? await stream.close()
          throw error
      }
  }
  ```

  调用方 `AdbExtras.swift:316` 改为：

  ```swift
  let fileSize = (try? FileManager.default.attributesOfItem(atPath: localURL.path))?[.size] as? Int ?? 0
  if fileSize > 1024 {
      do {
          // 直接按文件流式读取，不把整包读进内存，200MB 上限随之取消
          text = try await client.installApkStreaming(
              from: localURL, fileSize: Int64(fileSize), flags: flags
          ).trimmingCharacters(in: .whitespacesAndNewlines)
          streamed = true
      } catch is CancellationError {
          notice = AppNotice(title: "安装", message: "已取消安装")
          return
      } catch {
          append("流式安装没走通（\(error.localizedDescription)），改用推送方式")
      }
  }
  ```

- **验证**：装一个 >200MB 的 APK，看内存峰值是否稳定、能否装成功。

#### 12. 录屏健壮性

- `AdbExtras.swift:236` 阻塞式 `screenrecord --time-limit N` 且 `shell()` 默认无超时、无进度；停止只是发裸 Task 的 `pkill -2`（`:180-183`）；远端文件名用秒级时间戳（`:199,235`），同秒会冲突，失败时远端文件可能残留。
- 建议：`shell` 显式给超时；用 `shellV2EventStream` 做进度；远端文件名换 UUID；`defer` 保证清理远端临时文件。

#### 13. `@Observable` 迁移

- 115 个 `@Published` + `@ObservedObject` 观察整个 model，任一属性变化都重算 `body` 及所有计算属性。iOS 17 起步可直接用 `@Observable` 按属性追踪。
- **依赖第 4 项拆分完成后做**，否则只是把 God Object 换个宏。

### P3 · 工程

#### 14. Vendor 二进制迁 Git LFS

- `Vendor/scrcpy-mobile/libs/` 88MB（单个 `libprotobuf.a` 30.9MB），仓库 139MB。建议 Git LFS 或按 tag 下载 + SHA256 校验（可复用 `scripts/rebuild-ffmpeg.sh` 思路）。

#### 15. 补 App 层单测

- 现有 31 个用例、345 行全在 `ADBKit` 纯逻辑；App 层约 1.5 万行零测试。优先给降级链、安装结果判定、路径处理（`joined`/`parentDir`/`uniqueDestination`）、自动重连状态机补纯逻辑单测，不需要真机。

#### 16. 死代码扫描改非阻断

- `scripts/dead-code.py` 用正则猜"零引用"，自承认有白名单误报，却作为 CI 硬门槛（疑似数 >3 就 `exit 1`）。建议只报告不阻断。

#### 17. `xtool.yml` 占位 bundleID

- 当前 `bundleID: com.example.PingTou`，签名时必须改。建议在 README 签名章节强调，或改成正式值。

---

## 三、一条评审意见的修正（重要）

评审报告里曾说"`NSBonjourServices` 列了 16 个服务类型，含 airplay/raop/googlecast/spotify-connect 等与功能无关的项，建议精简"——**复核后这条不成立，不要照做**。

`BonjourHarvest.swift:23-37` 确实在浏览这些服务（`_airplay._tcp`、`_googlecast._tcp`、`_dial._tcp`、`_spotify-connect._tcp` 等），用途是**先把电视的 IP 捞出来**，再交给 SSDP / 端口探测（注释原文："AirPlay、Cast、DIAL 设备通常都会广播"）。这些服务类型是投屏设备发现的"诱饵"，与 `pack.py` 的声明是一一对应的。

**删掉会导致部分电视的 IP 捞不到、投屏发现能力下降。** `pack.py` 的 `NSBonjourServices` 保持现状，App Store 审核时准备好"用于发现局域网投屏设备"的说明文案即可。

---

## 四、建议的验证步骤

```sh
# 1. 协议层单测（本次未改 ADBKit，应全绿）
cd ADBKit && swift test

# 2. 构建（Linux + xtool）
script -qec "xtool dev build -c release --ipa"
python3 pack.py
```

真机上重点测：

1. **投屏**：能正常发现电视并播放；用另一台设备访问 `http://<手机IP>:<port>/m/1` 应 404（UUID 生效）。
2. **镜像**：进入实时镜像能正常出画面、能触摸（排除备份不影响 scrcpy 读 `adbkey`）。
3. **清除配对数据**：「关于」页操作后提示正确；Keychain 身份、磁盘 `adbkey`、历史记录都被清掉。
4. **列表性能**：装几百个应用、进上千文件的目录，滚动流畅，空态提示正常。
5. **logcat / 控制台**：大量输出时滚动不卡，内容正常。

如编译报错，优先检查：`AdbExtras.swift` 的 `clearPairingData`（`ADBError.cryptoError` 需 `import ADBKit`，已有）、`prepareMirrorIdentity`（`URLResourceValues` / `setResourceValues`）、`MediaServer.swift` 的 `UUID`。

---

## 五、建议的改造顺序

1. 跑验证步骤，确认本次 6 项改动无回归
2. 做 P0 的 TLS pinning 和 `upgradeToTLS`（需真机反复测连接）
3. 做 P2-11 APK 流式（方案已给，收益明确）
4. 拆 `AdbModel`（P1-4），再做 sheet 枚举化、Task 收敛、`@Observable`
5. shell exit code 判定、录屏健壮性
6. Vendor LFS、补单测、死代码脚本非阻断
7. Swift 6 严格并发迁移（独立排期）
