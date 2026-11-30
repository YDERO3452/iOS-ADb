# Adb Toolkit（iOS）

iOS 17+ 的 ADB 工具箱。主体是无线 ADB 控制台，DLNA 投屏作为附属能力保留。
用 [xtool](https://github.com/xtool-org/xtool) 在 Linux 上交叉编译，产物是未签名 IPA，需自行签名安装。

## 功能

**ADB（主体）**

- 无线连接：mDNS 服务发现（`_adb._tcp` / `_adb-tls-connect`）、5555 端口扫描、历史记录、自动重连
- 配对：Android 11+ 无线调试配对码（SPAKE2 + TLS），或由本机生成 `WIFI:T:ADB;S:…;P:…;;` 二维码让手机扫
- 设备信息：型号、序列号、系统、CPU 架构、存储/内存、温度、电量、屏幕分辨率、局域网 IP、运行时长
- 应用：列出/搜索包、详情、强停、清除数据、卸载、导出 APK（含 split APK）
- 文件：目录浏览、上传/下载、重命名、删除、新建文件夹
- 日志：logcat 实时流、等级过滤、清空
- 遥控：方向键/确认/返回/主页/菜单、音量、电源、状态栏、最近任务、息屏
- 终端：任意 shell 命令 + 常用命令片段
- 截图：直接存相册
- 录屏：时长/码率/分辨率可选，存相册
- 装 APK：从「文件」App 选择，走等价于 PC 端 `adb install` 的 `exec:pm install -S <bytes>` 流式通道（不在设备落临时文件），失败回退 push + `pm install`；支持 `-r`、`-d`、`-t`、`-g`、装完自动启动，安装中可取消

**投屏（附属）**

- 扫描同一 Wi-Fi 下的 DLNA 渲染设备，选照片或视频投放
- 播放/暂停/停止、进度、音量
- 内置本地 HTTP 服务，支持 Range，电视端可拖进度

## 跨厂商兼容

安卓设备的 `screencap`、`pm install`、文件写入在厂商定制 ROM 上差异很大，本项目按“能走通就先走通”的顺序降级，
不依赖在设备上安装任何辅助 APK：

**截图**：`exec:screencap -p` 裸流 → 解析 `dumpsys SurfaceFlinger --display-id` 与 `dumpsys display`
得到全部 display id，逐个 `screencap -d <id> -p`，退出码与文件字节数双重校验，首个成功的 id 会被缓存 →
全部失败时用 `screenrecord --time-limit 2` 录 2 秒，拉回后用 AVFoundation 抽一帧。
（小米电视这类默认 display 无效、只给 0 字节文件的设备会落到第三档。）

**装 APK**：首选 `exec:pm install -S <bytes>` 流式通道——APK 字节按 ADB 协议分块直接喂给 pm 的 stdin，
设备端不产生任何临时文件，各厂商的目录写权限差异都被绕开；等待设备端「是否安装」确认最长 10 分钟，期间可取消。
流式失败（设备不支持 `-S`、超时、超过 200MB）时回退到 push `/data/local/tmp` → `/sdcard/Download` + `pm install`。
失败文本完整回显，并按 `INSTALL_FAILED_USER_RESTRICTED`、`CANCELED_BY_USER`、权限、签名等类型给出原因。

**录屏**：停止后轮询远端文件大小直到稳定再拉取，避免拿到尚未写完 `moov` 的坏 mp4。

## 界面

全部按 Material 3 规范自绘：`MDSection` / `MDRow` / `MDTabRow` / `MDSwitch` / `MDSlider` / `MDChip` / `MDButton` 等
组件在 `MD3Kit.swift`，色板在 `Theme.swift`（surface / container / primary 四层语义色，自动适配深色）。
不使用系统 `Form` / `List` / `Toggle` / `Slider` / 毛玻璃材质。

## 构建

依赖 Swift 6 工具链与 xtool。需要真终端（SwiftNIO 在伪终端外会触发 epoll_ctl 崩溃）：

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
```

## 开源

本项目以 MIT 协议发布，见 `LICENSE`。三方组件与许可文本见 `THIRD_PARTY_NOTICES.md`
（`LICENSE-iadb-ios.txt`、`LICENSE-UPnPCast.txt`、`LICENSE-FlyingFox.txt`）。

- **iadb-ios**（MIT，© 2026 h33h）— ADB 传输、配对、shell、sync。本地补丁：`ADBMessage.version`
  修正为 `0x01000000`，`isValid` 增加 magic 校验（上游未发布含修复的版本）
- **UPnPCast**（MIT，© 2026 CreatureSurvive）— SSDP、SOAP、DIDL、AVTransport
- **FlyingFox**（MIT，© 2022 Simon Whitty）— 局域网 HTTP 服务

业务命令层（截图降级链、录屏、安装、文件、遥控、终端）由本项目实现，只是把常用命令的参数与失败路径
做成了自动降级，不复制任何第三方 App 的代码。

## 已知限制

- DLNA 只走单播 M-SEARCH；只响应组播的电视扫不到（组播需 profile 含 multicast 权限）
- 「停止其他设备上的投屏」仅对 DLNA 有效，对 AirPlay / Chromecast 无效
- 投屏期间 App 需在前台
- 部分厂商限制 adb 安装（`pm install` 被拒），属设备策略，非客户端可绕过
- 跨 VLAN / 子网设备发现不到
