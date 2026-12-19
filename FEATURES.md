# 功能路线图（FEATURES）

> 基线：`main`，营销版本 5.2.8（根 `Info.plist`），提交 `0022592`。
> 范围：只列**尚未实现**的功能。逐项对照 `Sources/AdbToolkit`、`Sources/ScrcpyBridge`、`ADBKit/Sources` 和根 `Info.plist`，不把 README / FOLLOW-UP 的历史描述当现状。
> 约束：优先复用现有 ADBKit、scrcpy-mobile、UPnPCast、FlyingFox，以及系统框架（AVFoundation、AVKit、LocalAuthentication、Photos、Vision、CoreImage）；SSH 终端按任务要求引入成熟库 Citadel / SwiftNIO SSH，远程桌面按任务要求引入 RoyalVNCKit / RDPKit 并锁定版本（见 `THIRD_PARTY_NOTICES.md`），其余功能仍不新增依赖。
> 成本：S 约 0.5–2 天；M 约 3–7 天；L 两周以上，含真机验证或架构调整。排序先看用户价值，再看成本和依赖，不是纯算术。

## 先给结论

如果只做三件，优先做：

1. **系统应用冻结与恢复**：不用 root、不用卸载，就能处理电视/手机预装应用，风险可控且立刻见效。
2. **设备文件直接投到电视**：把 ADB 文件页和投屏页接起来，是当前两个核心能力之间唯一缺失的桥。
3. **镜像内中文/emoji 输入**：Android `input text` 只支持 ASCII，剪贴板桥已经存在，接一个输入框就能补齐这个高频缺口。

三个快赢：**文件打开方式入口**、**运行时权限授予/撤销**、**镜像内中文/emoji 输入**。

战略项不要按性价比直接排掉：**虚拟显示运行应用**、**画中画镜像**、**镜像投到 DLNA 电视** 都有明显差异化，但都需要先做技术验证。

## 已存在，不重复列

