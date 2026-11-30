import SwiftUI

/// 一台设备可能同时是投屏目标和 ADB 目标，首页把它合成一条
struct UnifiedDevice: Identifiable {
    var id: String { ip }
    let ip: String
    var name: String
    var model: String
    var cast: CastDevice?
    var adbHost: String?
    var adbPort: UInt16 = 5555
    var adbConnected = false
    var casting = false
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
                    .foregroundStyle(Color.md3OnSurface)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(row.ip)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                    if row.casting { tag("投屏中") }
                    if row.adbHost != nil, !row.adbConnected { tag("ADB") }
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
