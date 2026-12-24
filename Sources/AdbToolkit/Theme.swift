import Foundation
import SwiftUI
import UIKit

/// M3 shape scale。组件圆角统一从这里取，调用点别再各写 10/14/16/24。
/// full 档用 Capsule/Circle 表达，不落成具体半径。
enum MDShape {
    static let extraSmall: CGFloat = 4
    static let small: CGFloat = 8
    static let medium: CGFloat = 12
    static let large: CGFloat = 16
    static let extraLarge: CGFloat = 28
}

/// M3 state layer 透明度。hover/focus 在触屏上基本用不到，先留 token。
enum MDState {
    static let hover: Double = 0.08
    static let focus: Double = 0.10
    static let pressed: Double = 0.10
    static let dragged: Double = 0.16
    static let disabledContent: Double = 0.38
    static let disabledContainer: Double = 0.12
}

struct MDShadow {
    var color: Color
    var radius: CGFloat
    var y: CGFloat
}

/// M3 elevation。目前只有对话框和模态底部 sheet 用得上。
enum MDElevation {
    static let level1 = MDShadow(color: Color.md3Shadow.opacity(0.10), radius: 3, y: 1)
    static let level3 = MDShadow(color: Color.md3Shadow.opacity(0.16), radius: 12, y: 4)
}

struct AppBackground: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.md3Surface
                if !reduceTransparency {
                    RadialGradient(
                        colors: [Color.md3Primary.opacity(0.18), .clear],
                        center: .topLeading,
                        startRadius: 8,
                        endRadius: max(proxy.size.width, proxy.size.height) * 0.82
                    )
                    RadialGradient(
                        colors: [Color.md3Secondary.opacity(0.11), .clear],
                        center: .bottomTrailing,
                        startRadius: 4,
                        endRadius: max(proxy.size.width, proxy.size.height) * 0.72
                    )
                }
            }
        }
        .ignoresSafeArea()
    }
}

struct MDGlassSurface: ViewModifier {
    var cornerRadius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return content
            .background {
                if reduceTransparency {
                    shape.fill(Color.md3ContainerLow)
                } else {
                    ZStack {
                        shape.fill(Color.md3ContainerLow.opacity(0.48))
                        shape.fill(.ultraThinMaterial)
                        shape.fill(
                            LinearGradient(
                                colors: [Color.white.opacity(0.13), .clear],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    }
                }
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(reduceTransparency ? 0.20 : 0.42),
                                 Color.md3Outline.opacity(0.14)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.8
                )
            }
            .shadow(color: .black.opacity(reduceTransparency ? 0 : 0.08), radius: 10, y: 4)
    }
}

extension View {
    func md3GlassSurface(cornerRadius: CGFloat = MDShape.medium) -> some View {
        modifier(MDGlassSurface(cornerRadius: cornerRadius))
    }
}

// MARK: - Material 3 调色板

extension UIColor {
    convenience init(md3Hex value: UInt32) {
        self.init(red: CGFloat((value >> 16) & 0xFF) / 255,
                  green: CGFloat((value >> 8) & 0xFF) / 255,
                  blue: CGFloat(value & 0xFF) / 255,
                  alpha: 1)
    }
}

extension Color {
    static func md3(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            UIColor(md3Hex: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }

    // M3 用 surface container 五档表达层级，不再只靠阴影。
    static let md3Surface = Color.md3(light: 0xFEF7FF, dark: 0x141218)
    static let md3SurfaceDim = Color.md3(light: 0xDED8E1, dark: 0x141218)
    static let md3SurfaceBright = Color.md3(light: 0xFEF7FF, dark: 0x3B383E)
    static let md3ContainerLowest = Color.md3(light: 0xFFFFFF, dark: 0x0F0D13)
    static let md3ContainerLow = Color.md3(light: 0xF7F2FA, dark: 0x1D1B20)
    static let md3Container = Color.md3(light: 0xF3EDF7, dark: 0x211F26)
    static let md3ContainerHigh = Color.md3(light: 0xECE6F0, dark: 0x2B2930)
    static let md3ContainerHighest = Color.md3(light: 0xE6E0E9, dark: 0x36343B)
    static let md3OnSurface = Color.md3(light: 0x1D1B20, dark: 0xE6E1E5)
    static let md3OnSurfaceVariant = Color.md3(light: 0x49454F, dark: 0xCAC4D0)
    // Google blue 方案；secondary/tertiary 不是随手中性色，必须带色调
    static let md3Primary = Color.md3(light: 0x0B57D0, dark: 0xA8C7FA)
    static let md3OnPrimary = Color.md3(light: 0xFFFFFF, dark: 0x062E6F)
    static let md3PrimaryContainer = Color.md3(light: 0xD3E3FD, dark: 0x0842A0)
    static let md3OnPrimaryContainer = Color.md3(light: 0x041E49, dark: 0xD3E3FD)
    static let md3Secondary = Color.md3(light: 0x00639B, dark: 0x7FCFFF)
    static let md3OnSecondary = Color.md3(light: 0xFFFFFF, dark: 0x003354)
    static let md3SecondaryContainer = Color.md3(light: 0xC2E7FF, dark: 0x004A77)
    static let md3OnSecondaryContainer = Color.md3(light: 0x001D35, dark: 0xC2E7FF)
    static let md3Tertiary = Color.md3(light: 0x146C2E, dark: 0x6DD58C)
    static let md3OnTertiary = Color.md3(light: 0xFFFFFF, dark: 0x00391B)
    static let md3TertiaryContainer = Color.md3(light: 0xC4EED0, dark: 0x00522C)
    static let md3OnTertiaryContainer = Color.md3(light: 0x00210B, dark: 0xC4EED0)
    static let md3Outline = Color.md3(light: 0x79747E, dark: 0x938F99)
    static let md3OutlineVariant = Color.md3(light: 0xCAC4D0, dark: 0x49454F)
    // MD3 error 色组：破坏性操作、失败提示统一走这四档，不要用系统的 .red
    static let md3Error = Color.md3(light: 0xB3261E, dark: 0xF2B8B5)
    static let md3OnError = Color.md3(light: 0xFFFFFF, dark: 0x601410)
    static let md3ErrorContainer = Color.md3(light: 0xF9DEDC, dark: 0x8C1D18)
    static let md3OnErrorContainer = Color.md3(light: 0x410E0B, dark: 0xF9DEDC)
    static let md3InverseSurface = Color.md3(light: 0x313033, dark: 0xE6E1E5)
    static let md3InverseOnSurface = Color.md3(light: 0xF4EFF4, dark: 0x313033)
    static let md3InversePrimary = Color.md3(light: 0xA8C7FA, dark: 0x0B57D0)
    static let md3SurfaceTint = Color.md3(light: 0x0B57D0, dark: 0xA8C7FA)
    static let md3Shadow = Color.black
    /// 模态遮罩。M3 的 scrim 固定黑色，不随亮暗切换
    static let md3Scrim = Color.black.opacity(0.32)
}

extension View {
    /// 只给背景形状加阴影，避免文字也被投影
    func md3Elevation(_ shadow: MDShadow) -> some View {
        self.shadow(color: shadow.color, radius: shadow.radius, x: 0, y: shadow.y)
    }
}

// MARK: - 固定目录

enum AppDirs {
    /// 文档目录。数组正常总有一项，但直接下标访问一旦为空就是启动即崩，
    /// 这里退到临时目录，最差也只是这次运行的东西不持久
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }
}