| 领域 | 现有能力（代码依据） |
| --- | --- |
| 连接与配对 | mDNS `_adb._tcp` / `_adb-tls-connect` / `_adb-tls-pairing`，5555 网段扫描，历史设备，自动重连，配对码，生成二维码给安卓扫（`ADBKit/ADB/*Discovery.swift`、`QRCodePairingView.swift`） |
| 设备信息 | 型号、序列号、系统、CPU、存储、内存、温度、电量、分辨率、局域网 IP、运行时长、实时性能、进程列表与强杀（`AdbExtras.swift`、`AdbPanels.swift`） |
| 应用 | 列表/搜索、系统应用开关、详情（版本/SDK/安装更新时间/APK 路径/数据目录大小）、运行时权限授予与撤销（回读确认）、冻结/恢复、暂停/恢复（suspend）、清缓存、强停、清除数据、卸载、导出 APK（含 split，可多选回装）、批量卸载/导出（`AdbView.swift` `packageSection`、`AdbAppDetailSheet`） |
| 文件 | 浏览、上传文件/文件夹、单文件下载、图片/视频/文本/PDF/Office/压缩包预览、本机文件、重命名、删除、新建目录、缩略图、分享、存相册（`AdbView.swift`、`FilePreview.swift`、`LocalFiles.swift`） |
| SMB 局域网文件 | Bonjour（_smb/_workstation）+ WS-Discovery 单播/组播 + NetBIOS UDP 137 + LLMNR UDP 5355 + 本机网段 TCP 445 并发扫描（结果按 IP 合并去重，名称优先级 WS-Discovery 元数据 > NetBIOS > mDNS > LLMNR > 反向 DNS > IP；扫描进度/完成态/可停止，无 Wi-Fi/权限被拒/匿名失败自动展开账号表单/名字缺失显示 IP，重扫清空旧结果；点电脑可匿名/Guest 直进）+ 手动 IP、匿名/账号登录（密码存 Keychain，AMSMB2/libsmb2 vendored 到 `ThirdParty/AMSMB2`（Guest 空密码/匿名回退、免密限 SMB 3.0.2 且不签名））、连接 10 秒超时且区分拒绝/不可达/超时可取消、错误按 NTSTATUS/POSIX 分类说人话（需账号/密码错/共享不存在/超时/无权限）、收藏与最近连接、可指定共享名直连绕过 IPC$ 枚举限制/共享页手动打开共享、共享/目录浏览、面包屑、当前目录搜索、配置文件扩展名过滤、排序与分页、文本预览（前 256KB，UTF-8/GB18030）、单文件大文件流式下载（AMSMB2 `contents(atPath:offset:fetchedData:)` 分块写入 Application Support 的 `.part`，不整块进内存；进度条显示百分比、已下载/总大小与断点续传标记；取消/失败/后台到期保留 `.part`，按远端大小与修改时间校验后从断点续接，完成后原子移入 Documents；下载/打包阶段单个 SMB 请求超时放宽到 120 秒避免 929MB 大文件超时；后台 `beginBackgroundTask` 宽限期继续并暂停自动锁屏，到期暂停并提示回前台续传，不承诺 iOS 下无限后台运行）、分享导出、文件夹/当前目录/多选（文件+文件夹）递归打包下载（目录页多选模式、全选/清空、保留条目名与目录结构、同名冲突自动加序号、扫描预估、大目录确认、逐文件进度与取消、系统 zip、分享导出）（`SmbStore.swift`、`SmbView.swift`，AMSMB2 8d8e19e/libsmb2）；连接页按 MD3Kit 重排为主机卡片 + 手动连接表单；入口在控制台首页「局域网文件 SMB」卡片（未连 ADB 也能进）和文件页「SMB」按钮，未真机验证 |
| 打印 | 控制台首页「打印」卡片（未连 ADB 也能进）；Bonjour 浏览 `_ipp._tcp`/`_ipps._tcp`/`_printer._tcp`/`_pdl-datastream._tcp`（读取 TXT 补型号/类型）+ WS-Discovery 单播 Probe（复用 `SmbDiscovery` 机制，WSD 打印机类型 `wprt:PrintDeviceType`）+ 本机网段 TCP 631/9100/515 与 445 扫描 + SMB 共享打印队列枚举（AMSMB2 暴露 MS-SRVS 共享类型，Guest 空密码→匿名，筛 Printer 类型），按 IP 归并，名称优先级 WSD 元数据 > Bonjour > 反向 DNS > IP；列表显示打印机名 + 类型 + 地址，点选 AirPrint/IPP 打印机打印已选文件；9100（RAW）/515（LPD）/SMB 共享队列只列出并提示 iOS 系统面板不能直接出纸；扫描中/停止/无 Wi-Fi/权限被拒/空结果提示齐全，重扫清空旧结果；从 App 文件区或系统「文件」选择 PDF、图片、纯文本（前 2MB，UTF-8/GB18030 解码），调用系统 AirPrint `UIPrintInteractionController` 打印；不做 IPP 直连、不伪造非 AirPrint 打印机支持；LAN 扫描的打印机服务（含 515/9100）可直接跳转带入主机（`PrintStore.swift`、`PrintView.swift`、`SmbPrinterFinder.swift`、`SmbDiscovery.swift`，无新代码依赖）；未真机验证 |
| RTSP 监控 | 控制台首页「RTSP 监控」卡片（未连 ADB 也能进）；摄像头页「发现摄像头」：本机网段逐 IP 并发单播 WS-Discovery ONVIF Probe（UDP 3702，dn:NetworkVideoTransmitter）为主，组播试发为辅（无 multicast entitlement 静默忽略），554/88 TCP 扫描兜底，三路按 IP 归并，名字/型号取 ONVIF Scopes，名字缺失显示 IP；扫描中/停止/无 Wi-Fi/权限被拒（-65570）/空结果状态齐全，重扫清空旧结果不叠加；点选发现项只填账号密码，OnvifClient（WS-Security UsernameToken + HTTP Digest）自动同步时钟、GetCapabilities/GetServices、GetProfiles、GetStreamUri 取主/子码流地址并保存预览，密码错/无响应/无 Profile 等有明确提示，ONVIF 取不到地址可退回现有品牌表手动流程；保留品牌表（海康/大华/乐橙/萤石/宇视/TP-Link·Tapo/Reolink/Axis/Hanwha/Amcrest/VIVOTEK/Foscam/华为/雄迈/自定义）自动拼主/子码流路径、通道号/端口/账号/密码、自定义路径兜底，密码存 Keychain；预览默认子码流、子码流 404/不支持自动回退主码流，全屏切主码流；播放复用 Vendor FFmpeg（`RTSPPlayer.m`：libavformat RTSP/TCP -> libavcodec/VideoToolbox -> AVSampleBufferDisplayLayer）；错误分清端口不通/超时/网络/账号 401/路径 404/编码不支持；从局域网扫描 554（及 Foscam 88）带入主机；不做批量试密码、不扫全网默认口令；小米/米家无 ONVIF/RTSP 明说（`CameraDiscovery.swift`、`CameraOnvifSetupView.swift`、`CameraStore.swift`、`CameraView.swift`、`ScrcpyBridge/RTSPPlayer.h/.m`，swift2rtc ISC vendored `ThirdParty/Swift2RTC` 提交 1d7d8b87（仅 Core+Onvif）+ FFmpeg LGPL-2.1+）；未真机验证 |
| Home Assistant | 控制台首页「Home Assistant」卡片；填地址 + 长期访问令牌（Keychain，仅本机），官方 REST `/api/` 校验与 `/api/states` 拉实体，WebSocket `/api/websocket` 认证后订阅 `state_changed` 实时刷新；实体搜索与「全部/可控/传感器」筛选、分页加载；灯/开关/风扇/input_boolean/automation/cover/script/siren/humidifier 开关（乐观更新 + 服务回包校正）；实体详情看状态与属性；错误区分令牌 401/403、地址 404、超时、证书不受信任；不接米家私有协议（`HomeAssistantStore.swift`、`HomeAssistantView.swift`，无第三方依赖）；未真机验证 |
| 磁力/种子下载 | 控制台首页「磁力 / 种子下载」卡片；粘贴磁力或选择 `.torrent`，磁力无 tracker 时补公共 tracker，路径穿越/超量条目校验；任务列表显示阶段/进度/速度/节点/文件，暂停/继续/删除（保留或删任务目录）；保存到 Documents/Torrents，前台运行离开页面暂停；引擎 SwiftTorrent（纯 Swift，README 声明 MIT，vendored `ThirdParty/SwiftTorrent` 提交 79ab342c，本地补丁：暂停断开 peer/路径校验/速率统计/删除仅限任务文件；未采用 libtorrent：无可用 iOS 17 SwiftPM 包，详见 `Package.swift` 注释）；无 DHT 节点注入（`TorrentStore.swift`、`TorrentView.swift`、`ThirdParty/SwiftTorrent`）；未真机验证 |
| SSH 终端 | 控制台首页「SSH 终端」卡片（与 SMB 同级，未连 ADB 也能进）；主机列表（保存/最近，长按删除主机、凭据与已信任指纹）、密码与 OpenSSH Ed25519 私钥登录（密码/私钥存 Keychain，支持私钥文件导入、剪贴板粘贴与口令）、连接 10 秒超时且区分拒绝/不可达/超时/DNS/认证/私钥/协议等失败、主机指纹首次确认与变更拦截提示、可断开/重连、复用 SwiftTerm 终端面板与控制键条（`SSHStore.swift`、`SSHView.swift`、`TerminalPane.swift`，Citadel 0.12.1 + SwiftNIO SSH fork 0.3.8）；未真机验证 |
| 远程桌面 | 控制台首页「远程桌面」卡片（与 SMB/SSH 同级，未连 ADB 也能进）；主机列表（已保存/最近，VNC/RDP 类型区分，长按删除主机、凭据与已信任 RDP 证书）；密码存 Keychain；VNC 支持无认证/VNC 密码/Apple Remote Desktop/UltraVNC 认证、色深画质（8/16/24 位）与库内剪贴板同步；RDP 支持 TLS/CredSSP(NLA)（低于 v5 先确认、仅本次允许）、自签证书首次/变更指纹确认、画质（自动/兼容）与分辨率（初始 + Display Control 会话内调整）、剪贴板文本发送/接收；统一 12 秒连接超时与失败分类、可断开、最多 4 倍缩放/双指平移/适应屏幕、触控点按/拖动/长按右键或右键点按模式、键盘条（Ctrl/Alt/Shift/Win 或 ⌘ + Esc/Tab/方向/Home/End/PgUp/PgDn/Del/Ins/F1–F12）与文字输入（`RemoteDesktopStore.swift`、`RemoteDesktopView.swift`、`RemoteDesktopCanvas.swift`、`RemoteDesktopKeys.swift`、`VNCSession.swift`、`RDPSession.swift`，RoyalVNCKit（vendored commit 090b96ed，清单改用 CryptoSwift 1.10.0）+ RDPKit 0.10.0）；未真机验证；VNC 不支持 VeNCrypt/TLS，RDP 不支持 Standard RDP Security |
| 日志 | logcat 实时流、等级过滤、关键字过滤、清空、导出过滤/全部（`AdbView.swift` `logcatSection`） |
| 遥控 | 方向键/确认/返回/主页/菜单/音量/电源/通知栏/最近任务/息屏、触摸板、ASCII 文字输入、交互式 PTY shell（SwiftTerm，shell v2/WINCH）与命令模式并存（`AdbView.swift` `keypad`、`console`、`TerminalPane.swift`、`AdbTouchPad`） |
| 镜像 | scrcpy 内核、硬解、满屏、SDL 触摸直通、手势/三键导航、边缘侧滑返回、兼容触摸（单指）、画质（码率/长边/帧率/编码器）、音频转发、息屏、剪贴板双向同步、屏幕键盘（`MirrorView.swift`、`MirrorQuality.swift`、`ScrcpyBridge`） |
| 截图录屏 | `screencap` 多 display 降级、`screenrecord` 抽帧兜底、录屏时长/码率/分辨率、存相册（`AdbExtras.swift`） |
| 安装 | 本地单包/split APK 多选流式安装（`install-create/write/commit`）、`-r -d -t -g`、装完启动、取消、失败原因翻译、推送回退（`ADBClient.installApkStreaming`/`installApkMultipleStreaming`、`AdbExtras.swift`） |
| 投屏 | DLNA 发现（SSDP 单播/组播/广播、Bonjour 种子、TCP 探活、诊断报告）、本地照片/视频/音乐、网址直投、WebDAV 浏览下载、外挂字幕、队列/循环/睡眠定时、音量、多目标同投、停止其他设备、封面、容器换封装（`CastModel.swift`、`Discovery.swift`、`MediaPrep.swift`、`MediaServer.swift`、`SOAP.swift`） |
| 局域网扫描 | Bonjour（扩展服务类型并同步 `NSBonjourServices`，读取 TXT 补型号/类型并可由 pdl/rp/ty 补判打印机）+ SSDP（单播/组播/广播，记录源 IP 并补拉 UPnP 描述取名）+ WS-Discovery 单播 Probe（`wsdp:Device` + `wprt:PrintDeviceType`，无需组播授权）+ LLMNR TCP 单播 PTR 反向查询（UDP 5355，RFC 4795 §2.4）+ 本机 /24 多端口 TCP 探测（445/22/5900/3389/80/443/554/631/9100/515/8080/8000/5000/5555，先预热再探在线主机）并行；按 IP 归并主机卡片（服务标签、来源、可停止/重扫）、点进看开放服务、发现来源与名称来源；名称优先级 WSD > Bonjour > SSDP friendlyName/型号 > NetBIOS > LLMNR > 反向 DNS > 推断；NetBIOS NBSTAT（RFC 1002 自实现，单播为主、广播 best-effort）对全部已发现主机查询，保留 6 字节网卡 MAC 并按随包 IEEE MA-L OUI 表（silverwind/oui-data BSD-2，生成 40,275 条 `Resources/oui.txt`）识别厂商，卡片/详情展示厂商与 MAC；iOS 普通 App 仍不能读系统 ARP 表，但 NBSTAT 返回的 MAC 可直接用于厂商识别；SMB/SSH/VNC/RDP/打印机预填主机跳转对应连接页，HTTP/HTTPS 可打开浏览器；入口在控制台首页「局域网扫描」卡片（未连 ADB 也能进）；仅参考 mDNSShark/KozBon 的归并思路与服务清单，未复用代码（`LANScannerModels.swift`、`LANScannerStore.swift`、`LANScannerView.swift`、`HostNameResolvers.swift`、`OUIResolver.swift`、`BonjourHarvest.swift`、`SmbDiscovery.swift`，复用 `PortProbe.swift`、`SSDP.swift`）；未真机验证 |
| 首页与 UI | ADB 与投屏设备按 IP 合并、历史设备、MD3Kit 组件与色板（`ContentView.swift`、`HomeModels.swift`、`MD3Kit.swift`、`Theme.swift`） |
| 关于页与许可 | 全部开源组件逐项列名称、许可证与可点击项目主页，含 swift2rtc（ISC，vendored 到 `ThirdParty/Swift2RTC`）/SwiftTerm/CryptoSwift/libsmb2/BoringSSL/SwiftNIO/SwiftTorrent/SwiftNIO Extras/IEEE OUI 数据（silverwind/oui-data BSD-2，生成 `Resources/oui.txt`）等依赖，并注明 AirPrint/Home Assistant 官方 API 为系统框架/官方接口；与 `Package.swift`、`ThirdParty/RoyalVNCKit`、`ThirdParty/Swift2RTC`、`THIRD_PARTY_NOTICES.md` 对齐；并写明调研结论：Swift/iOS 无成熟 WS-Discovery/NetBIOS 库（Shiny.Net.Discovery 是 .NET、flutter_local_device_discovery 是 Flutter 插件、TOSMBClient/libDSM 老旧且 SMB 用 AMSMB2、mDNSShark 无此协议），摄像头 ONVIF 发现/取流使用 swift2rtc，多路归并/名称优先级借鉴 Android Network Scanner（GPL-3.0 只借思路不抄代码），iOS 组播需 multicast entitlement 故单播+mDNS+端口扫描兜底；5.3.3 增加 WSD/LLMNR 单播、Bonjour TXT、NetBIOS MAC/OUI、9100/515 与 SMB 共享打印队列及 SMB 替代库评估结论（继续用 libsmb2），详见 `docs/5.3.3-research.md`；参考项目名称+许可证可点击（`AboutView.swift`、`THIRD_PARTY_NOTICES.md`） |

> README 的「DLNA 只走单播 M-SEARCH」已经过期：`Discovery.swift` 现在同时跑 unicast / multicast / broadcast，仍以真机结果为准。安全项（TLS 证书 pinning 已移除、`upgradeToTLS` 固定 50ms、私钥落盘位置）已在 FOLLOW-UP/AUDIT 跟踪，本文不重复。

## 总榜

