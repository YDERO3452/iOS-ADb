<div align="center">

# Adb Toolkit

iOS 上直接控制安卓设备的 ADB 工具箱。无线 ADB 与实时镜像为主体，DLNA 投屏作为附属能力保留。

<p>
  <img src="https://img.shields.io/badge/Platform-iOS%2017%2B-000000?style=flat-square&logo=apple&logoColor=white" alt="Platform" />
  <img src="https://img.shields.io/badge/Swift-6.0-FA7343?style=flat-square&logo=swift&logoColor=white" alt="Swift" />
  <img src="https://img.shields.io/badge/UI-Material%20You-6750A4?style=flat-square&logo=materialdesign&logoColor=white" alt="Material You" />
  <img src="https://img.shields.io/badge/Core-scrcpy-1F2937?style=flat-square" alt="scrcpy" />
  <img src="https://img.shields.io/badge/Build-xtool-4B5563?style=flat-square" alt="xtool" />
</p>

<p>
  <img src="https://img.shields.io/github/v/release/YDERO3452/iOS-ADb?style=flat-square&color=6750A4&label=release" alt="Release" />
  <img src="https://img.shields.io/github/stars/YDERO3452/iOS-ADb?style=flat-square&color=6750A4" alt="Stars" />
  <img src="https://img.shields.io/github/issues/YDERO3452/iOS-ADb?style=flat-square&color=6750A4" alt="Issues" />
  <img src="https://img.shields.io/badge/License-MIT-yellow?style=flat-square" alt="License" />
</p>

<a href="https://github.com/YDERO3452/iOS-ADb/releases/latest">
  <img src="https://img.shields.io/badge/下载_IPA-6750A4?style=for-the-badge&logo=apple&logoColor=white" alt="Download" />
</a>

<sub>未签名 IPA，需自行签名安装。安卓端不需要安装任何辅助 App。</sub>

</div>

---

## 功能

### 连接与配对

- mDNS 服务发现（`_adb._tcp` / `_adb-tls-connect`）
- 5555 端口扫描、历史记录、自动重连
- Android 11+ 无线调试配对码（SPAKE2 + TLS）
- 本机生成 `WIFI:T:ADB;S:…;P:…;;` 二维码供对方扫描

### 设备与应用

- 型号、序列号、系统、CPU 架构、存储/内存、温度、电量、分辨率、局域网 IP、运行时长
- 应用列表与搜索、详情（版本/目标 SDK/安装更新时间/APK 路径/数据目录大小）、强停、冻结/恢复、暂停/恢复（suspend）、清缓存、清除数据、卸载
- 运行时危险权限（已授予/未授予）逐个授予与撤销，操作后回读设备状态确认；系统应用、特殊/固定权限给出不可操作提示
- 导出 APK（含 split APK），导出的 base + split 可多选直接回装

### 文件与日志

