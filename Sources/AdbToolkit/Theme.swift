import Foundation
import SwiftUI
import UIKit

/// 全局视觉：Material 3 实色体系，不用系统玻璃材质。
/// 旧名 Theme 保留（panelRadius / rowRadius / chipRadius 被 MD3 组件引用）。
enum Theme {
    static let panelRadius: CGFloat = 12
    static let rowRadius: CGFloat = 12
    static let chipRadius: CGFloat = 8
}

struct AppBackground: View {
    var body: some View {
        Color.md3Surface.ignoresSafeArea()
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

    static let md3Surface = Color.md3(light: 0xFEF7FF, dark: 0x141218)
    static let md3SurfaceLow = Color.md3(light: 0xF7F2FA, dark: 0x1D1B20)
    static let md3ContainerLow = Color.md3(light: 0xF7F2FA, dark: 0x1D1B20)
    static let md3Container = Color.md3(light: 0xF3EDF7, dark: 0x211F26)
    static let md3ContainerHigh = Color.md3(light: 0xECE6F0, dark: 0x2B2930)
    static let md3OnSurface = Color.md3(light: 0x1D1B20, dark: 0xE6E1E5)
    static let md3OnSurfaceVariant = Color.md3(light: 0x49454F, dark: 0xCAC4D0)
    static let md3Primary = Color.md3(light: 0x0B57D0, dark: 0xA8C7FA)
    static let md3OnPrimary = Color.md3(light: 0xFFFFFF, dark: 0x062E6F)
    static let md3PrimaryContainer = Color.md3(light: 0xD3E3FD, dark: 0x0842A0)
    static let md3OnPrimaryContainer = Color.md3(light: 0x041E49, dark: 0xD3E3FD)
    static let md3SecondaryContainer = Color.md3(light: 0xDDE2EF, dark: 0x3E4759)
    static let md3OnSecondaryContainer = Color.md3(light: 0x161B26, dark: 0xDDE2EF)
    static let md3Outline = Color.md3(light: 0x79747E, dark: 0x938F99)
    // MD3 error 色组：破坏性操作、失败提示统一走这四档，不要用系统的 .red
    static let md3Error = Color.md3(light: 0xB3261E, dark: 0xF2B8B5)
    static let md3OnError = Color.md3(light: 0xFFFFFF, dark: 0x601410)
    static let md3ErrorContainer = Color.md3(light: 0xF9DEDC, dark: 0x8C1D18)
    static let md3OnErrorContainer = Color.md3(light: 0x410E0B, dark: 0xF9DEDC)
}

extension View {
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