| 排名 | 功能 | 区域 | 价值 | 成本 | 判断 |
| ---: | --- | --- | ---: | --- | --- |
| 1 | 系统应用冻结与恢复 | ADB | 5 | S | 快赢，需严格确认与关键包黑名单 |
| 2 | 设备文件直接投到电视 | ADB + 投屏 | 5 | M | 核心链路补全，优先做 |
| 3 | 镜像内中文/emoji 输入 | 镜像 | 4 | S | 复用剪贴板桥，解决现有 ASCII 限制 |
| 4 | 文件「打开方式」与分享入口 | 打磨 | 4 | S | 系统集成，成本低 |
| 5 | 运行时权限授予/撤销 | ADB | 4 | S | 调试和测试刚需 |
| 6 | 虚拟显示运行应用 | 镜像 | 5 | M | 依赖 scrcpy server 版本，先验证 |
| 7 | 镜像触摸路径验证与兼容模式多指补全 | 镜像 | 4 | M | 先验证 SDL 现状，避免重复实现 |
| 8 | 递归下载与批量文件操作 | ADB | 4 | M | 上传文件夹已有，反向缺失 |
| 9 | 设备端 APK / split APK 安装 | ADB | 4 | M | 设备上已有 APK 不该再下载一遍 |
| 10 | 通知读取与打开 | ADB | 4 | M | 解析格式有厂商差异，限制要写清 |
| 11 | 镜像硬件键盘/指针 | 镜像 | 4 | M | iPad 用户价值高 |
| 12 | Dynamic Type 与 VoiceOver 收口 | 打磨 | 4 | M | 现有固定字号和缺失标签较多 |
| 13 | HLS 转封装投屏 | 投屏 | 4 | M | 受 DRM/直播限制，只做无保护内容 |
| 14 | 镜像音频路由与音量 | 镜像 | 3 | S | 现有参数已具备，补 UI |
| 15 | 字幕编码与自动匹配 | 投屏 | 3 | S | 中文 SRT 常见 GBK |
| 16 | 镜像内截图/录屏 | 镜像 | 3 | S | 复用现有截图/录屏 |
| 17 | 危险操作确认与本地审计 | 打磨 | 3 | S | 批量卸载/清数据目前一键执行 |
| 18 | Face ID / 应用锁 | 打磨 | 3 | S | 可选，不是安全边界 |
| 19 | 扫安卓屏幕上的配对二维码 | ADB | 3 | M | 补另一种配对方向 |
| 20 | 投屏队列持久化 | 投屏 | 3 | S | 现在杀进程即丢 |
| 21 | 日志过滤增强 | ADB | 3 | M | tag/pid/包名/崩溃过滤 |
| 22 | 一键 bugreport / 诊断包 | ADB | 3 | S/M | 注意体积和隐私 |
| 23 | 画中画镜像 | 镜像 | 5 | L | 差异化强，但需改视频输出路径 |
| 24 | 传输队列与重试 | ADB | 4 | L | 依赖 AdbModel 拆分 |
| 25 | iPad 自适应布局 | 打磨 | 4 | L | MD3 navigation rail 缺口 |
| 26 | 多设备会话 | ADB | 4 | L | 依赖 AdbModel 拆分 |
| 27 | 镜像投到 DLNA 电视 | 镜像 + 投屏 | 4 | L | 研究项，电视兼容性不确定 |
| 28 | 安卓相机作为无线摄像头 | 镜像 | 4 | M/L | 先确认 scrcpy server 是否支持 |
| 29 | 英文界面本地化 | 打磨 | 4 | L | 适合 UI 稳定后再做 |
| 30 | Material You 种子色/主题切换 | 打磨 | 3 | L | 静态 token 需重构 |

---

## 1. 系统应用冻结与恢复 · ADB · 5/S

**做什么**：在应用列表和详情里区分「已安装」「已冻结」「系统应用」，支持单个或批量 `disable-user` / `enable`。冻结后应用从桌面消失、不再后台运行，但数据保留，随时可恢复。导出 APK 仍然可用。

**为什么**：电视盒子、车机和手机预装应用经常不能直接卸载，或者卸载后系统更新又装回来。`pm disable-user` 是 ADB 里最实用的去臃肿手段，不需要 root，也不破坏分区。当前应用页只有强停、清数据、卸载，没有冻结。

**实现**：
- `AdbView.swift` 的 `packageSection` 加「冻结/恢复」动作，`AdbAppDetailSheet` 加状态行和开关。
- `AdbExtras.swift` 新增 `setAppEnabled(_:enabled:)`：`pm disable-user --user 0 <pkg>`、`pm enable <pkg>`；用 `pm list packages -d` 判断冻结状态，或从 `dumpsys package` 的 `enabled=` 读取。
- 复用现有 `packageQuery`、`batchMode`、`selectedPackages` 和 `uninstallFailureReason` 的错误翻译思路。
- 批量操作前弹出 `MDDialog`，列出将受影响的包名；关键包（launcher、systemui、settings、package installer、adb/无线调试相关）直接拒绝，并说明原因。

**风险**：冻结 launcher / systemui / settings 可能让设备界面不可用；部分厂商 ROM 忽略 `disable-user`；恢复仍需 ADB，若用户同时关闭无线调试会很难救。必须做关键包黑名单、明确不可逆提示，并保留「最近冻结」列表方便恢复。

## 2. 设备文件直接投到电视 · ADB + 投屏 · 5/M

**做什么**：在设备文件行的「更多」菜单里加「投到电视」。选中视频/音乐/图片后，先流式拉到本机临时目录，再进入现有投屏队列播放。文件大时显示下载进度，可取消；没有选中投屏设备时先弹出目标选择。

**为什么**：现在投屏来源只有相册、网址和 WebDAV。用户把视频放在安卓设备的 `/sdcard/Movies` 里，必须先下载到 iPhone「文件」，再从相册/文件重新选一次。ADB 文件页和投屏页是两个核心页面，却没有互通。

**实现**：
- `AdbView.fileMenuActions()` 增加动作，按扩展名判断 `MediaKind`，复用 `CastModel.kind(for:)` 或 `MediaKind.mime(forPath:fallback:)`。
- 用 `ADBClient.pullFile(remotePath:to:progress:)` 下到 `FileManager.default.temporaryDirectory` 的唯一文件；复用 `AdbModel.applyDownloadProgress` 的节流方式。
- 调 `CastModel.enqueueFile(at:title:kind:)`、`enqueue(_:)`、`playQueueItem(_:)`；`CastModel` 已经在 `AdbView` 里以 `model` 注入。
- 容器不兼容时由 `MediaPrep.prepare` 换 mp4；`MediaServer` 负责 Range/206。
- 下载完成后不要立即删临时文件，等 `CastModel.pruneTempFiles` 或停止投屏后再清理。

**风险**：大文件下载可能几分钟，用户容易以为卡死；临时文件占空间；电视可能不支持源编码；下载中断要清理半截文件。需要明确「先下载再投」的提示，不要把「投屏」写成「秒开」。

## 3. 镜像内中文/emoji 输入 · 镜像 · 4/S

**做什么**：镜像浮层加一个「输入文字」按钮。用户输入中文、emoji 或长文本后，App 把内容写入 iPhone 剪贴板，调用 scrcpy 的剪贴板同步下发到设备，再发送 `KEYCODE_PASTE`，最后恢复用户原来的剪贴板。

**为什么**：Android 的 `input text` 只支持 ASCII，现有触摸板也明确写了「中文无法通过 input text 输入」。中文用户搜索、聊天、填表单时几乎一定要输入中文。scrcpy 的剪贴板通道已经打通，不需要装 ADBKeyboard。

**实现**：
- `ScrcpyADBClient.pushClipboardToDevice()` 已经存在；它依赖 `UIPasteboard.general` 和 scrcpy 的 control socket。
- 在 `MirrorOverlayController` 加按钮，弹 `UIAlertController` 带文本框；提交时保存旧剪贴板，设置新值，调 `pushClipboardToDevice()`，等待约 200–400ms，再通过 `adb.client.shell("input keyevent 279")` 粘贴。
- 只在 `ScrcpyControlReady()` 为真时启用；失败时提示改用设备输入法。

**风险**：剪贴板同步有延迟，粘贴可能发生在内容到达前；Android 10+ 对后台剪贴板读取有限制；iOS 读取剪贴板可能弹系统粘贴授权；部分应用禁止粘贴；会短暂覆盖用户剪贴板，必须恢复；不保证所有输入框都接受粘贴。这个功能应做成「粘贴文本」而不是「模拟输入法」。

## 4. 文件「打开方式」与分享入口 · 打磨 · 4/S

**做什么**：把 APK、视频、音频、图片、文本注册为可打开类型。用户从「文件」、微信、浏览器或其它 App 分享进来时，直接进入安装、投屏、上传或预览流程，不必先打开 Adb Toolkit 再选文件。

**为什么**：现在所有入口都在 App 内部。装一个下载好的 APK 要「打开 App → 装 APK → 文件选择器」；投一个视频要「打开 App → 投屏 → 相册」。系统分享是最短路径，成本也不高。

**实现**：
- 根 `Info.plist` 增加 `CFBundleDocumentTypes` 和 `UTImportedTypeDeclarations`；APK 用 `com.android.package-archive`，媒体用 `public.movie` / `public.audio` / `public.image`，文本用 `public.text`。`LSSupportsOpeningDocumentsInPlace` 已经是 true。
- `App.swift` 或 `AppDelegate` 处理 `application(_:open:options:)` / `.onOpenURL`；按扩展名路由：APK → `installApkWithOptions`，媒体 → `CastModel.enqueueFile`，其它 → 上传到当前设备目录或存 Documents。
- 外部 URL 先 `startAccessingSecurityScopedResource()`，复制到临时目录再处理；APK 安装前保留一次确认。

**风险**：iOS 对 APK 没有系统 UTI，声明后也不保证所有来源都显示；App 未连接设备时要有落点；重复打开/同名文件要唯一化；不要把未知来源 APK 静默安装。

## 5. 运行时权限授予/撤销 · ADB · 4/S（已实现）

**做什么**：应用详情里把「声明权限」拆成「已授予 / 未授予 / 危险权限」，支持单个或批量 `pm grant` / `pm revoke`。改完可选手动强停应用，让权限状态立即生效。

**为什么**：测试和逆向调试经常要复现「拒绝权限后的行为」。现在只能看到 `dumpsys package` 里的声明列表，不知道哪些已授予，也不能在 App 里改。对普通用户，也能快速关掉某个应用的敏感权限。

