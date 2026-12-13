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
