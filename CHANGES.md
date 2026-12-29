# 本次改动清单

## 5.4.1

- 重做投屏控制与设备选择、镜像悬浮控制布局，改用轻量玻璃面板；保留播放、音量、发现和停止操作。

## 5.4.0

- 首页工具台重新设计：改为轻量的非 Material 视觉，突出设备连接状态与常用功能入口。
- ADB、投屏、远程桌面、局域网扫描、文件共享、摄像头、打印、家庭自动化和种子下载等入口保持原有业务流程；功能页导航栏统一使用不透明系统背景，减少与首页视觉的割裂。

## 5.3.9

- 日志页支持组合过滤：普通关键字按全文匹配，并支持 `tag:`、`pid:`、`level:`、`msg:` 条件；多个条件按 AND 组合。
- 日志行统一解析 `threadtime` 的级别、PID、Tag 和正文，级别过滤不再依赖空格格式，适配不同 Android 版本的输出间距。

> **时效说明**：本文记录的是 `5.0.96` 那次「把 ADBCore 拆成独立 target」的改动，仅作历史记录保留。
> 此后协议层已进一步抽成**独立 SwiftPM 包 `ADBKit/`**（不再是 `Sources/PingTou/ADBCore`，也不再靠
> `exclude: ["ADBCore"]` 排除同目录）；CI 也改为只跑 `cd ADBKit && swift test`、不出 IPA。
> 目录结构、构建与测试命令以 [`README.md`](README.md) 为准。

改动基于仓库 `main` 分支（`MARKETING_VERSION = 5.0.96`，与 `AdbToolkit-5.0.96-source.zip` 同源）。
共 8 个文件被修改、5 个文件新增。

## 一、新增：协议层独立 target + 单元测试

`Sources/PingTou/ADBCore` 原本混在 App target 里，而 App target 会链接 `Vendor/` 下针对
`iphoneos arm64` 预编译的静态库，导致任何测试都无法在 macOS 或模拟器上跑起来。

现在把它拆成独立 target `ADBKit`：

- 只依赖 Foundation / Network / Security / CryptoKit / os，不碰 Vendor
- `PingTou` 依赖 `ADBKit`，通过 `exclude: ["ADBCore"]` 避免同目录被编两次
- 新增 `ADBKitTests` 测试 target

因为读写的是同一批源文件，`ADBKit` 也会被打包进 App，行为与之前一致。

### 新增文件

| 文件 | 覆盖内容 |
| --- | --- |
| `Tests/ADBKitTests/ADBMessageTests.swift` | 24 字节头布局、小端字节序、解析往返、短缓冲拒绝、magic 校验、CRC 求和、CONNECT banner / OPEN 目标 / RSA 公钥的 NUL 结尾、控制消息无负载 |
| `Tests/ADBKitTests/ADBCommandTests.swift` | 七种命令的线上常量、四字码（CNXN/OPEN/OKAY…）、magic 取反关系 |
| `Tests/ADBKitTests/ShellQuoteTests.swift` | `adbShellQuote` 的单引号转义、命令分隔符、`$()`/反引号、通配、空串、换行、非 ASCII、前导减号 |
| `Tests/ADBKitTests/ADBStreamInboxTests.swift` | 先进先出、终止后先取空再抛错、消费方停摆时的消息上限与字节上限 |

测试里的协议常量写成字面量，而不是引用被测代码自己的常量 —— 否则代码改错时两边一起错。

## 二、修复：`ADBStream` 的无界缓冲

`Sources/PingTou/ADBCore/ADB/ADBStream.swift`

原来 `push()` 里只有 `messages.append(message)`。只要某个 stream 的消费方提前退出
（视图消失、错误路径丢弃），设备端继续推送就会一路占内存，直到被系统杀掉且不留痕迹。

现在加上上限：4096 条消息 或 16 MiB 负载，先到者生效。超限时把流置为终止错误
（`ADBError.protocolError`），让问题以异常形式暴露；同时在出队时同步扣减字节计数。

## 三、可见性：`adbShellQuote` 改为 public

`Sources/PingTou/ADBCore/ADB/ADBClient.swift`

模块拆分后，`AdbExtras.swift`（18 处）和 `AdbView.swift`（9 处）仍需要它。
行为未变，只是加了 `public` 和说明注释。

## 四、新增 `import ADBKit`

拆模块后，这 5 个文件用到了 `ADBKit` 的公开符号，各加一行导入：

`AdbExtras.swift`、`AdbView.swift`、`FilePreview.swift`、`LocalFiles.swift`、`QRCodePairingView.swift`

## 五、收紧 ATS

`pack.py`

```diff
- "NSAllowsArbitraryLoads": True,
  "NSAllowsLocalNetworking": True,
```

ATS 对 IP 字面量本来就不生效，局域网明文 HTTP 由 `NSAllowsLocalNetworking` 覆盖。
全局关闭 ATS 属于无必要的放宽。

## 六、新增 CI

`.github/workflows/ci.yml`

- `tests` 任务：`macos-14` 上 `swift test --parallel`，只构建 `ADBKit` 及其测试
- `build` 任务：下载 `xtool.app.zip`（可执行文件在 `xtool.app/Contents/MacOS/xtool`），
  `xtool build` → `python3 pack.py` → 上传 `PingTou-unsigned.ipa` 产物

## 七、README 增加「开发与测试」一节

说明 xtool 构建方式、`swift test` 的适用范围、测试放在哪。

---

## 怎么验证

```sh
swift test          # 12 个用例，不需要设备、不需要 Mac 上的 Xcode 工程
xtool build && python3 pack.py
```

推上 GitHub 后 Actions 会自动跑这两步。由于这边没有 Swift 工具链，
**编译结果我没能实际验证**，如果 CI 或本地报错，把报错贴给我，我直接改。

---

## 补充（应用这份改动时实际发现的问题）

1. 拆 target 后有三个符号还是 `internal`，App target 直接编译失败，已补 `public`：
   - `ADBCrypto.adbPublicKey()`、`ADBCrypto.exportPrivateKeyPEM()`
   - `DiscoveredDevice` 的成员初始化器（合成的是 internal，补了显式 `public init`）
   - `FileEntry` 同上
2. CI 的 `tests` 任务不能跑 `swift test`：SwiftPM 会连带构建 PingTou target，
   而它链接 Vendor 下 iphoneos arm64 的静态库，在 macOS runner 上必然链接失败。
   已改成 `swift build --target ADBKit`。
3. CI 的 `build` 命令原来写的是 `xtool build`，xtool 1.24 没有这个子命令，
   已改成 `xtool dev build -c release --ipa`。
4. 单元测试文件保留，但在根包内执行不了；要真跑得把 ADBCore 抽成独立 SwiftPM 包。
