# 轮子审计

范围：`Sources/AdbToolkit`、`ADBKit/Sources`、`Sources/ScrcpyBridge`，对照 `Package.swift`、
`Package.resolved` 与现有三方许可。结论只按当前依赖集和 Apple 框架给，**本任务不新增依赖**。

> 2026-12-14 审计修复轮：P0 的三处重复与 P1 的 WebDAV 解析已落地；两个 mDNS 解析器只合并了
> host 字符串化，连接/超时生命周期仍按各自场景保留（配对是单次请求，发现是多代缓存）。
> 下表行号是修复前的位置，结论列已更新。

现有依赖（均为 MIT）：

| 依赖 | 版本 | 用途 |
| --- | --- | --- |
| ADBKit（本地包，源自 [iadb-ios](https://github.com/h33h/iadb-ios)） | 本地补丁 | ADB 传输、配对、shell、sync |
| SwiftTerm | 1.2.0（exact） | 终端 |
| UPnPCast | 1.0.0 | UPnP 设备描述、SOAP、DIDL、AVTransport |
| FlyingFox | 0.27.1 | 局域网 HTTP 文件服务 |
| scrcpy-mobile / scrcpy / SDL3 / FFmpeg | Vendor 预编译 | 镜像与解码 |

## 排名

| 优先级 | 位置 | 手写内容 | 可复用对象 | 结论 |
| --- | --- | --- | --- | --- |
| P0 | `AdbExtras.swift:543` | `humanSize` 自己算 G/M | `FileFormat.size` 已有 `ByteCountFormatter` | 已删除，统一用 `FileFormat.size` |
| P0 | `Models.swift:25-49`、`CastExtras.swift:36-45` | 扩展名 → MIME / 媒体类型，两套表 | `UniformTypeIdentifiers` + 保留一份表 | 已合并到 `MediaKind`，扩展名表只剩一份 |
| P0 | `SOAP.swift:143-151`、`CastModel.swift:1222-1234` | 秒数 → `m:ss` / `h:mm:ss` | `DateComponentsFormatter` 或 `Duration.formatted` | 已合并为 `FileFormat.clock` |
| P1 | `SSDP.swift` 整个文件 | M-SEARCH 拼包、UDP 组播/广播/单播、SSDP 头解析 | UPnPCast（README 与 `THIRD_PARTY_NOTICES.md` 均称其覆盖 SSDP） | 先核对 API，再替换可覆盖部分 |
| P1 | `BonjourHarvest.swift:11-133` | `NetServiceBrowser` + 手动 run loop 生命周期 | `NWBrowser`（`ADBKit` 已在用） | 替换 |
| P1 | `WebDAV.swift:79-126` | 正则切 XML 解析 PROPFIND | Foundation `XMLParser` | 已换成 `XMLParser`，href 保留百分号编码 |
| P1 | `ADBServiceBrowser.swift:150-195`、`ADBDeviceDiscovery.swift:243-343` | 两处 Bonjour 结果 → `NWConnection` 解析 host/port | 抽一份共享解析器 | host 字符串化已抽到 `NWEndpointHost`；连接/超时策略按场景保留 |
| P2 | `PortProbe.swift` | BSD socket 非阻塞 connect + poll | `Network.framework` | 保留 |
| P2 | `Discovery.swift:13-121` / `NetworkInfo` | `getifaddrs`、网段枚举 | `Network.framework` / `SystemConfiguration` | 保留 |
| P2 | `MD3Kit.swift` 整个文件 | Material 3 组件与对话框 | SwiftUI 原生 / 三方 M3 库 | 保留 |
| P2 | `ADBKit/.../Crypto/*` | SPAKE2、Ed25519 域运算、DER 证书 | CryptoKit / swift-certificates | 保留 |
| P2 | `ADBKit/.../ADBClient.swift`、`ADBStream.swift` | ADB 帧、shell v2、sync、流控 | iadb-ios 上游 | 保留 |
| P2 | `FilePreview.swift:656-679` | ImageIO 下采样 | `UIImage.preparingThumbnail` / ImageIO | 保留 |
| P3 | `DecimalDigits.swift` | 非 ASCII 数字归一 | `Character.wholeNumberValue` 直接写 | 保留 |

## P0：同依赖集内可以立刻收敛

### 1. `humanSize` 与 `FileFormat.size` 重复（已完成）

`AdbExtras.swift` 的 `humanSize` 已删除，存储状态卡改用 `FileFormat.size`。输出从 `3.1G`
变成 `3.1 GB`，全 App 只有一套大小格式。

### 2. 扩展名映射写了两份（已完成）

`CastModel.kind(for:)` 现在委托给 `MediaKind.kind(forPath:)`，媒体类型和 MIME 共用
`MediaKind` 里同一张扩展名表。DLNA 的 `dlnaFlags` 也收进 `MediaKind`，`SOAP` 不再自己维护
`JPEG_LRG` 字符串。

### 3. 时间码两套（已完成）

`SOAP.timecode` 和 `Double.timecode` 都改为 `FileFormat.clock`。保留“0 秒显示 `00:00`、
超过 1 小时才带小时”的行为；顺手夹住了非有限值和超出 `Int32` 的秒数，避免 `Int(Double)` 越界。
显示从四舍五入改为截断，进度显示最多差 1 秒。

## P1：需要先核对库能力

### 4. SSDP

`README.md:153`、`THIRD_PARTY_NOTICES.md:17` 和 `AboutView.swift:34` 都写 UPnPCast 负责 SSDP
发现，但 `SSDP.swift` 从 M-SEARCH 拼包到 `recvfrom` 全是自己写的，UPnPCast 实际只用于设备
描述和 SOAP。两个可能：

- UPnPCast 1.0.0 有公开的 SSDP discovery，能拿到 location/USN：替换组播、广播和响应解析；
- 没有公开入口：保留 `SSDP.swift`，同时改掉 README/AboutView 的“SSDP 由 UPnPCast 实现”说法。

无论哪种，单播网段扫描、ARP 预热、errno 诊断是本项目为 iOS 组播授权限制加的，不在通用库里，
应保留。替换时以 `DiscoveryReport` 的字段为准，不要丢诊断信息。

本轮还修了组播发送的一个实际 bug：`IP_MULTICAST_IF` 在 Darwin 上要的是 `struct in_addr`，
原代码传 `ip_mreq`，内核读到的接口地址是 0，绑 Wi-Fi 出接口一直没有生效。现在按
`in_addr` 传，`IP_ADD_MEMBERSHIP` 仍用 `ip_mreq`。

### 5. BonjourHarvest 与 ADBKit 的两种 mDNS

`BonjourHarvest` 用老 `NetServiceBrowser`，必须回主线程跑 run loop，还靠静态数组保活；
`ADBServiceBrowser` / `ADBDeviceDiscovery` 用 `NWBrowser`，没有这些约束。把电视种子发现改成
`NWBrowser`，与 ADB 发现共用“browse → resolve host/port”的小工具即可。

注意：每浏览一个服务类型，都必须同时出现在根 `Info.plist` 的 `NSBonjourServices` 里，否则
iOS 直接返回 -65555（`kDNSServiceErr_NoAuth`）。新增发现类型时两处一起改。

### 6. WebDAV 的 XML（已完成）

`WebDAV.swift` 已改用 `XMLParser` + 最小委托，按 localName 取 `response/href/collection`，
命名空间前缀和转义实体交给系统解析器。`href` 保留百分号编码（交给 URL 解析），只在生成
文件名时解码；顺手修了含空格/中文的文件名下载 URL 构造失败的问题。

### 7. ADB 两个 Bonjour 解析器（部分完成）

IPv4 host 字符串化已抽到 `ADBKit/.../NWEndpointHost.swift`，两处共用。完整的
`resolve(service:timeout:)` 没合并：配对浏览是“找到第一个就结束”的单次请求，设备发现是
持续多代合并的缓存，硬套一个解析器会把两种生命周期搅在一起。两边各自的超时/取消逻辑保持不变。

## P2：保留，理由明确

- **PortProbe / NetworkInfo**：`Network.framework` 能建连接，但不方便批量扫描时区分
  `ECONNREFUSED`、超时和 `EHOSTUNREACH`，也拿不到 IPv4 掩码。BSD socket 是系统 API，
  不是自研网络栈；这里的 ARP 预热和并发上限是设备发现效果的关键，换框架收益低。
- **MD3Kit**：产品要求 Material 3 视觉，原生 SwiftUI 没有对应组件；现成三方 M3 库维护度
  和覆盖面都不够，换过去等于换一套不兼容的样式。保留自绘，只有系统 `Slider` 这种无视觉
  差异的控件继续用原生。
- **ADBKit**：本身是 iadb-ios（MIT）的本地补丁版，不是从零实现；`ADBMessage.version` 与
  magic 校验的修复上游还没发版。没有更成熟的 SwiftPM ADB 客户端可换，保留。
- **SPAKE2 / Ed25519 / DER**：CryptoKit 没有 SPAKE2，也不暴露任意基点标量乘；`swift-certificates`
  可以替 DER 证书，但会新增依赖，本任务不做。以后若引入，先用 ADB 官方测试向量和真机配对
  回归，再删手写实现。
- **Shell quote、ADB 帧、shell v2、sync**：协议细节，已有单元测试（`ADBKit/Tests`），
  通用库不覆盖，保留。
- **ImageIO 下采样**：只是 `CGImageSourceCreateThumbnailAtIndex` 的薄封装，已经用了系统实现。
- **MediaPrep / PhotoSaver / QR**：分别用 AVFoundation、Photos、CoreImage，没有手写编解码。
- **MediaHTTPServer**：FlyingFox 的 `FileHTTPHandler` 负责 Range/206/HEAD，项目只做路由，
  这正是“不要自研 HTTP 服务”的正面例子。

## P3：保留但可以顺手简化

- `DecimalDigits.asciiDigits` 可改用 `Character.wholeNumberValue` 逐字符判断，省掉
  `CharacterSet` + `unicodeScalars` 两层；当前实现正确且有配对码测试，不急着动。
- `uniqueDestination`、`AppDirs`、临时目录清理没有 Foundation 等价 API，保留。
- `MediaKind.fileExtension` 可以用 `UTType.preferredFilenameExtension`，但它只服务投屏临时
  文件命名，改动收益很小。

## 不在本次范围

- 不新增 SwiftPM 依赖；上面提到的 `swift-certificates`、第三方 WebDAV 客户端都列为后续候选。
- 不替换 `Vendor/` 下的 scrcpy-mobile / FFmpeg / SDL3：这些是预编译产物，AGENTS.md 明确禁止改。
- 不做行为对比就不换 SSDP / MD3Kit：这两块牵涉真机兼容性，必须单独开任务验证。
