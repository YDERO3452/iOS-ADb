<div align="center">

# Adb Toolkit

**在 iPhone 上直接控制安卓设备** — 无线 ADB · 实时镜像 · DLNA 投屏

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

<sub>未签名 IPA，需自行签名安装 · 无需在安卓端安装任何辅助 App</sub>

</div>

---

## 这是什么

一个纯客户端实现的 iOS ADB 工具箱。手机上不装代理、电脑上不跑中间层，iPhone 直接连安卓的无线调试端口，把 ADB 该有的能力做全。

主体是 ADB 控制台，DLNA 投屏作为附属能力保留。全部界面按 Material 3 自绘，没有 iOS 原生表单的痕迹。

## 功能

<table>
<tr><td width="50%" valign="top">

**🔌 连接与配对**

- mDNS 服务发现（`_adb._tcp` / `_adb-tls-connect`）
- 5555 端口扫描、历史记录、自动重连
- Android 11+ 无线调试配对码（SPAKE2 + TLS）
- 本机生成 `WIFI:T:ADB;S:…;P:…;;` 二维码让对方扫

**📱 设备与应用**

- 型号、序列号、系统、CPU 架构、存储/内存、温度、电量、分辨率、局域网 IP、运行时长
- 应用列表与搜索、详情、强停、清除数据、卸载
- 导出 APK（含 split APK）

**📂 文件与日志**

- 目录浏览、上传、下载、重命名、删除、新建文件夹
- logcat 实时流、等级过滤、清空

</td><td width="50%" valign="top">

**🎮 控制**

- 方向键、确认、返回、主页、菜单
- 音量、电源、状态栏、最近任务、息屏
- 终端：任意 shell 命令 + 常用片段

**🖥 实时镜像**

- scrcpy 内核，硬件解码
- 画面拉伸填满整屏，无黑边
- 触摸直通，支持手势导航设备
- 码率 / 分辨率 / 帧率 / 编码器可调
- 音频转发到 iPhone
- 息屏控制：安卓熄屏后镜像与触摸继续
- 剪贴板双向同步

**📸 截图与录屏**

- 截图直接存相册
- 录屏时长 / 码率 / 分辨率可选，存相册

**📦 装 APK**

- 从「文件」App 选择，走 `exec:pm install -S <bytes>` 流式通道，设备端不落临时文件
- 支持 `-r` `-d` `-t` `-g`、装完自动启动、安装中可取消

</td></tr>
</table>

## 跨厂商兼容

安卓设备的 `screencap`、`pm install`、文件写入在厂商定制 ROM 上差异很大，本项目按「能走通就先走通」的顺序降级，不依赖在设备上安装任何辅助 APK。

**截图**：`exec:screencap -p` 裸流 → 解析 `dumpsys SurfaceFlinger --display-id` 与 `dumpsys display` 得到全部 display id，逐个 `screencap -d <id> -p`，退出码与文件字节数双重校验，首个成功的 id 会被缓存 → 全部失败时用 `screenrecord --time-limit 2` 录 2 秒，拉回后用 AVFoundation 抽一帧。小米电视这类默认 display 无效、只给 0 字节文件的设备会落到第三档。

**装 APK**：首选 `exec:pm install -S <bytes>` 流式通道——APK 字节按 ADB 协议分块直接喂给 pm 的 stdin，设备端不产生任何临时文件，各厂商的目录写权限差异都被绕开；等待设备端确认最长 10 分钟，期间可取消。流式失败（设备不支持 `-S`、超时、超过 200MB）时回退到 push `/data/local/tmp` → `/sdcard/Download` + `pm install`。失败文本完整回显，并按 `INSTALL_FAILED_USER_RESTRICTED`、`CANCELED_BY_USER`、权限、签名等类型给出原因。

**录屏**：停止后轮询远端文件大小直到稳定再拉取，避免拿到尚未写完 `moov` 的坏 mp4。

## 界面

