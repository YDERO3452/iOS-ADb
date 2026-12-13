# 停止其他设备投屏：资料整理（2026-12-14）

用户实测：根本停不了。猜测对方软件走其他投屏端口/协议。

## 已知事实
- 我们只能控制 DLNA/UPnP AVTransport（SOAP Stop，InstanceID=0）。
- AirPlay、Chromecast（Google Cast）、Miracast、厂商私有协议（乐播/投屏助手类）不在 AVTransport 管辖内，Stop 无效。
- 电视自带播放器/App 内播放同样不在 DLNA 渲染器内。

## 资料要点
- 有渲染器 ACK Stop 返回 200 却继续播放（wedged renderer），必须回读 TransportState 验证，不能信 200。
- 只 Stop 不够：有的固件会重新选中仍加载的 URI 自动恢复播放；SetAVTransportURI 传空字符串清掉 URI 才彻底。
- AVTransport 可有多个虚拟实例，InstanceID 由 ConnectionManager PrepareForConnection 分配；无 PrepareForConnection 时用 0。对方若用了非 0 实例，我们对 0 发 Stop 停的是空实例。
- 多控制点冲突按到达顺序解决，最后一条生效——对方 App 若有保活/自动恢复，会把 Stop 顶回去。

## 给 Claude 的干活方向
1. 停之前先 GetTransportInfo + GetMediaInfo：状态不是 PLAYING/PAUSED 或 URI 为空，说明播放不在 DLNA 通道，直接报「对方不在 DLNA 通道，停不了」而不是假成功。
2. Stop 后 SetAVTransportURI("") 清 URI，再回读验证；仍 PLAYING 则报失败并说明可能协议。
3. 尝试 InstanceID 0..3 逐个查状态，对 PLAYING 的实例发 Stop（注意副作用评估）。
4. 扫描时识别设备支持的协议（Bonjour _airplay/_googlecast 等已在 NSBonjourServices），界面标注「可停/不可停」。
5. 诊断日志：记录每台设备的 transportState、URI、Stop 响应码，方便用户反馈。

## 用户补充（重要）
用户在安卓上用过一款软件，能停别人正在投的、也能停投完关了 App 还在播的。
说明：DLNA 无会话所有权，任何控制点都能 Stop 同一渲染器——那款安卓软件就是做对了 DLNA 控制点。
所以我们停不了更可能是实现问题而非协议问题：
- 扫描没发现真正在播的渲染器（软件渲染器如乐播投屏端口/描述不同，被我们的发现过滤掉了）
- controlURL 取错（设备描述里多个 service/embedded device，取了第一个而非正在播的）
- SOAP 请求格式被电视静默拒绝（SOAPACTION 头、InstanceID、命名空间）
- Stop 发给了列表里的设备，但播放的是同 IP 的另一个渲染器服务
排查：诊断日志记录每台发现设备的描述 URL、controlURL、transportState、URI、Stop 响应；和能停的安卓软件对比发现结果。

## 发现层要点
- SSDP M-SEARCH 要多 ST：upnp:rootdevice、MediaRenderer:1、AVTransport:1、ssdp:all；只搜一种会漏软件渲染器。
- controlURL 常为相对路径，必须用 URLBase/LOCATION 解析。
- 描述里可有 embedded deviceList，每个子设备有自己的 serviceList；只看根设备会漏。
- 同 IP 可有多个渲染器（电视系统 DLNA + 乐播等软件渲染器），去重不能只按 IP，要按 UDN/controlURL。
- 乐播同时支持 AirPlay/DLNA/乐联私有协议；DLNA 通道能停，乐联通道停不了，需界面区分。

## 实测：LG smartshare 报 STOPPED（2026-12-14）
- 对方用 go2tv（标准 DLNA 投屏）往电视推送，我们探测 3 台 LG smartshare，GetTransportInfo
  的 0..3 实例全报 STOPPED，旧逻辑据此判成「不在 DLNA 通道」，实际内容在播。
- 现在的判断：TRANSITIONING 也算占用；所有实例额外回读 GetMediaInfo / GetPositionInfo，
  隔约 800ms 再采一次 RelTime，前进超过 0.3 秒就按播放中处理。停完复查同样做位置交叉验证，
  状态说 STOPPED 但位置还在走照样算没停住。
- 诊断日志逐实例记录 GetTransportInfo / GetMediaInfo / GetPositionInfo 的 HTTP 状态与 body 片段；
  HTTP 200 但 CurrentTransportState 缺失/为空（且不是非 0 实例的 Fault）算解析失败，
  该设备不报「已停止」，只报未确认。
