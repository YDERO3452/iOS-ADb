import Foundation
import SwiftUI
import UIKit

/// Shared corner radii for app surfaces.
/// full 档用 Capsule/Circle 表达，不落成具体半径。
enum AppShape {
    static let extraSmall: CGFloat = 4
    static let small: CGFloat = 8
    static let medium: CGFloat = 12
    static let large: CGFloat = 16
    static let extraLarge: CGFloat = 28
}

/// Interaction feedback opacities shared by custom controls.
enum AppInteraction {
    static let hover: Double = 0.08
    static let focus: Double = 0.10
    static let pressed: Double = 0.10
    static let dragged: Double = 0.16
    static let disabledContent: Double = 0.38
    static let disabledContainer: Double = 0.12
}

struct AppShadow {
    var color: Color
    var radius: CGFloat
    var y: CGFloat
}

/// Shadow presets for modal surfaces.
enum AppElevation {
    static let level1 = AppShadow(color: Color.appShadow.opacity(0.10), radius: 3, y: 1)
    static let level3 = AppShadow(color: Color.appShadow.opacity(0.16), radius: 12, y: 4)
}

struct AppBackground: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static let base = [
        Color.appColor(light: 0xD9E7FF, dark: 0x142347),
        Color.appColor(light: 0xF3F4FF, dark: 0x101326),
        Color.appColor(light: 0xD7F2F2, dark: 0x08272F)
    ]

    var body: some View {
        ZStack {
            if reduceTransparency {
                Color.appBackground
            } else {
                LinearGradient(colors: Self.base, startPoint: .topLeading, endPoint: .bottomTrailing)
                EllipticalGradient(
                    colors: [Color.appAccent.opacity(0.32), .clear],
                    center: UnitPoint(x: 0.06, y: 0.04),
                    startRadiusFraction: 0.04, endRadiusFraction: 0.52
                )
                EllipticalGradient(
                    colors: [Color.appSecondary.opacity(0.34), .clear],
                    center: UnitPoint(x: 0.98, y: 0.31),
                    startRadiusFraction: 0.06, endRadiusFraction: 0.44
                )
                EllipticalGradient(
                    colors: [Color.indigo.opacity(0.26), .clear],
                    center: UnitPoint(x: 0.22, y: 0.94),
                    startRadiusFraction: 0.03, endRadiusFraction: 0.50
                )
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

struct AppGlassSurface: ViewModifier {
    enum Style { case regular, interactive, lightweight }

    var cornerRadius: CGFloat
    var style: Style = .regular
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *), !reduceTransparency, style != .lightweight {
            let interactive = style == .interactive && isEnabled && !reduceMotion
            content.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            lightweightSurface(content, in: shape)
        }
        #else
        lightweightSurface(content, in: shape)
        #endif
    }

    private func lightweightSurface(_ content: Content, in shape: RoundedRectangle) -> some View {
        content
            .background {
                if reduceTransparency {
                    shape.fill(Color.appCard)
                } else {
                    ZStack {
                        shape.fill(Color.appCard.opacity(0.72))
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
                                 Color.appStroke.opacity(0.14)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.8
                )
            }
            .shadow(color: .black.opacity(reduceTransparency ? 0 : 0.06), radius: 3, y: 1)
    }
}

extension View {
    func appGlassSurface(cornerRadius: CGFloat = AppShape.medium) -> some View {
        appGlassSurface(cornerRadius: cornerRadius, style: .regular)
    }

    func appGlassSurface(cornerRadius: CGFloat = AppShape.medium, style: AppGlassSurface.Style) -> some View {
        modifier(AppGlassSurface(cornerRadius: cornerRadius, style: style))
    }
}

// MARK: - Semantic app colors

extension UIColor {
    convenience init(appHex value: UInt32) {
        self.init(red: CGFloat((value >> 16) & 0xFF) / 255,
                  green: CGFloat((value >> 8) & 0xFF) / 255,
                  blue: CGFloat(value & 0xFF) / 255,
                  alpha: 1)
    }
}

extension Color {
    /// 深浅色双值色（调用点传 hex）。
    static func appColor(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { trait in
            UIColor(appHex: trait.userInterfaceStyle == .dark ? dark : light)
        })
    }

    static let appBackground = Color(uiColor: .systemBackground)
    static let appBackgroundDim = Color(uiColor: .secondarySystemBackground)
    static let appBackgroundBright = Color(uiColor: .systemBackground)
    static let appCardBase = Color(uiColor: .systemBackground)
    static let appCard = Color(uiColor: .secondarySystemBackground)
    static let appCardMid = Color(uiColor: .tertiarySystemBackground)
    static let appCardRaised = Color(uiColor: .secondarySystemGroupedBackground)
    static let appCardTop = Color(uiColor: .tertiarySystemGroupedBackground)
    static let appLabel = Color(uiColor: .label)
    static let appSecondaryLabel = Color(uiColor: .secondaryLabel)
    static let appAccent = Color.accentColor
    static let appAccentText = Color.white
    static let appAccentSoft = Color.accentColor.opacity(0.16)
    static let appAccentSoftText = Color.accentColor
    static let appSecondary = Color(uiColor: .systemTeal)
    static let appSecondaryText = Color.white
    static let appSecondarySoft = Color(uiColor: .systemTeal).opacity(0.16)
    static let appSecondarySoftText = Color(uiColor: .systemTeal)
    static let appTertiary = Color(uiColor: .systemGreen)
    static let appTertiaryText = Color.white
    static let appTertiarySoft = Color(uiColor: .systemGreen).opacity(0.16)
    static let appTertiarySoftText = Color(uiColor: .systemGreen)
    static let appStroke = Color(uiColor: .separator)
    static let appSeparator = Color(uiColor: .separator)
    static let appError = Color(uiColor: .systemRed)
    static let appErrorText = Color.white
    static let appErrorSoft = Color(uiColor: .systemRed).opacity(0.16)
    static let appErrorSoftText = Color(uiColor: .systemRed)
    static let appInvertedBackground = Color(uiColor: .label)
    static let appInvertedLabel = Color(uiColor: .systemBackground)
    static let appInvertedAccent = Color.accentColor
    static let appAccentTint = Color.accentColor
    static let appShadow = Color.black
    /// Modal backdrop tint.
    static let appScrim = Color.black.opacity(0.32)
}

extension View {
    /// 只给背景形状加阴影，避免文字也被投影
    func appElevation(_ shadow: AppShadow) -> some View {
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