**实现**：
- `AdbExtras.loadAppDetail` 已经解析 `dumpsys package <pkg>`；补充解析 `granted=true/false` 和 `runtime permissions:` 段。
- 危险权限列表用 `pm list permissions -g -d` 获取，避免把 normal 权限也做成开关。
- `AdbAppDetailSheet` 的权限行加 `MDSwitch` 或「授予/撤销」按钮；调 `pm grant <pkg> <perm>` / `pm revoke <pkg> <perm>`。
- 复用 `AdbModel.notice` 和 `append` 回显失败原因；批量操作前确认。

**风险**：撤销关键权限会让应用崩溃或无法启动；部分权限不能由 shell 授予；系统应用和预装应用行为不同；Android 版本对权限组和通知权限处理不同。默认只展示 dangerous 权限，并对「撤销」使用 error 色确认。

## 6. 虚拟显示运行应用 · 镜像 · 5/M

**做什么**：选择一个已安装应用，让 scrcpy 在安卓端新建虚拟显示并启动该应用，镜像里只显示这个应用，安卓手机本体仍可正常使用。适合在 iPhone 上开第二个微信/游戏/视频应用，不占用手机前台。

**为什么**：现在镜像就是整块手机屏幕，开镜像等于把手机交给 iPhone。虚拟显示是 scrcpy 已有的能力，能把「远程控制手机」变成「在 iPhone 上多开一个安卓应用」。

**实现**：
- `ScrcpyADBClient.m` 的 `buildScrcpyArgs` 已经支持 `startNewDisplay` + `displayWidth/displayHeight/displayDPI`，会拼成 `--new-display`；Swift 侧目前没有任何地方设置。
- 在 `optionArgumentKeyMapping` 增加 `startApp -> --start-app`，在 `MirrorQualitySettings.scrcpyOptions` 或新的「镜像模式」面板里传 `startNewDisplay`、`displayWidth/Height/DPI`、`startApp`。
- 应用列表复用 `AdbModel.packages`，只显示有 launcher intent 的应用（`cmd package resolve-activity --brief <pkg>`）。
- 启动失败或设备不支持时回退到普通镜像，并给出原因。

**风险**：需要 Android 10+ 和较新的 scrcpy server；`--start-app` 是否被当前 vendor 的 server 支持必须先验证。部分应用在虚拟显示上黑屏、检测多开、DRM 失败；虚拟显示没有 launcher，必须依赖 start-app。音频和输入行为也要真机验证。

## 7. 镜像触摸路径验证与兼容模式多指补全 · 镜像 · 4/M

**做什么**：先在真机确认实时镜像的双指缩放是否已经由 SDL 转发；如果已经支持，补回归测试和文档，不再重复实现。真正缺的是自定义触摸路径：兼容触摸模式只发单指 `input tap/swipe`，边缘返回路径的 `report` 也只取 `touches.first`。若实时模式验证为不支持，再把多指映射补到 `MirrorPassThroughView`。

**为什么**：代码里两条路径不一样。实时模式把非边缘触摸让给 SDL，理论上 SDL 会转发多指；兼容模式和边缘判定走自定义注入，固定 `fingerID = 1`。用户反馈双指缩放不可用时，需要先分清是哪条路径，避免把已经存在的 SDL 能力再写一遍。

**实现**：
- 真机验证实时模式：地图/相册双指缩放、两指旋转、双指点击；记录手势导航/三键导航两套设备的结果。
- 如果实时模式已支持：只补文档、回归用例和边缘返回与多指的冲突处理；兼容模式明确提示「不支持多指，切回实时触摸」。
- 如果实时模式不支持：`MirrorPassThroughView.report` 遍历 `touches`，给每个 `UITouch` 分配稳定 pointer id；`MirrorSession` 对每个 pointer 调 `ScrcpyADBClient.injectTouchAction(_:fingerID:...)`；边缘返回只在单指时启用。
- 兼容模式无法可靠做多指：`input` 命令只支持单指，`sendevent` 跨设备不可移植，不要为它写第二套注入。

**风险**：SDL 可能已经支持多指，最大风险是重复实现；自定义注入和 SDL 事件可能重复；pointer id 复用、掌压误触、边缘返回与缩放冲突；必须真机覆盖横竖屏。这个功能的第一产出应该是「现状结论」，不是代码。

## 8. 递归下载与批量文件操作 · ADB · 4/M

**做什么**：文件页支持多选（文件/文件夹），批量下载、删除、移动、复制。下载文件夹时递归创建本地目录，逐个 `pullFile`，显示当前文件和总进度，可取消并清理半截文件。

**为什么**：现在上传支持整个文件夹（`uploadFolder`），下载只有单文件；批量删除/移动也没有。用户从设备搬一个相册或项目目录，只能一个个点。

**实现**：
- 反向复用 `AdbView.uploadFolder` 的遍历思路：用 `ADBClient.listDirectoryEntries` 递归，`FileManager` 建本地目录，`pullFile` 写文件。
- 批量选择复用 `packageSection` 的 `batchMode` / `selectedPackages` 模式，新增 `selectedFiles`。
- 移动/复制优先用远端 `mv` / `cp -r`，失败再退回「下载 + 上传 + 删除」；路径统一走 `adbShellQuote`。
- 取消时删除本轮创建的本地半截文件和目录；远端不在取消时删源文件。

**风险**：符号链接可能造成递归环；大目录耗时长；同名文件要用 `uniqueDestination` 避让；本地存储可能被占满；部分目录 shell 无读权限。默认限制递归深度和文件数，超过时提示用户缩小范围。

## 9. 设备端 APK / split APK 安装 · ADB · 4/M（本地多选 split 已实现，设备端文件安装未做）

**做什么**：在设备文件页点 APK 直接安装，不必先下载到 iPhone。多选同一目录下的 base APK + split APK 时，走设备端 `install-create` / `install-write` / `install-commit` 会话一次装完。沿用现有 `-r -d -t -g` 选项和失败原因翻译。

**为什么**：现在安装只支持 iPhone 本地文件（`installApkStreaming(apkURL:)`）。如果 APK 已经在安卓设备上，用户要先下载再上传，白跑两遍网络。游戏和大型应用普遍是 split APK，当前单包安装装不全。

**实现**：
- 文件行对 `.apk` 显示「安装」；单包用 `client.shell("pm install -r -d -t -g <path>")`，或走 `exec:pm install` 流式通道。
- split 多选后用设备端会话：`pm install-create -r -d -t -g -S <总字节>` 拿 session id，逐个 `pm install-write -S <大小> <session> <名字> <path>`，最后 `pm install-commit <session>`。不要假设设备端有 `pm install-multiple`，那是 `adb install-multiple` 的主机侧实现。
- 可以复用 `ADBClient.sendServiceBytes` 和 `readInstallOutput` 处理本地 split 集合；但设备上已有文件时直接 shell 更省事。
- 安装完成后复用 `installLaunch` 和包名解析逻辑启动应用。

**风险**：厂商 ROM 可能禁止 shell 安装；split 集合不完整会 `INSTALL_FAILED_MISSING_SPLIT`；安装会话失败要清理；APK 签名不一致不能覆盖；从设备路径安装可能受 SELinux 限制。失败时要把 `pm` 原文完整回显。

## 10. 通知读取与打开 · ADB · 4/M

**做什么**：新增「通知」面板，列出当前活动通知的应用、标题、正文、时间和分组；点一条打开对应应用；支持刷新和按应用过滤。不做回复，不承诺 dismiss。

**为什么**：镜像或遥控时，用户不想为了看一条验证码/消息切回安卓屏幕。现在只有「展开/收起通知栏」，看不到内容。

**实现**：
- `client.shell("dumpsys notification --noredact")`，解析 `NotificationRecord` 段；用 `pkg=`、`android.title=`、`android.text=`、`when=` 取字段。
- 点按用 `monkey -p <pkg> 1` 或 `am start` 打开应用；失败时回显。
- 新面板可以挂在 `AdbPage` 下，或从信息页进入的 sheet；复用 `MDSection` / `MDRow`。
- 断开连接时清空列表；不要写入日志。

**风险**：不同 Android/ROM 的 `dumpsys notification` 格式差异大；`--noredact` 可能被限制；通知内容含验证码等敏感信息，不能上传、不能长期保存；回复和 dismiss 没有稳定公开命令，不要画不存在的按钮。

## 11. 镜像硬件键盘/指针 · 镜像 · 4/M

**做什么**：iPad/Mac 外接键盘可用方向键、Enter、Esc、Tab、Ctrl+C/V 等操作镜像；触控板点击映射为触摸，双指滚动映射为滑动。iPhone 外接键盘同样受益。

**为什么**：现在镜像浮层只有「屏幕键盘」按钮，硬件键盘的按键依赖 SDL 焦点，实际经常拿不到。iPad 用户接键盘后仍然只能用手点。

**实现**：
- `MirrorOverlayController` / `MirrorPassThroughView` 实现 `pressesBegan/Ended` 或 `UIKeyCommand`；文本输入走现有 `toggleScreenKeyboard()`。
- 导航键继续用 `adb.client.shell("input keyevent")`；组合键尽量映射到 scrcpy 的 key event（需要桥接层暴露一个发送 keycode 的方法，现有 `sendKeycodeEvent` 是内部实现）。
- 滚动用 `injectTouchAction` 合成上下滑动；指针点击映射为 tap。
- 快捷键避免和 iOS 系统快捷键冲突，先做方向键、Enter、Esc、Backspace、Tab、Ctrl+C/V。

**风险**：键盘焦点和第一响应者管理容易出问题；SDL 与 UIKit 的按键路径可能重复；iPad 指针 API 需要 iOS 13.4+，本项目 iOS 17 没问题；组合键在 scrcpy server 侧的映射要逐键验证。

## 12. Dynamic Type 与 VoiceOver 收口 · 打磨 · 4/M