- 目录浏览、上传、下载、重命名、删除、新建文件夹
- 点文件行直接预览：图片全屏可缩放、可前后翻同目录其它图片；视频下载后内嵌播放；文本 / PDF / Office / 压缩包交给系统 QuickLook
- 预览与保存分开：行内按钮下载到「文件」，下载完弹出系统分享面板，媒体文件可一键存相册
- 上传与下载都有进度和取消，取消上传会清掉设备端的半截文件
- 「文件」页顶部有「本机」入口，列出 App 内所有下载 / 截图 / 录屏，可直接预览、分享、删除
- 「文件」页顶部「SMB」入口：访问局域网电脑的 SMB 共享（Bonjour `_smb._tcp` 发现或手动 IP，Guest 免密/匿名/账号登录，密码存 Keychain），收藏/最近连接、可填共享名绕过 IPC$ 枚举限制、按配置文件扩展名过滤、文本预览（前 256KB，UTF-8/GB18030）、下载到本机并分享（大文件流式分块写盘，进度条显示已下载/总大小/断点续传标记，取消或失败保留 `.part` 续传，后台宽限期继续、到期暂停保留断点，传输阶段放宽 SMB 请求超时）；打印页可枚举并列出 SMB 共享打印队列
- 控制台首页「打印」卡片（未连 ADB 也能进）：Bonjour（含 TXT）、WS-Discovery 单播、631/9100/515 端口扫描与 SMB 共享打印队列枚举（Guest/匿名）合并发现打印机，选择本机文件、PDF、图片或文本，调用系统 AirPrint 面板打印；9100/515/SMB 打印队列只列出并提示不能直接出纸
- 控制台首页「RTSP 监控」卡片：ONVIF 发现摄像头免输 IP（本机网段逐 IP 并发单播 WS-Discovery Probe 为主、组播试发为辅、554/88 端口扫描兜底；名字/型号取 ONVIF Scopes，名字缺失显示 IP；点选后只填账号密码，OnvifClient 自动取 Profile 与 rtsp:// 地址，取不到可退回品牌表手动设置），也保留海康/大华/乐橙/萤石/宇视/TP-Link/Reolink/Axis/Hanwha/Amcrest/VIVOTEK/Foscam/华为/雄迈等品牌自动拼地址与自定义路径兜底；密码存 Keychain，预览默认子码流、全屏切主码流，复用内置 FFmpeg 解码；错误区分端口/账号/路径/超时；小米/米家现行机型无 ONVIF/RTSP 明说
- 控制台首页「Home Assistant」卡片：官方 REST + WebSocket API，长期访问令牌存 Keychain，搜索/筛选实体、开关灯/插座/风扇等，状态实时刷新
- 控制台首页「磁力 / 种子下载」卡片：粘贴磁力或选择 `.torrent`，前台下载到 App 文件区 `Torrents/`，可暂停/继续/删除（SwiftTorrent 引擎，无后台常驻）
- 控制台首页「SSH 终端」卡片（与 SMB 同级，无需连接 ADB）：主机列表（保存/最近）、密码或 OpenSSH Ed25519 私钥登录（凭据存 Keychain，私钥支持文件导入/粘贴与口令）、10 秒连接超时与失败分类、主机指纹首次确认/变更拦截、断开/重连，复用 SwiftTerm 终端面板
- 控制台首页「远程桌面」卡片（与 SMB/SSH 同级，无需连接 ADB）：VNC / RDP 主机列表（已保存、最近，类型区分）、密码存 Keychain、12 秒连接超时与失败分类、可断开；画面支持双指缩放/平移与适应屏幕，触控支持点按/拖动/长按右键（及右键点按模式），键盘条含 Ctrl/Alt/Shift/Win 或 ⌘ 修饰键与 Esc/Tab/方向/Home/End/PgUp/PgDn/Del/Ins/F1–F12，并支持文字输入；VNC 支持色深画质与剪贴板同步，RDP 支持 TLS/CredSSP(NLA)、自签证书指纹确认、分辨率调整、画质档位与剪贴板文本（RoyalVNCKit + RDPKit）
- logcat 实时流、等级过滤、清空

### 控制

- 方向键、确认、返回、主页、菜单
- 音量、电源、状态栏、最近任务、息屏
- 终端：交互式 PTY shell（SwiftTerm，支持 Ctrl-C/Ctrl-D/Tab/Esc/方向键/历史上下键，窗口变化走 WINCH）与命令模式并存，断线可重连

### 实时镜像

- scrcpy 内核，硬件解码
- 画面拉伸填满整屏，不留黑边
- 触摸直通，兼容手势导航与三键导航设备
- 码率、分辨率、帧率、编码器可调
- 音频转发到 iPhone
- 息屏控制：安卓熄屏后镜像与触摸继续
- 剪贴板双向同步

### 截图与录屏

- 截图直接存相册
- 录屏时长、码率、分辨率可选，存相册

### 安装 APK

