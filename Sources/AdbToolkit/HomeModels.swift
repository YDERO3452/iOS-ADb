import SwiftUI

/// 一台设备可能同时是投屏目标和 ADB 目标，首页把它合成一条
struct UnifiedDevice: Identifiable {
    var id: String { ip }
    let ip: String
    var name: String
    var model: String
    var cast: CastDevice?
    /// 同一 IP 下发现了几套 DLNA 渲染器（电视系统 DLNA + 乐播之类）；0 表示只有 ADB 目标
    var castChannelCount = 0
    var adbHost: String?
    var adbPort: UInt16 = 5555
    var adbConnected = false
    var casting = false
    /// 只有历史里出现、当前没被发现的设备算离线：别和真在线的混在一起
    var online = true
}

struct UnifiedDeviceRow: View {
    let row: UnifiedDevice
    var onCast: () -> Void
    var onControl: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(row.adbConnected || row.casting
                          ? Color.md3PrimaryContainer
                          : Color.md3ContainerHigh)
                Image(systemName: "tv")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(row.adbConnected || row.casting
                                     ? Color.md3Primary
                                     : Color.md3OnSurfaceVariant)
            }
            .frame(width: 42, height: 42)

            VStack(alignment: .leading, spacing: 3) {
                Text(row.name)
                    .font(MDType.title)
                    .foregroundStyle(row.online ? Color.md3OnSurface : Color.md3OnSurfaceVariant)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(row.ip)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                    if row.casting { tag("投屏中") }
                    if row.cast == nil, row.castChannelCount > 0 { tag("仅可停止") }
                    if row.castChannelCount > 1 { tag("\(row.castChannelCount) 个通道") }
                    if row.adbHost != nil, !row.adbConnected { tag("ADB") }
                    if !row.online { tag("离线") }
                }
            }

            Spacer(minLength: 4)

            if row.cast != nil {
                MDTextAction("投屏") { onCast() }
            }
            if row.adbHost != nil {
                MDTextAction(row.adbConnected ? "控制" : "连接") { onControl() }
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 64)
    }

    private func tag(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Color.md3OnSecondaryContainer)
            .padding(.horizontal, 6)
            .frame(height: 16)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.md3SecondaryContainer))
    }
}