**做什么**：把调用点里约 60 处固定 `.font(.system(size:))` 换成 `MDType` 或系统文字样式；给开关、滑杆、图标按钮、选中态补 accessibility label/value/traits；在 AX5 字号下检查列表、按钮行、镜像浮层不裁字。

**为什么**：MD3-AUDIT 已经统计过：全 App `dynamicTypeSize` / `@ScaledMetric` 为 0，固定字号大量存在。大字号和 VoiceOver 用户现在很难用。MD3 本身也要求可访问性。

**实现**：
- `MD3Kit.swift` 的 `MDType` 已经映射系统文字样式，优先替换调用点。
- 开关/滑杆按 MD3-AUDIT P1-1 加 `label` 参数，调用点传业务名称，不再统一读「开关」「进度」。
- 装饰图标 `.accessibilityHidden(true)`；列表行合并语义；对话框加 modal 语义和焦点管理。
- 需要真机开 VoiceOver 和最大字号逐页走。

**风险**：字号变大后固定高度容器会裁字；按钮行可能换行；MD3 组件默认字号和系统 scale 有 1–2pt 偏差；改动面广，容易引入布局回归。建议按页面分批做，不要一次全改。

## 13. HLS 转封装投屏 · 投屏 · 4/M

**做什么**：识别 `.m3u8` 后，不再直接丢给电视，而是用 AVFoundation 把可访问的 HLS 流转成 mp4，再通过现有本地 HTTP 服务投屏。显示导出进度和取消；DRM、直播流明确拒绝。

**为什么**：现在 `MediaPrep.prepare` 对 HLS 直接抛 `hlsIsPlaylist`，界面提示「电视自己得支持 HLS」。很多电视不支持 HLS，用户只能看着黑屏。对无 DRM 的点播流，转封装是可行路径。

**实现**：
- `MediaPrep.prepare` 增加 HLS 分支：`AVURLAsset` + `AVAssetExportSession`，优先 passthrough，失败再用 `AVAssetExportPresetHighestQuality`；输出到临时目录。
- 复用 `MediaServer.publish(fileURL:mime:)` 和 `CastModel.play` 的现有流程。
- 本地 `.m3u8` 只有在分片路径可解析时才处理；否则保留现有提示。
- 导出前检查 `asset.hasProtectedContent`，有 DRM 就停止。

**风险**：FairPlay/DRM 不能处理；直播流没有终点；导出可能很慢、占空间；部分服务器拒绝非播放器 UA；转码可能损失画质；HTTP 源可能被 ATS 拦截（根 `Info.plist` 只放行局域网，不全局关 ATS）。这个功能只能承诺「无保护的点播 HLS」，不能做成通用下载器。

## 14. 镜像音频路由与音量 · 镜像 · 3/S

**做什么**：镜像设置里增加「声音输出」：iPhone / 安卓设备 / 静音，以及镜像音量滑杆。退出镜像时恢复设备原音量。

**为什么**：现在 `MirrorSession.start` 固定 `enableAudio: true`，并且启动时把设备媒体音量压低/静音，退出再恢复。用户可能希望声音留在电视/音箱，或者完全静音。参数其实已经有了，只是没有 UI。

**实现**：
- `MirrorQualitySettings` 增加 `audioMode` 和 `volumeScale`，存 UserDefaults。
- `MirrorSession.start` 的 `adbOptions` 增加 `enableAudio`（false 时桥接层会映射成 `--no-audio`）和 `volumeScale`；`ScrcpyAudioVolumeScale` 已在桥接层存在。
- 在 `MirrorQualitySheet` 增加分段选择；镜像浮层可再放一个音量快捷键。

**风险**：Android 10+ 对音频采集有限制；蓝牙/耳机路由复杂；音画不同步；静音/恢复逻辑要和现有 `muteDeviceAudio` 合并，避免退出后设备仍然静音。

## 15. 字幕编码与自动匹配 · 投屏 · 3/S

**做什么**：挂载字幕时检测 UTF-8/UTF-16/GB18030，统一转成 UTF-8 SRT；投屏本地视频时自动找同目录、同文件名的 `.srt`；遇到 `.ass/.ssa` 提示电视可能不认。

**为什么**：中文 SRT 很多是 GBK/GB18030，直接按字节发给电视会乱码。现有 `CastModel.attachSubtitle` 只把原始 Data 写成 `.srt`，没有编码转换，也没有自动匹配。

**实现**：
- `CastModel.attachSubtitle` 读 Data 后先做 BOM/UTF-8 校验，失败再用 `CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))` 解码，最后写 UTF-8。
- 设备文件投屏时（见第 2 项），如果同目录存在同名 `.srt`，一并拉取并挂载。
- 复用现有 `writeTempFile`、`MediaServer.publish`、`SOAP.cast` 和进度恢复逻辑。

**风险**：编码猜测可能错；ASS 的样式/定位 DLNA 不支持；字幕时间轴和视频版本不匹配；转换失败时保留原文件并提示，不要静默替换。

## 16. 镜像内截图/录屏 · 镜像 · 3/S

**做什么**：镜像浮层侧栏加「截图」「录屏」两个按钮，直接调用现有 `captureScreenshot` / `startRecording`，完成后提示保存位置。

**为什么**：现在截图/录屏在信息页，镜像全屏时看不到。用户看到画面想截图，必须先退出镜像。

**实现**：
- `MirrorOverlayController` 增加按钮和回调；`MirrorSession` 持有 `AdbModel`，直接调 `adb.captureScreenshot()`、`adb.startRecording()` / `stopRecording()`。
- 录屏参数沿用 `AdbRecordOptionsSheet` 的上次设置；需要改参数时先退出镜像或弹一个小面板。
- 截图/录屏结果复用现有相册保存和 `AppNotice`。

**风险**：`screenrecord` 和镜像同时跑会增加设备负载；录屏期间旋转/息屏可能失败；浮层按钮多后侧栏变长，需要滚动或分组。

## 17. 危险操作确认与本地审计 · 打磨 · 3/S

**做什么**：卸载、清除数据、批量卸载、强杀进程、冻结系统应用、授予/撤销权限前，弹出明确说明影响的确认框。新增本地操作记录（时间、设备、动作、结果），可在「关于」或日志页查看和清空。

**为什么**：现在 `uninstall`、`clearData`、`uninstallSelected` 都是一键执行；批量卸载选错一次就不可逆。操作记录也能帮用户回想「刚才停了哪个应用」。

**实现**：
- `AdbView` / `AdbPanels` 加 `md3Dialog`，文案写清「会删除数据」「需要重新登录」「影响其他用户」等。
- `AdbModel` 增加最近 N 条 `AuditEntry`，存 UserDefaults；`clearPairingData` 时一并清空。
- 复用 `append` / `AppNotice` 显示结果；不要记录通知内容、密码、配对码等敏感字段。

**风险**：确认过多会让用户麻木；审计日志本身可能含包名/路径，只存本地；这不是安全边界，不能替代系统权限。

## 18. Face ID / 应用锁 · 打磨 · 3/S

**做什么**：可选开启「打开 App 时验证 Face ID」，或在执行卸载/清数据/冻结等动作前验证。验证失败回退设备密码。

**为什么**：ADB 控制权限很大，手机借给别人或放在桌上时，应用锁能挡一下误操作。实现成本低，系统框架直接支持。

**实现**：
- `LocalAuthentication` 的 `LAContext.evaluatePolicy(.deviceOwnerAuthentication, ...)`；设置项存 UserDefaults。
- 根 `Info.plist` 增加 `NSFaceIDUsageDescription`；没有这个键时 Face ID 会直接失败。
- 在 `AdbToolkitApp` / `AdbView.onAppear` 或危险动作入口调用；失败时显示原因，不锁死。
- 复用现有 `MDDialog` 和 `AppNotice`。

**风险**：Face ID 不可用/被锁定时要有密码回退；模拟器不支持；用户可能觉得烦，默认关闭；它不能防止已解锁设备上的恶意操作，只是操作门槛。

## 19. 扫安卓屏幕上的配对二维码 · ADB · 3/M

**做什么**：配对页增加「扫码配对」，用 iPhone 相机扫安卓「使用二维码配对设备」屏幕上显示的二维码，解析出服务名和密码后直接配对。

**为什么**：现在只支持「iPhone 显示二维码，安卓扫」。安卓端也会显示二维码给主机扫，相机路径步骤更少，而且在安卓相机坏掉/不方便扫时仍然可用。

**实现**：
- `AVCaptureSession` + `AVCaptureMetadataOutput` 的 `.qr` 类型；识别到字符串后交给 `ADBPairing.parseQRCode`（已存在，支持 `WIFI:T:ADB;S:...;P:...;;`）。
- 调 `ADBServiceBrowser.discoverPairingService(serviceName:timeout:)`，再走 `ADBPairing.pair(host:port:qrPassword:)`。
- 根 `Info.plist` 增加 `NSCameraUsageDescription`；扫码页复用 `QRCodePairingView` 的状态/步骤布局。
- 相机权限被拒时退回手动输入配对码。

**风险**：二维码格式/转义差异；相机权限；扫码后配对服务可能已经换端口；安卓屏幕反光/亮度；需要真机验证。

## 20. 投屏队列持久化 · 投屏 · 3/S

**做什么**：把当前队列、当前播放项、循环模式、睡眠定时保存到本地；App 被杀后重开可以恢复队列，默认暂停，不自动播放。

**为什么**：现在队列只在内存里，切后台被系统杀掉就全丢。用户排了十几条视频，回来要重新选。

**实现**：
- `MediaItem` 目前不是 Codable；新增 `QueueSnapshot: Codable`，只存标题、kind、本地文件路径、remoteURL、subtitleURL、byteSize。
- 在 `CastModel` 的队列变更处节流保存到 UserDefaults/JSON；启动时恢复并校验本地文件是否存在，缺失的条目标记出来。
- 复用 `pruneTempFiles` 的保留规则，避免恢复后文件已经被清掉。