- 从「文件」App 选择，单包走 `exec:pm install -S <bytes>` 流式通道，设备端不落临时文件
- split 应用可一次多选 base + split APK：按主机端 `adb install-multiple` 的会话协议 `install-create -S 总大小` → 逐包 `install-write -S` 流式喂入 → `install-commit`；失败回退 push 到 `/data/local/tmp` 后用设备端路径写入同一会话
- 支持 `-r` `-d` `-t` `-g`，装完自动启动，安装中可取消，失败原因分类回显

## 跨厂商兼容

安卓设备的 `screencap`、`pm install`、文件写入在厂商定制 ROM 上差异很大，本项目按「能走通就先走通」的顺序降级，不依赖在设备上安装任何辅助 APK。

**截图**：`exec:screencap -p` 裸流 → 解析 `dumpsys SurfaceFlinger --display-id` 与 `dumpsys display` 得到全部 display id，逐个 `screencap -d <id> -p`，退出码与文件字节数双重校验，首个成功的 id 会被缓存 → 全部失败时用 `screenrecord --time-limit 2` 录 2 秒，拉回后由 AVFoundation 抽一帧。小米电视这类默认 display 无效、只返回 0 字节文件的设备会落到第三档。

**装 APK**：首选 `exec:pm install -S <bytes>` 流式通道，APK 字节按 ADB 协议分块喂给 pm 的 stdin，设备端不产生临时文件，各厂商的目录写权限差异都被绕开；等待设备端确认最长 10 分钟，期间可取消。流式失败（设备不支持 `-S`、超时、超过 200MB）时回退到 push `/data/local/tmp` → `/sdcard/Download` + `pm install`。失败文本完整回显，并按 `INSTALL_FAILED_USER_RESTRICTED`、`CANCELED_BY_USER`、权限、签名等类型给出原因。

**录屏**：停止后轮询远端文件大小直到稳定再拉取，避免拿到尚未写完 `moov` 的坏 mp4。

## 界面

全部按 Material 3 规范自绘。`MDSection` / `MDRow` / `MDTabRow` / `MDSwitch` / `MDSlider` / `MDChip` / `MDButton` 等组件在 `MD3Kit.swift`，色板在 `Theme.swift`（surface / container / primary 四层语义色，自动适配深色）。

除画质设置页的滑杆沿用系统 `Slider` 外，不使用系统 `Form` / `List` / `Toggle` 与毛玻璃材质。

## 构建

