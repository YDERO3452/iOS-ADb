import SwiftUI

/// 镜像画质预设与自定义参数。值会被翻译成 scrcpy 命令行参数，
/// 下发到 ScrcpyADBClient.buildScrcpyArgs 里已有的映射表。
enum MirrorQuality: String, CaseIterable, Identifiable {
    case dataSaver
    case balanced
    case high
    case ultra

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dataSaver: return "省流"
        case .balanced: return "均衡"
        case .high: return "高清"
        case .ultra: return "极致"
        }
    }

    var subtitle: String {
        switch self {
        case .dataSaver: return "2M · 长边 720 · 30fps"
        case .balanced: return "4M · 长边 1080 · 30fps"
        case .high: return "8M · 长边 1080 · 60fps"
        case .ultra: return "16M · 长边 1440 · 90fps"
        }
    }

    var bitRate: String {
        switch self {
        case .dataSaver: return "2M"
        case .balanced: return "4M"
        case .high: return "8M"
        case .ultra: return "16M"
        }
    }

    var maxSize: String {
        switch self {
        case .dataSaver: return "720"
        case .balanced, .high: return "1080"
        case .ultra: return "1440"
        }
    }

    var maxFPS: String {
        switch self {
        case .dataSaver, .balanced: return "30"
        case .high: return "60"
        case .ultra: return "90"
        }
    }
}

/// 画质设置：预设 + 三个可调项。存 UserDefaults，下次进镜像直接用。
@MainActor
final class MirrorQualitySettings: ObservableObject {
    static let shared = MirrorQualitySettings()

    private enum Keys {
        static let preset = "mirror.quality.preset"
        static let bitRate = "mirror.quality.bitrate"
        static let maxSize = "mirror.quality.maxSize"
        static let maxFPS = "mirror.quality.maxFPS"
        static let codec = "mirror.quality.codec"
    }

    @Published var preset: MirrorQuality {
        didSet { save() }
    }
    @Published var bitRate: Double {
        didSet { save() }
    }
    @Published var maxSize: Double {
        didSet { save() }
    }
    @Published var maxFPS: Double {
        didSet { save() }
    }
    /// h264 / h265 / av1
    @Published var codec: String {
        didSet { save() }
    }

    init() {
        let d = UserDefaults.standard
        preset = MirrorQuality(rawValue: d.string(forKey: Keys.preset) ?? "") ?? .balanced
        bitRate = d.object(forKey: Keys.bitRate) as? Double ?? 4
        maxSize = d.object(forKey: Keys.maxSize) as? Double ?? 1080
        maxFPS = d.object(forKey: Keys.maxFPS) as? Double ?? 30
        codec = d.string(forKey: Keys.codec) ?? "h264"
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(preset.rawValue, forKey: Keys.preset)
        d.set(bitRate, forKey: Keys.bitRate)
        d.set(maxSize, forKey: Keys.maxSize)
        d.set(maxFPS, forKey: Keys.maxFPS)
        d.set(codec, forKey: Keys.codec)
    }

    /// 当前三个值是不是正好等于某档预设。拖过滑杆就不该再打勾
    func matches(_ quality: MirrorQuality) -> Bool {
        let rate = Double(quality.bitRate.dropLast()) ?? 0
        let size = Double(quality.maxSize) ?? 0
        let fps = Double(quality.maxFPS) ?? 0
        return bitRate == rate && maxSize == size && maxFPS == fps
    }

    var codecLabel: String {
        Self.codecOptions.first(where: { $0.value == codec })?.label ?? codec
    }

    /// 面板顶部展示真正会下发的值，避免"设了不知道生效没有"
    var summaryText: String {
        "\(Int(bitRate))M · 长边 \(Int(maxSize)) · \(Int(maxFPS))fps · \(codecLabel)"
    }

    func applyPreset(_ quality: MirrorQuality) {
        preset = quality
        bitRate = Double(quality.bitRate.dropLast()) ?? 4
        maxSize = Double(quality.maxSize) ?? 1080
        maxFPS = Double(quality.maxFPS) ?? 30
    }

    // 供 Slider 使用
    static let codecOptions: [(value: String, label: String)] = [
        ("h264", "H.264"),
        ("h265", "H.265"),
        ("av1", "AV1"),
    ]

    /// 下发给 scrcpy 的参数字典
    var scrcpyOptions: [String: Any] {
        [
            "bitRate": "\(Int(bitRate))M",
            "maxScreenSize": "\(Int(maxSize))",
            "maxFPS": "\(Int(maxFPS))",
            "videoCodec": codec,
        ]
    }
}

/// 画质设置面板：四档预设 + 三个滑杆 + 编码器选择
struct MirrorQualitySheet: View {
    @ObservedObject var settings = MirrorQualitySettings.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    MDSection("当前生效值", footer: "改完在下次进入镜像时生效，已经开着的镜像不会中途换参数。") {
                        HStack {
                            Text(verbatim: settings.summaryText)
                                .font(MDType.body)
                                .foregroundStyle(Color.md3OnSurface)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 48)
                    }

                    MDSection("预设") {
                        VStack(spacing: 0) {
                            ForEach(MirrorQuality.allCases) { quality in
                                Button {
                                    settings.applyPreset(quality)
                                } label: {
                                    HStack(spacing: 12) {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(quality.title)
                                                .font(MDType.bodyStrong)
                                                .foregroundStyle(Color.md3OnSurface)
                                            Text(quality.subtitle)
                                                .font(MDType.labelSmall)
                                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                        }
                                        Spacer()
                                        if settings.matches(quality) {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundStyle(Color.md3Primary)
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 13)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                if quality != MirrorQuality.allCases.last {
                                    MDDivider()
                                }
                            }
                        }
                    }

                    MDSection("自定义", footer: "拖滑杆后按下面的值下发，预设勾选会消失；scrcpy 的分辨率按长边算，和手机标称的分辨率不是一回事。") {
                        VStack(spacing: 16) {
                            sliderRow("码率", value: $settings.bitRate, range: 1...20, unit: "M")
                            sliderRow("长边分辨率", value: $settings.maxSize, range: 480...2160, step: 120, unit: "")
                            sliderRow("帧率", value: $settings.maxFPS, range: 15...120, step: 5, unit: "fps")
                        }
                        .padding(.vertical, 14)
                    }

                    MDSection("编码器", footer: "H.265 / AV1 要设备端有对应的硬编。选了以后黑屏或连不上，换回 H.264。") {
                        VStack(spacing: 10) {
                            ForEach(MirrorQualitySettings.codecOptions, id: \.value) { option in
                                Button {
                                    settings.codec = option.value
                                } label: {
                                    HStack {
                                        Text(option.label)
                                            .font(MDType.body)
                                            .foregroundStyle(Color.md3OnSurface)
                                        Spacer()
                                        if settings.codec == option.value {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundStyle(Color.md3Primary)
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 12)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.bottom, 24)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
            }
            .background(AppBackground())
            .navigationTitle("镜像画质")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                           step: Double = 1, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(MDType.body).foregroundStyle(Color.md3OnSurface)
                Spacer()
                Text(verbatim: "\(Int(value.wrappedValue))\(unit)")
                    .font(MDType.label)
                    .foregroundStyle(Color.md3Primary)
            }
            Slider(value: value, in: range, step: step)
                .tint(Color.md3Primary)
        }
        .padding(.horizontal, 16)
    }
}