**风险**：临时文件会被系统清理；安全作用域 URL 不能长期保存；恢复后自动播放会吓到用户；队列很大时 JSON 体积要限制。

## 21. 日志过滤增强 · ADB · 3/M

**做什么**：在现有等级 + 关键字过滤上，增加按 tag、pid、包名过滤，崩溃/ANR 快捷筛选，以及保存常用过滤预设。

**为什么**：`logcat -v threadtime` 输出量很大，现在只能按等级和关键字粗筛。排查某个应用或某个 tag 时，关键字会误匹配正文。

**实现**：
- `LogcatLine` 已经解析 threadtime；补充 tag/pid 字段，或按行做结构化解析。
- 包名 → pid 用 `pidof <pkg>`；pid 变化时刷新。
- `AdbModel.logcatQuery` / `logcatLevel` 旁边加 tag/pid 输入和预设菜单，预设存 UserDefaults。
- 导出沿用 `exportLogcat`，只是过滤条件更多。

**风险**：高吞吐时正则/多条件过滤会卡主线程；不同 Android 版本的 logcat 格式略有差异；pid 复用；预设要能一键清空。

## 22. 一键 bugreport / 诊断包 · ADB · 3/S/M

**做什么**：生成一份可分享的诊断材料：App 版本、设备信息、发现报告、当前过滤日志、最近操作记录；需要更深时再触发 `adb bugreport` 并拉回设备生成的 zip。

**为什么**：现在只能导出 logcat 或截图，用户报问题时缺少设备/网络/版本上下文。支持成本低，能明显减少来回问。

**实现**：
- 轻量诊断包用纯文本/JSON 写到 Documents，复用 `Info`、`DiscoveryReport`、`filteredLogcat`、`AuditEntry`；用 `ActivityShareSheet` 分享。
- `adb bugreport` 由设备端生成 zip，`client.shell("bugreport")` 或 `pullFile` 拉回；显示进度和取消。不要自己实现 zip。
- 生成前提示可能包含设备标识/日志内容，由用户决定是否分享。

**风险**：`bugreport` 很大、很慢；不同 ROM 输出路径不同；包含敏感信息；不要自动上传到任何服务。

## 23. 画中画镜像 · 镜像 · 5/L

**做什么**：把安卓镜像缩小到 iOS 画中画窗口，用户可以在使用其它 iPhone App 的同时继续看/操作安卓画面。

**为什么**：当前镜像是全屏 SDL 窗口，退出就停。PiP 是 iOS 上唯一合法的「后台继续看视频」路径，对监控、挂机、演示都很有价值。

**实现**：
- 技术验证优先：scrcpy-mobile 现在把解码帧交给 SDL 渲染，PiP 需要 `AVSampleBufferDisplayLayer` + `AVPictureInPictureController`。需要评估是在 `ScrcpyBridge` 暴露解码后的 `CVPixelBuffer`，还是增加第二条渲染路径。
- 触摸在 PiP 窗口里不可用，至少保证能看；控制仍回全屏。
- 音频走 `AVAudioSession` 的 playback 类别，退出时恢复。

**风险**：改动落在 Vendor 外的桥接层，但会碰 scrcpy 渲染路径；PiP 对内容类型/尺寸有要求；后台音频和 App Store 审核；实现量远大于普通 UI 功能。先做 spike，不要直接排期。

## 24. 传输队列与重试 · ADB · 4/L

**做什么**：上传/下载支持排队、逐项进度、单独取消、失败重试；可选同时跑 1–2 个任务，不再一次只能传一个文件。

**为什么**：现在 `downloadingName` / `uploadingName` 是单任务状态，文件页按钮在传输期间被禁用。批量搬文件只能等一个完成再点下一个。

**实现**：
- 把 `AdbModel` 里的 `downloadTask` / `uploadTask` 抽成 `TransferQueue`（actor 或 MainActor 状态机），每个任务复用 `ADBClient.pullFile/pushFile`。
- 先做串行队列，稳定后再开 2 并发；ADB 多 stream 并发需要确认设备端和 `maxData` 行为。
- 复用现有进度节流、取消清理、`uniqueDestination` 和错误回显。

**风险**：`AdbModel` 已经是 God Object（FOLLOW-UP 第 4 项），直接加队列会更乱；并发 ADB 流可能互相影响；取消/重试要避免重复文件。建议先拆 model 再做。

## 25. iPad 自适应布局 · 打磨 · 4/L

**做什么**：iPad 横屏用 MD3 navigation rail + 内容区，竖屏/分屏按宽度切换；手机继续用底部/顶部 tab。信息、应用、文件、日志、遥控、终端都能利用宽屏。

**为什么**：现在界面按手机宽度设计，iPad 上大量横向空白；MD3-AUDIT 也指出 `MDNavigationBar` 零调用、没有 navigation rail。

**实现**：
- `MD3Kit.swift` 增加 `MDNavigationRail`（80 宽、32 indicator、secondaryContainer 选中态），复用现有 `MDType` / `MDShape`。
- `AdbView` 用 `horizontalSizeClass` 在 rail + 内容 / 现有 tab 之间切换；`ContentView` 投屏页可在宽屏做左右分栏（设备列表 + 播放控制）。
- 不改手机布局的行为。

**风险**：iPad 分屏/台前调度下宽度会动态变化；状态和 sheet 的呈现位置要重新检查；没有 iPad 真机时只能编译验证。

## 26. 多设备会话 · ADB · 4/L

**做什么**：同时保留多台已连接设备（手机、电视、盒子），顶部切换当前设备；每个设备保留自己的文件路径、应用列表、日志和终端会话。镜像同一时间只允许一台。

**为什么**：现在 `AdbModel` 只有一个 `client` / `connectedHost`，换设备会清空上一个设备的状态。用户同时调试手机和电视时，只能反复重连。

**实现**：
- 依赖 `AdbModel` 拆分：把连接、文件、应用、日志、传输拆成 per-device `DeviceSession`，外层 `SessionStore` 管当前设备。
- `ADBClient` 本身可以多实例；历史记录和自动重连沿用现有逻辑。
- UI 顶栏加设备切换菜单；危险操作明确显示目标设备名称。

**风险**：这是架构级改动，不是加一个数组；scrcpy 全局状态只能有一个会话；内存/连接数增加；后台多连接会加速耗电。建议在 `AdbModel` 拆分完成后再做。

## 27. 镜像投到 DLNA 电视 · 镜像 + 投屏 · 4/L

**做什么**：把实时镜像流投到 DLNA 电视，iPhone 当遥控器/中转，电视显示安卓画面。声音可选转发。

**为什么**：现在的投屏只能播文件，镜像只能看 iPhone。把两者结合，能在电视上看安卓游戏/演示/直播 App，不需要额外硬件。

**实现**：
- 研究路径：scrcpy 输出 H.264，需要封装成电视可接受的 MPEG-TS/HLS，再通过 `MediaServer` 的本地 HTTP 提供；`SOAP.cast` 用 `SetAVTransportURI` 起播。
- 封装优先用已经链接进 App 的 Vendor FFmpeg（libavformat/libavcodec），不要手写 MPEG-TS muxer；`Package.swift` 已经链接这些库。
- `MediaServer` 目前是文件路由（`publish(fileURL:mime:)`），需要增加一个 chunked/live 路由；`UPnPCast` 的 DIDL 需要写 live 的 `protocolInfo`。
- 先做技术 spike：找一台电视验证 H.264/TS 的 DLNA 直播兼容性，再决定是否投入。

**风险**：DLNA 对直播流的支持极不统一；延迟、音画同步、seek 都没有标准答案；CPU/发热高；部分电视要求 Content-Length。不要在没有真机验证前承诺。

## 28. 安卓相机作为无线摄像头 · 镜像 · 4/M-L

**做什么**：把安卓手机/旧手机的后置或前置相机画面镜像到 iPhone，当作无线摄像头/监视器使用。

**为什么**：旧安卓手机可以变成网络摄像头，不需要在安卓端装 App。scrcpy 新版本支持 `--video-source=camera`，与现有镜像链路天然契合。

**实现**：
- `ScrcpyADBClient.m` 的 `optionArgumentKeyMapping` 增加 `videoSource -> --video-source`、`cameraId`、`cameraFacing`、`cameraSize` 等参数；UI 放在镜像模式选择里。
- 复用 `MirrorView` 的显示、截图、录屏；相机模式不需要触摸转发。
- 启动前检查设备相机是否被占用，失败时回退普通镜像。

**风险**：当前 vendor 的 scrcpy server 是否支持 camera source 必须先确认；相机权限/占用/厂商实现差异；没有音频；部分设备只支持特定分辨率；相机模式可能和虚拟显示/音频参数冲突。

## 29. 英文界面本地化 · 打磨 · 4/L

**做什么**：把界面文案抽到 String Catalog / `Localizable.strings`，提供英文；跟随系统语言，中文仍是默认。

**为什么**：项目是 MIT 开源，README 和 release 面向国际用户，但 App 只有中文。英文界面能扩大使用面，也能逼着把散落的硬编码文案收口。

**实现**：
- 用 Xcode String Catalog（`.xcstrings`）或 `Localizable.strings`；把 `Text("…")`、`AppNotice`、错误文案、按钮标题逐步替换为 `String(localized:)`。
- 先做高频路径：连接/配对、文件、镜像、投屏、错误提示；关于页和长说明后做。
- 保留中文原文作为开发语言，英文翻译单独审。

**风险**：文案量很大，容易漏；布局变长；动态拼接字符串（如「已连接 \(host)」）要用格式化占位符；没有本地化基础设施时一次性改完风险高。建议分页面提交。

## 30. Material You 种子色/主题切换 · 打磨 · 3/L