依赖 Swift 6 工具链与 [xtool](https://github.com/xtool-org/xtool)（在 Linux 上运行，安装方式见其文档）。需要真终端，SwiftNIO 在伪终端外会触发 `epoll_ctl` 崩溃：

```sh
script -qec "xtool dev build -c release --ipa"   # 产出 xtool/AdbToolkit.ipa
python3 pack.py                                  # 补版本号与图标；输出 AdbToolkit-unsigned.ipa
```

App 级 Info.plist 键（本地网络、Bonjour、ATS、相册、文件共享、图标）在仓库根 `Info.plist`，由 `xtool.yml` 的 `infoPath` 合并进产物，CI 和本地构建走同一份。营销版本号也在这里改，build 号由 `pack.py` 按 `.build-number` 自增。

## 签名

产物未签名，不能直接安装：

1. 把 `Info.plist` 的 `CFBundleIdentifier` 改成证书下已注册的 App ID，或重签时指定新的 bundle id
2. 用证书与 provisioning profile 重签整个 `.app`
3. 首次打开需允许「本地网络」（扫设备）与「照片」（存截图/录屏）

## 目录结构

```
Sources/AdbToolkit/
├── App.swift              入口
├── AdbView.swift          ADB 主界面与 AdbModel
├── AdbExtras.swift        截图/录屏/安装/上传/性能采集
├── AdbPanels.swift        选项面板、状态卡、触摸板
├── MirrorView.swift       实时镜像：会话、触摸映射、浮层控件
├── MirrorQuality.swift    画质预设与自定义参数
├── ContentView.swift      投屏全屏面板
├── CastingView.swift      投屏播放控制
├── MD3Kit.swift           Material 3 组件
├── Theme.swift            MD3 色板
├── DocumentPicker.swift   文件选择（UIDocumentPicker）
├── QRCodePairingView.swift  二维码配对
├── CastModel.swift / CastExtras.swift / CastPanels.swift  投屏模型与面板
├── Discovery.swift / SSDP.swift / PortProbe.swift / BonjourHarvest.swift  投屏发现
├── MediaServer.swift / MediaPrep.swift / SOAP.swift / WebDAV.swift       投屏数据链路
├── SmbStore.swift         SMB 客户端：发现/登录/Keychain/浏览/预览/下载
├── SmbView.swift          SMB 局域网文件界面
├── PrintStore.swift / PrintView.swift               AirPrint 打印与打印机发现
├── CameraStore.swift / CameraView.swift             RTSP 摄像头品牌表、Keychain 与播放界面
├── HomeAssistantStore.swift / HomeAssistantView.swift  Home Assistant REST/WebSocket
├── TorrentStore.swift / TorrentView.swift           磁力/种子下载（SwiftTorrent）
├── SSHStore.swift         SSH 客户端：Keychain/主机指纹/失败分类/PTY 会话
├── SSHView.swift          SSH 主机列表、连接表单与终端界面
├── RemoteDesktopModels.swift   远程桌面共享模型、Keychain 与证书信任存储
├── RemoteDesktopStore.swift    远程桌面会话控制、主机列表与超时协调
├── RemoteDesktopView.swift     远程桌面主机列表、连接表单与会话界面
├── RemoteDesktopCanvas.swift   画面渲染、缩放平移与触控手势
├── RemoteDesktopKeys.swift     远程键盘条与隐藏输入框
├── VNCSession.swift       VNC 客户端封装（RoyalVNCKit）
├── RDPSession.swift       RDP 客户端封装（RDPKit）
└── AboutView.swift        版本与开源许可
Info.plist                  App 级 Info.plist 键（xtool.yml infoPath 合并）
ADBKit/                     ADB 协议层独立 SwiftPM 包（iadb-ios，含本地补丁）与单元测试
Sources/ScrcpyBridge/       scrcpy 接入层（视频层、触摸注入、剪贴板、启动参数、RTSPPlayer FFmpeg 拉流解码）
Vendor/scrcpy-mobile/       上游静态库与头文件
```

## 开源

本项目以 MIT 协议发布，见 [`LICENSE`](LICENSE)。三方组件与许可文本见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)。