全部按 Material 3 规范自绘：`MDSection` / `MDRow` / `MDTabRow` / `MDSwitch` / `MDSlider` / `MDChip` / `MDButton` 等组件在 `MD3Kit.swift`，色板在 `Theme.swift`（surface / container / primary 四层语义色，自动适配深色）。

不使用系统 `Form` / `List` / `Toggle` / `Slider` / 毛玻璃材质。

## 构建

依赖 Swift 6 工具链与 [xtool](https://github.com/xtool-org/xtool)。需要真终端（SwiftNIO 在伪终端外会触发 `epoll_ctl` 崩溃）：

```sh
source ./setup-toolchain.sh          # 准备 /home/user/bin/xtool
cd PingTou
export PATH=/home/user/bin:$PATH
script -qec "xtool dev build -c release --ipa"
python3 pack.py                      # 补 Info.plist、图标、版本；输出 PingTou-unsigned.ipa
```

`pack.py` 顶部的 `MARKETING_VERSION` 手改版本号，build 号由 `.build-number` 自增。

## 签名

产物未签名，不能直接安装：

1. 把 `Info.plist` 的 `CFBundleIdentifier` 改成你证书下已注册的 App ID，或重签时指定新 bundle id
2. 用证书 + provisioning profile 重签整个 `.app`
3. 首次打开需允许「本地网络」（扫设备）与「照片」（存截图/录屏）

## 目录结构

```
Sources/PingTou/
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
├── ADBCore/ADB/           ADB 协议层（iadb-ios，含本地补丁）
├── QRCodePairingView.swift  二维码配对
├── CastModel.swift / CastExtras.swift / CastPanels.swift  投屏模型与面板
├── Discovery.swift / SSDP.swift / PortProbe.swift / BonjourHarvest.swift  投屏发现
├── MediaServer.swift / MediaPrep.swift / SOAP.swift / WebDAV.swift       投屏数据链路
└── AboutView.swift        版本与开源许可
Sources/ScrcpyBridge/       scrcpy 接入层（视频层、触摸注入、剪贴板、启动参数）
Vendor/scrcpy-mobile/       上游静态库与头文件
```

## 开源

本项目以 MIT 协议发布，见 [`LICENSE`](LICENSE)。三方组件与许可文本见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)。

| 组件 | 用途 | 许可 |
| --- | --- | --- |
| [iadb-ios](https://github.com/h33h/iadb-ios) | ADB 传输、配对、shell、sync | MIT |
| [scrcpy-mobile](https://github.com/wsvn53/scrcpy-mobile) | iOS 侧 scrcpy 移植 | MIT |
| [scrcpy](https://github.com/Genymobile/scrcpy) | 镜像内核 | Apache-2.0 |
| [SDL3](https://github.com/libsdl-org/SDL) | 窗口与事件 | zlib |
| FFmpeg | 解码 | LGPL-2.1+（静态链接） |
| [UPnPCast](https://github.com/CreatureSurvive/UPnPCast) | SSDP、SOAP、DIDL、AVTransport | MIT |
| [FlyingFox](https://github.com/swhitty/FlyingFox) | 局域网 HTTP 服务 | MIT |

**iadb-ios 本地补丁**：`ADBMessage.version` 修正为 `0x01000000`，`isValid` 增加 magic 校验（上游未发布含修复的版本）。

业务命令层（截图降级链、录屏、安装、文件、遥控、终端、镜像浮层）由本项目实现，只是把常用命令的参数与失败路径做成了自动降级，不复制任何第三方 App 的代码。

## 已知限制

- DLNA 只走单播 M-SEARCH；只响应组播的电视扫不到（组播需 profile 含 multicast 权限）
- 「停止其他设备上的投屏」仅对 DLNA 有效，对 AirPlay / Chromecast 无效
- 投屏期间 App 需在前台
- 部分厂商限制 adb 安装（`pm install` 被拒），属设备策略，非客户端可绕过
- 跨 VLAN / 子网设备发现不到

---

<div align="center">
<sub>如果这个项目对你有用，欢迎点个 ⭐</sub>
</div>