**做什么**：提供几套 M3 种子色（蓝、绿、紫、橙）和「跟随系统/浅色/深色」选择，所有 MD3 token 随主题切换；不做从 iOS 壁纸取色。

**为什么**：现在 `Theme.swift` 是固定 Google blue。M3 的个性化是产品卖点之一，用户也希望界面不要和应用图标/壁纸完全不搭。iOS 没有公开的壁纸主色 API，所以只能做「种子色选择」而不是真正的 Material You 动态取色。

**实现**：
- 短期：在 `Theme.swift` 预生成 3–4 套亮/暗 token，`ThemeController` 用 `@Published` 选当前套；视图通过 Environment 或把静态 `Color.md3*` 改成从 `ThemeController.shared` 读。
- 长期：引入 HCT/ tonal palette 计算（自己实现工作量大，可先手写预计算值）。
- 复用现有 `Color.md3(light:dark:)` 和所有 MD3Kit 组件；不新增依赖。

**风险**：`Color.md3*` 是静态 token，全 App 约几百处引用，改成动态主题是大范围重构；对比度和深色模式要逐套检查；不要为了「动态取色」引入不成熟的第三方库。

---

## 其他可选小项

这些不值得单独开大任务，但可以顺手做：

| 功能 | 做什么 | 为什么 | 实现 | 成本 | 风险 |
| --- | --- | --- | --- | --- | --- |
| 命令片段收藏 | 把 `quickCommands` 变成可编辑/收藏/排序，支持变量占位 | 现在 12 条写死，用户常用命令记不住 | `AdbModel.quickCommands` + UserDefaults；终端页复用 | S | 命令注入仍要 `adbShellQuote`；不要让片段静默执行危险命令 |
| 传输/录屏期间保持屏幕常亮 | 任务开始设 `UIApplication.shared.isIdleTimerDisabled = true`，结束恢复 | 大文件传输时 iPhone 自动锁屏会断 | 复用现有任务开始/结束点 | S | 忘记恢复会耗电；只在该任务期间开启 |
| 投屏设备别名/收藏 | 给电视/盒子起名、置顶、隐藏 | 同一网络设备多，名字常是型号 | 复用 `PairRecord` 的历史存储思路 | S | 设备 IP 变化后别名要按序列号/名称匹配 |
| 远程文本文件编辑 | 预览页对小型文本文件提供编辑并保存回设备 | 改配置/脚本不用导出再上传 | 复用 `pullFile` / `pushFile`、`FilePreview` | M | 编码、换行、权限、大文件；默认只允许 <1MB 文本 |
| ADB reverse 端口转发 | 把设备端口映射到 iPhone 上的本地服务 | 让安卓 App/浏览器访问 iPhone 上的调试服务 | ADBKit 增加 `reverse:forward:` 服务和本地监听 | L | 需要新协议/监听生命周期；iOS 后台限制；使用场景窄 |
| 应用数据备份/恢复 | 对 debuggable 应用走 `run-as`，root 设备走 `su` | 开发/迁移数据 | `run-as <pkg> tar` + pull/push | M/L | 非 root、非 debuggable 不可用；不能承诺通用备份 |

## iOS 平台限制与不做项

这些不是「还没排期」，而是当前平台/依赖下不应该承诺的功能：

| 限制 | 说明 | 结论 |
| --- | --- | --- |
| 后台投屏/镜像 | iOS 会在 App 进入后台后挂起进程；本地 HTTP 服务和镜像会话都会停。`beginBackgroundTask` 只有很短宽限期，静音音频保活既不可靠也不适合上架。 | 投屏/镜像明确要求前台；画中画只能解决「看」，不能解决「持续服务」 |
| USB OTG / USB ADB | iOS App 不能像桌面一样枚举 USB 设备、跑 `adb` 主机协议，也不能靠 USB 执行 `adb tcpip 5555`。 | 只支持无线 ADB；Android 11+ 用无线调试配对，老设备要求 5555 已开启 |
| AirPlay / Chromecast 控制 | iOS 没有公开 API 去控制任意 AirPlay/Chromecast 会话；`AVRoutePickerView` 只服务 App 自己的 AVPlayer；Google Cast 需要集成 SDK 和设备认证。 | 继续只做 DLNA；不要把「停止其他设备」扩展到 AirPlay/Chromecast |
| DRM / 受保护内容 | FairPlay/Widevine、HDCP、需要登录的流媒体不能被转封装或代理；HLS 导出也会失败。 | HLS 功能只处理无保护点播；遇到 DRM 明确报错 |
| 通知回复/删除 | ADB shell 没有稳定、跨版本的 `dismiss` / `reply` 命令；通知监听需要用户授权 listener。 | 只读通知 + 打开应用；不画回复/删除按钮 |
| 应用数据备份 | `adb backup` 已废弃，Android 12+ 基本不可用；非 root 只能 `run-as` debuggable 应用。 | 不作为通用功能；只在明确标注限制时提供 |
| 系统级端口监听 | iOS App 只能在自己的沙盒内监听，不能把 iPhone 变成局域网通用网关；本地网络权限和组播 entitlement 还会限制发现。 | 本地 HTTP 服务只用于当前投屏/传输，不承诺公网/跨网段 |
| 跨 VLAN / 子网发现 | mDNS/SSDP 默认不出子网，路由器 AP 隔离也会阻断。 | 手动输入 IP 仍可连；不承诺自动发现 |
| 屏幕录制音频 | Android `screenrecord` 的音频能力随版本/厂商变化；scrcpy 音频转发只覆盖镜像会话。 | 录屏功能保持现有视频为主；音频需求走镜像录音另评估 |
| Widget / Live Activity / 分享扩展 | 需要额外的 extension target，xtool 对多 target 打包的支持要单独验证。 | 不放进近期路线；先确保主 App 稳定 |
| App Store 审核 | ADB shell、安装 APK、冻结系统应用等能力在 App Store 分发时可能被质疑；当前项目以未签名 IPA 侧载为主。 | 文档和关于页要写清用途；不要把这些能力包装成绕过系统限制 |

## 建议落地顺序

1. **系统应用冻结/恢复**：S，先做关键包黑名单和确认框，真机覆盖电视/手机各一台。
2. **文件打开方式**：S，先接 APK 和视频，验证 Info.plist 合并后系统分享里能出现。
3. **运行时权限**：S，先只做 dangerous 权限，避免权限列表过长。
4. **设备文件投电视**：M，先做单文件 + 进度 + 取消，批量/文件夹后补。
5. **镜像内中文输入**：S，先验证剪贴板同步时序和 `KEYCODE_PASTE`，再补输入框。
6. **虚拟显示 / 镜像触摸验证**：M，先验证 scrcpy server 能力，再决定是否投入多指改造。

验证说明：本次只写文档，没有改代码，也没有在 Linux 上编译 iOS target。涉及 ADBKit 协议层的新增项（如果为 split 流式安装新增会话方法，或做 ADB reverse 转发）需要在有 Swift 工具链的机器上 `cd ADBKit && swift test`；涉及 UI、镜像、投屏的功能必须在 xtool + 真机上验证，不能只靠阅读代码判断可用。

---

## 大胆想法与 fastboot

> 本节不进总榜，也不改上面的排序。胆量指差异化程度，可行性按 iOS 17 + 当前代码库估：S 约 1–2 天，M 约 3–7 天，L 两周以上或需要架构调整。所有“可行”都以真机验证为准。

### fastboot：普通手机不能从 iPhone 刷

**结论：能从 iPhone 做的只有三件事——把设备重启到 bootloader/fastbootd/recovery、刷机前读取状态、给出桌面端操作指引。刷机本身不行。**

| 路径 | 可行性 | 原因 |
| --- | --- | --- |
| USB fastboot（bootloader） | 不可能 | iOS 第三方 App 没有公开 USB host API。`ExternalAccessory` 只服务 MFi 认证配件；安卓手机不是 MFi 配件，fastboot 也不是 EA 协议。 |
| USB fastbootd | 不可能 | fastbootd 只是把 fastboot 从 bootloader 搬到 Android userspace，传输仍是 USB。 |
| TCP fastboot | 理论可行，实际没有手机 | 较新的 platform-tools 主机端有 TCP transport / `fastboot connect`（具体版本和命令拼写我没有把握）；设备端支持集中在 Cuttlefish、开发板一类，stock 手机 bootloader 不监听 TCP。 |
| UDP fastboot | 不适用 | U-Boot 有 fastboot over UDP，面向开发板，不是手机。 |
| `adb reboot bootloader` / `fastboot` / `recovery` / `download` / `edl` | 可行（按设备支持） | 只是发一条 reboot 命令；重启后 ADB 断开，iPhone 立刻失去控制面。 |
| root + `dd` 写分区 | 技术上可行，不建议 | 不是 fastboot；写错分区没有恢复路径，iPhone 也救不了。不要做成产品功能。 |

**为什么 fastbootd 也不行**：fastbootd 是 Android 10+ 的 userspace fastboot，用于动态分区。`adb reboot fastboot` 能进去，但进去之后负责刷分区的是电脑上的 fastboot，不是 iPhone。它运行在带网络栈的 Linux 用户态，但 AOSP 默认只提供 USB transport；是否有厂商在 fastbootd 里开 TCP，我没有可靠依据。即便有，刷机中途 Wi-Fi 掉线、休眠、IP 变化都会中断写分区，这不是无线调试级别的风险。

**如果真要做 TCP fastboot 客户端**：协议本身不复杂，4 字节十六进制长度 + 命令，响应 `OKAY` / `FAIL` / `DATA` / `INFO`；放在 ADBKit 里做一个独立 transport 大约一天。问题不在客户端，在没有设备可连。不要为假设排期。

**无线刷机的风险**（如果某天真有设备支持）：