| 组件 | 用途 | 许可 |
| --- | --- | --- |
| [iadb-ios](https://github.com/h33h/iadb-ios) | ADB 传输、配对、shell、sync | MIT |
| [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) | 终端 VT100/xterm 引擎（ADB shell 与 SSH 终端） | MIT |
| [scrcpy-mobile](https://github.com/wsvn53/scrcpy-mobile) | iOS 侧 scrcpy 移植 | MIT |
| [scrcpy](https://github.com/Genymobile/scrcpy) | 镜像内核 | Apache-2.0 |
| [adb-mobile](https://github.com/wsvn53/adb-mobile) | 镜像用 ADB 客户端、TLS 配对、mDNS 与传输 | Apache-2.0（含 AOSP 代码） |
| [SDL3](https://github.com/libsdl-org/SDL) | 窗口与事件 | zlib |
| [FFmpeg](https://ffmpeg.org/) | 解码 | LGPL-2.1+（静态链接，`scripts/` 下有重建脚本） |
| [swift2rtc](https://github.com/baby-zzz/swift2rtc) | ONVIF 发现、设备信息与 RTSP 流地址解析（vendored 到 `ThirdParty/Swift2RTC`，commit 1d7d8b87，仅 Core + Onvif） | ISC |
| [UPnPCast](https://github.com/CreatureSurvive/UPnPCast) | 设备描述、SOAP、DIDL、AVTransport | MIT |
| [FlyingFox](https://github.com/swhitty/FlyingFox) | 局域网 HTTP 服务 | MIT |
| [AMSMB2](https://github.com/amosavian/AMSMB2) | SMB2/3 局域网文件访问（封装 [libsmb2](https://github.com/sahlberg/libsmb2)） | MIT；libsmb2 LGPL-2.1+ |
| [SwiftTorrent](https://github.com/warppipe/swift-torrent) | 磁力/种子下载引擎（纯 Swift；README 声明 MIT） | MIT |
| [SwiftNIO Extras](https://github.com/apple/swift-nio-extras) | SwiftTorrent 的字节流编解码辅助 | Apache-2.0 |
| Apple AirPrint / Home Assistant API | 系统打印面板 / 官方 REST+WebSocket 接口（无第三方依赖） | 系统框架 / 官方 API |
| [Citadel](https://github.com/orlandos-nl/Citadel) | SSH 连接、认证、OpenSSH 私钥解析与 PTY | MIT |
| [SwiftNIO SSH](https://github.com/Wellz26/swift-nio-ssh) / [SwiftNIO](https://github.com/apple/swift-nio) / [SwiftCrypto](https://github.com/apple/swift-crypto) | SSH 传输、事件循环与密码学 | Apache-2.0 |
| [RoyalVNCKit](https://github.com/royalapplications/royalvnc) | VNC/RFB 协议、编码、认证与帧缓冲（归档仓库；vendored 到 `ThirdParty/RoyalVNCKit`，commit 090b96ed，改用 CryptoSwift 1.10.0） | MIT |
| [CryptoSwift](https://github.com/krzyzanowskim/CryptoSwift) | RoyalVNCKit 的 AES 等加密实现 | zlib |
| [RDPKit](https://github.com/steelbrain/RDPKit) | RDP 协议、CredSSP/NLA、图形解码与剪贴板 | MIT |
| [SwiftNIO SSL](https://github.com/apple/swift-nio-ssl) | RDPKit 的 TLS 传输（含 [BoringSSL](https://github.com/google/boringssl)） | Apache-2.0 |
| [Swift Certificates](https://github.com/apple/swift-certificates) / [Swift ASN.1](https://github.com/apple/swift-asn1) | 固定传递依赖版本（证书 / ASN.1） | Apache-2.0 |

iadb-ios 有本地补丁：`ADBMessage.version` 修正为 `0x01000000`，`isValid` 增加 magic 校验（上游未发布含修复的版本）。

业务命令层（截图降级链、录屏、安装、文件、遥控、终端、镜像浮层）由本项目实现，把常用命令的参数与失败路径做成了自动降级，不复制任何第三方 App 的代码。

## 开发与测试

构建走 [xtool](https://github.com/xtool-org/xtool)，没有 Xcode 工程文件：

```sh
xtool dev build -c release --ipa   # 产出 xtool/AdbToolkit.ipa
python3 pack.py                    # 补版本号与图标，产出 AdbToolkit-unsigned.ipa
```

协议层 `ADBKit/` 是一个独立 SwiftPM 包，不链接 `Vendor/` 下的预编译静态库，因此可以脱离真机直接验证：

```sh
cd ADBKit && swift test            # 只构建并运行 ADBKit 与它的测试
```

测试覆盖帧布局、magic 校验、命令常量、shell 转义和流的缓冲上限，全部是纯逻辑，不需要设备。
CI 见 `.github/workflows/ci.yml`：每次 push / PR 在 macOS runner 上先跑 `cd ADBKit && swift test`，再跑一次 `scripts/dead-code.py` 死代码扫描；不出 IPA（xtool 的 macOS 版是 GUI 程序，命令行里跑不起来，出包仍在 Linux 本地做）。

## 已知限制

- DLNA 只走单播 M-SEARCH；只响应组播的电视扫不到（组播需 profile 含 multicast 权限）
- 「停止其他设备上的投屏」仅对 DLNA 有效，对 AirPlay / Chromecast 无效
- 投屏期间 App 需在前台
- 部分厂商限制 adb 安装（`pm install` 被拒），属设备策略，非客户端可绕过
- 跨 VLAN / 子网设备发现不到