- fastboot 传输没有认证和加密；能连到端口的人就能发 `flash` / `erase` / `oem` 命令。设备侧的解锁确认不是传输层安全。
- 写分区不是事务性的；断电/断网可能留下半写状态。A/B 设备有回滚槽，但 bootloader 刷坏仍然要 USB/EDL 救。
- 解锁 bootloader 会清数据，影响保修、支付和 DRM；anti-rollback 可能让降级直接变砖。
- iPhone 没有 USB 救砖能力，这些风险没有兜底。

**能做的三件事**：

1. **重启菜单 · S**：ADBKit 的 `reboot(mode:)` 已经支持带参（`ADBClient.swift`），UI 目前只调了默认重启。加 `bootloader` / `fastboot` / `recovery` / `download` 选项即可，按设备能力显示。确认框写清“设备会断开无线 ADB，需要 USB 或实体键才能回来”。重启后不要无限轮询，直接显示桌面端下一步。
2. **刷机前检查 · S**：只读 `getprop`，展示 `ro.bootloader`、`ro.boot.slot_suffix`、`ro.boot.verifiedbootstate`、`ro.boot.flash.locked`、`ro.boot.vbmeta.device_state`、`ro.boot.veritymode`、`ro.build.version.security_patch`、`ro.product.*`、`ro.build.fingerprint`。这些值只作参考，不保证厂商都填对。不要根据它自动判断“可以刷”。
3. **操作指引 · S**：重启后给“音量键选择、电源键确认”“连 USB 后跑 `fastboot devices`”这类步骤，可复制一段命令给桌面端。这是这个功能真正的落点：iPhone 负责准备和确认，刷机在电脑上做。

**不建议做**：

- 把 TCP fastboot 当卖点。几乎没有手机支持，用户试一次失败就会归咎于 App。
- EDL / Odin / SP Flash Tool 集成。都是 USB 主机侧工具。
- 一键 `adb reboot edl`。会把设备送进 iPhone 更救不了的状态；如果保留，只能放在高级入口并明确警告。
- root + `dd` 刷分区。不可逆，没有恢复路径。

### 大胆想法（按胆量排序）

| 想法 | 胆量 | 可行性 | 判断 |
| --- | ---: | --- | --- |
| 实时视觉自动化（OCR 点按 + 宏录制） | 5 | M | 截屏 → Vision 找字 → 点按；录触摸/按键为可重放任务。不依赖 uiautomator，游戏/WebView/Flutter 也能用。 |
| 多设备手机墙 | 5 | L（v1 M） | v1 用 `takeScreenshot` 做 2–5 秒缩略图，选中一台再开镜像；实时多路要改 ScrcpyBridge 全局状态。iPad 是主场景。 |
| iPhone 反向投屏到安卓/电视 | 5 | L/不确定 | ReplayKit 广播扩展抓屏，VideoToolbox/FFmpeg 封 TS/HLS，MediaServer 输出到 DLNA。卡在扩展 target 打包和后台广播，先做 spike。 |
| 换机助手（Android→Android，iPhone 中转） | 4 | M | 导出 APK/split、列应用、传到新机安装；数据只有 debuggable/root 能迁。不要承诺“一键换机”。 |
| 设备实验室批量运维 | 4 | L | 批量安装、截图、改设置、重启、同步输入、出报告。依赖多设备会话和传输队列。 |
| 副屏/DeX 镜像 | 4 | M（需验证） | 桥接层已有 `displayId -> --display-id`，Swift 没入口；用 `--display-id` 镜像 DeX/车机/副屏，和 #6 的“新建虚拟显示”是两件事。 |
| 实时翻译/字幕叠加 | 4 | M/不确定 | 复用 OCR，用 iOS 17.4+ Translation 框架在镜像上叠字幕；系统语言包和延迟要先验。 |
| 跨网远程控制 | 4 | S/M（复用 VPN） | 用户自己开 Tailscale/WireGuard，App 支持手动 host:port 和书签；mDNS 不跨网。不要内嵌 VPN，entitlement 和运维都不划算。 |
| 安卓当 Wi-Fi/蓝牙勘测仪 | 4 | M | Wi-Fi 扫描为主（`cmd wifi`），蓝牙只能拿适配器/已配对状态；iPhone 看信道拥堵/漫游。Android 版本和权限差异大。 |
| 旧手机监控节点 | 4 | M/L | 复用相机镜像 + Vision 移动侦测，本地录制/WebDAV，前台告警；依赖 #28。 |
| 通知/剪贴板接力 | 3 | M | 通知收进 App（#10），剪贴板双向历史；iOS 粘贴授权和后台限制要写清。 |
| 文件夹双向同步 | 3 | M | 按大小/时间/哈希增量，冲突策略明确；复用传输队列，后台只能 opportunistic。 |
| 游戏手柄映射 | 3 | M | GameController → keyevent/触摸；先做方向键/ABXY/肩键，摇杆映射要死区和连发。 |
| App Intents / 快捷指令 | 3 | S/M | 截屏、重启到 recovery、装 APK、开镜像做成 Shortcuts 动作；动作要短，别假设后台长连接。 |
| 去臃肿配置包/恢复点 | 3 | S | 在 #1 上做命名配置（电视/小米/三星）、导入导出、“最近冻结”恢复点；关键包永远排除。 |

读法：先看胆量 5 + 可行性 M 的项（OCR 自动化）；胆量 5 + L 的先做 spike，不排期；胆量 3 + S 的可以顺手做，但不要挤掉 #1–#5。

### 值得先验证的三个

**1. OCR 点按 + 宏录制（胆量 5 / 可行性 M）**

现有积木基本齐了：`grabScreenshot()` 返回 `UIImage`，`tap(normalized:)` 和 `ScrcpyADBClient.injectTouchAction` 都能注入，`displaySize` 已处理旋转后的坐标。缺的是 Vision 识图、把识别框映射回镜像/设备坐标、以及一个任务编辑器。

先做 spike，不要先做 UI：

- 两台设备各跑一个场景：一个普通列表页，一个游戏或 WebView。测 `VNRecognizeTextRequest` 的耗时和识别率，记录从截屏到可点的时间。
- 验证坐标：截图像素 → 设备坐标 → `input tap` / scrcpy 注入，横竖屏各测一次。
- 宏格式用 JSON，步骤只保留 `tap`、`swipe`、`text`、`keyevent`、`wait`、`waitForText`、`shell`、`screenshot`。回放只在前台运行，不假装能后台定时。
- `uiautomator dump` 作为第二定位器：能拿到结构化节点时更快更准，拿不到再退回 OCR。不要只做 OCR。
- 隐私写清：截图和识别都在本机，不上传；日志不记录屏幕内容。

风险：OCR 延迟通常几百毫秒，动态画面会点空；纯文字定位对图标按钮无效；不同分辨率/缩放下阈值要调。这个功能的价值不在“AI”，在“把重复操作变成可重放的任务”，不要引入 LLM。

**2. 多设备手机墙 v1（胆量 5 / 可行性 M）**

先做缩略图墙，不要一上来就多路 scrcpy。v1 可以只持有多个 `ADBClient`，每隔 2–5 秒对每台设备 `takeScreenshot`，复用 `isBlankFrame` 处理黑帧；点某一台再进入现有单设备镜像。这样不需要等 `AdbModel` 拆分，也不会碰 `ScrcpyBridge` 的全局状态。

v2 才是实时墙：每台设备一个 scrcpy 会话，需要先确认 `ScrcpyRuntime` / `ScrcpyADBClient` 的全局变量能否按 session 隔离，以及 iPhone/iPad 同时解多路 H.264 的功耗。设备实验室的批量操作也依赖 #24 传输队列和 #26 多设备会话。

风险：Wi-Fi 带宽、设备发热、截图被禁止（黑帧）、缩略图刷新把设备唤醒。默认只在前台、只对选中的设备开实时。

**3. 副屏/DeX 镜像（胆量 4 / 可行性 M，需验证）**

`ScrcpyADBClient.m` 的 `optionArgumentKeyMapping` 已经有 `displayId -> --display-id`，Swift 侧没有入口。先验证三件事：当前 vendor 的 scrcpy server 是否支持 `--display-id`；`dumpsys display` 能否稳定列出副屏 id；镜像副屏时音频和输入是否还走默认 display。验证通过后，加一个 display 选择器就能差异化，成本远低于 #6 的虚拟显示。三星 DeX、车机、带副屏的电视盒子是主要场景。

### 不建议做

- **通用 LLM/AI agent 自动点按**：不可控、隐私边界模糊、每次都要联网或带模型；OCR + 规则 + 宏更稳，也更容易解释失败。
- **云端中转/远程控制服务**：会把本地工具变成服务，带来账号、隐私、运维和合规成本；本项目继续坚持局域网。
- **把 iPhone 做成 ADB server/网关**：iOS 沙盒和后台挂起不允许长期监听，做了也没有稳定场景。
- **无线 fastboot**：见上，普通手机没有设备端支持。
- **依赖越狱、私有 API 或 App Store 灰色能力**：侧载也要能长期维护。
- **后台常驻镜像/投屏**：平台限制见上一节，不要用静音音频保活绕过。

### 和现有路线的关系

- OCR 自动化可以独立做，不依赖架构拆分；先 spike，再决定是否进总榜。
- 手机墙 v1 只需多 `ADBClient`；实时墙和设备实验室依赖 #24、#26。
- 换机助手依赖 #9 设备端安装、APK 导出、递归文件操作。
- 副屏镜像和 #6 共用参数入口，但先验证 server 能力。
- 去臃肿配置包依赖 #1，不要先做配置包再补冻结。
- 这些想法不应该插到 #1–#5 前面。先做快赢，再谈差异化；大胆方向先写验证结论，不写排期。

验证说明：本节只写文档，没有改代码。fastboot 的设备端支持、scrcpy `--display-id`、OCR 延迟、ReplayKit 扩展打包都必须在真机/对应工具链上验证；尤其不要把“TCP fastboot 主机端存在”当成“手机支持”。
