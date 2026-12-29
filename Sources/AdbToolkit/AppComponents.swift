import SwiftUI
import UIKit

/// 系统原生 的排版层级。保留调用点已经在用的名字，括号里是对应的 M3 role。
/// 用系统文字样式承载，Dynamic Type 放大时文字会跟着走，而不是钉死固定 pt。
enum AppType {
    static let display = Font.system(.title)                    // headline medium 28
    static let headline = Font.system(.title2, weight: .medium) // title large 22
    static let title = Font.system(.callout, weight: .medium)   // title medium 16
    static let body = Font.system(.subheadline)                 // body medium 15，接近 14
    static let bodyStrong = Font.system(.subheadline, weight: .medium) // label large 15，接近 14
    static let label = Font.system(.caption, weight: .medium)   // label medium 12
    static let labelSmall = Font.system(.caption2, weight: .medium) // label small 11
    /// 日志、包名、IP 这类等宽文本，跟 footnote 一起缩放
    static let mono = Font.system(.footnote, design: .monospaced)
}

/// 系统原生 分组容器：小标题 + 一张 surface container 底、12dp 圆角的卡片，行之间用分隔线。
struct AppSection<Content: View>: View {
    var title: String?
    var footer: String?
    var content: Content

    init(_ title: String? = nil, footer: String? = nil,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title.uppercased())
                    .font(AppType.labelSmall)
                    .tracking(0.6)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .padding(.leading, 4)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) { content }
                .appGlassSurface(style: .lightweight)
            if let footer {
                Text(footer)
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .padding(.leading, 4)
            }
        }
    }
}

struct AppGlassSection<Content: View>: View {
    var title: String
    var footer: String?
    var content: Content

    init(_ title: String, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(AppType.labelSmall)
                .tracking(0.6)
                .foregroundStyle(Color.appSecondaryLabel)
                .padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            content
                .padding(16)
                .appGlassSurface(cornerRadius: AppShape.large)
            if let footer {
                Text(footer)
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .padding(.leading, 4)
            }
        }
    }
}

struct AppProtocolBadge: View {
    var title: String

    var body: some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color.appSecondarySoftText)
            .padding(.horizontal, 7)
            .frame(height: 18)
            .background(Capsule().fill(Color.appSecondarySoft))
            .accessibilityLabel("协议：\(title)")
    }
}

struct AppStatusBadge: View {
    var title: String
    var tint: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(tint).frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(title)
                .font(AppType.labelSmall)
                .foregroundStyle(Color.appLabel)
                .lineLimit(2)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Capsule().fill(tint.opacity(0.12)))
    }
}

struct AppListSection<Content: View>: View {
    var title: String
    var footer: String?
    var content: Content

    init(_ title: String, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(AppType.labelSmall)
                .tracking(0.6)
                .foregroundStyle(Color.appSecondaryLabel)
                .padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            LazyVStack(spacing: 8) { content }
            if let footer {
                Text(footer)
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .padding(.leading, 4)
            }
        }
    }
}

struct AppEmptyState: View {
    var symbol: String
    var title: String
    var hint: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 20))
                .foregroundStyle(Color.appSecondaryLabel)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(AppType.body).foregroundStyle(Color.appLabel)
                Text(hint).font(AppType.labelSmall).foregroundStyle(Color.appSecondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .appGlassSurface(cornerRadius: AppShape.large)
    }
}

/// 系统原生 列表行：左标签、右值。右侧可以放任意控件。
struct AppRow<Trailing: View>: View {
    var label: String
    var leadingSymbol: String?
    var trailing: Trailing

    init(_ label: String, symbol: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.label = label
        self.leadingSymbol = symbol
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 12) {
            if let leadingSymbol {
                Image(systemName: leadingSymbol)
                    .font(.system(size: 24))
                    .foregroundStyle(Color.appSecondaryLabel)
                    .frame(width: 24)
                    .accessibilityHidden(true)
            }
            Text(label)
                .font(AppType.body)
                .foregroundStyle(Color.appLabel)
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
    }
}

/// 系统原生 分隔线
struct AppDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.appSeparator)
            .frame(height: 1)
            .padding(.leading, 16)
    }
}

/// 系统原生 按钮：filled / tonal / text / destructive，高度 40、全圆角
struct AppButton: View {
    enum Style { case filled, tonal, text, destructive }
    var title: String
    var symbol: String?
    var style: Style = .tonal
    var action: () -> Void

    init(title: String, symbol: String? = nil, style: Style = .tonal,
         action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.style = style
        self.action = action
    }

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 18, weight: .medium))
                        .accessibilityHidden(true)
                }
                Text(title).font(AppType.bodyStrong)
            }
            .foregroundStyle(isEnabled ? foreground : Color.appLabel.opacity(AppInteraction.disabledContent))
            .padding(.leading, symbol == nil || style == .text ? horizontalPadding : 16)
            .padding(.trailing, horizontalPadding)
            .frame(minHeight: 40)
            .background {
                if style != .text {
                    Capsule().fill(fill)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(AppInteractionStyle(stateLayer: isEnabled ? foreground : .clear,
                                       shape: Capsule()))
    }

    private var horizontalPadding: CGFloat {
        style == .text ? 12 : 24
    }

    /// M3 禁用态：标签 onSurface 38%，容器 onSurface 12%
    private var fill: Color {
        if !isEnabled {
            return style == .text ? .clear : Color.appLabel.opacity(AppInteraction.disabledContainer)
        }
        return background
    }

    private var foreground: Color {
        switch style {
        case .filled: return .appAccentText
        case .tonal: return .appSecondarySoftText
        case .text: return .appAccent
        case .destructive: return .appErrorSoftText
        }
    }

    private var background: Color {
        switch style {
        case .filled: return .appAccent
        case .tonal: return .appSecondarySoft
        case .text: return .clear
        case .destructive: return .appErrorSoft
        }
    }
}

/// 系统原生 顶栏：标题 + 副标题，右侧图标动作
struct AppTopBar<Trailing: View>: View {
    var title: String
    var subtitle: String?
    var trailing: Trailing

    init(_ title: String, subtitle: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body: some View {
        let bar = HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(AppType.headline)
                    .foregroundStyle(Color.appLabel)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle {
                    Text(subtitle)
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        if #available(iOS 26.0, macOS 26.0, *) {
            bar
                .padding(.horizontal, 8)
                .frame(minHeight: 56)
                .appGlassSurface(cornerRadius: AppShape.extraLarge)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
        } else {
            bar
                .padding(.horizontal, 16)
                .frame(minHeight: 64)
                .background(Color.appBackground)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(Color.white.opacity(0.22))
                        .frame(height: 0.7)
                }
        }
    }
}

/// 按下缩放，给调用点用的通用反馈；系统原生 内部组件改用状态层。
struct PressScaleStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.8 : 1)
            .scaleEffect(reduceMotion || !configuration.isPressed ? 1 : 0.97)
            .animation(reduceMotion ? nil : Animation.easeOut(duration: 0.12),
                       value: configuration.isPressed)
    }
}

/// M3 状态层：按下时叠 content color 的 10%。不是把整块内容调暗或缩放。
struct AppInteractionStyle<S: Shape>: ButtonStyle {
    var stateLayer: Color
    var shape: S
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                shape
                    .fill(stateLayer.opacity(configuration.isPressed && isEnabled
                                             ? AppInteraction.pressed : 0))
                    .allowsHitTesting(false)
            }
            .animation(reduceMotion ? nil : Animation.easeOut(duration: 0.1),
                       value: configuration.isPressed)
    }
}

// MARK: - 页面头部与常用控件

/// 每个分页自己的顶栏：标题 + 右侧动作
struct AppPageHeader<Actions: View>: View {
    var title: String
    var actions: Actions

    init(_ title: String, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.actions = actions()
    }

    var body: some View {
        HStack(spacing: 2) {
            Text(title)
                .font(AppType.title)
                .foregroundStyle(Color.appLabel)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            HStack(spacing: 2) { actions }
                .appGlassSurface(cornerRadius: 20, style: .interactive)
        }
        .padding(.leading, 4)
    }
}

/// 顶栏图标动作：44 圆形，按下反馈
struct AppIconAction: View {
    var symbol: String
    var label: String
    var tint: Color = Color.appSecondaryLabel
    var action: () -> Void

    init(_ symbol: String, _ label: String,
         tint: Color = Color.appSecondaryLabel,
         action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.tint = tint
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(AppInteractionStyle(stateLayer: tint, shape: Circle()))
        .accessibilityLabel(label)
    }
}

/// 顶栏文字动作
struct AppTextAction: View {
    var title: String
    var tint: Color = Color.appAccent
    var action: () -> Void

    init(_ title: String, tint: Color = Color.appAccent, action: @escaping () -> Void) {
        self.title = title
        self.tint = tint
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(AppType.bodyStrong)
                .foregroundStyle(tint)
                .padding(.horizontal, 12)
                .frame(minHeight: 40)
                .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(AppInteractionStyle(stateLayer: tint,
                                       shape: RoundedRectangle(cornerRadius: 20,
                                                               style: .continuous)))
    }
}

/// 系统原生 搜索栏：56 高、全圆角、surface container high 底。
struct AppSearchField: View {
    @Binding var text: String
    var placeholder: String
    var mono: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(Color.appSecondaryLabel)
            TextField(placeholder, text: $text)
                .font(mono ? AppType.mono : AppType.body)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(Color.appSecondaryLabel)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(AppInteractionStyle(stateLayer: Color.appSecondaryLabel,
                                               shape: Circle()))
                .accessibilityLabel("清除")
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
        .appGlassSurface(cornerRadius: AppShape.extraLarge, style: .interactive)
    }
}

/// 系统原生 filter chip：32 高、8 圆角；选中 secondary container + 勾，未选中只描边。
struct AppChip: View {
    var title: String
    var selected: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 18, weight: .semibold))
                        .accessibilityHidden(true)
                }
                Text(title).font(AppType.bodyStrong)
            }
            .foregroundStyle(selected ? Color.appSecondarySoftText
                                      : Color.appSecondaryLabel)
            .padding(.horizontal, 16)
            .frame(minHeight: 32)
            .background(RoundedRectangle(cornerRadius: AppShape.small, style: .continuous)
                .fill(selected ? Color.appSecondarySoft : .clear))
            .overlay {
                if !selected {
                    RoundedRectangle(cornerRadius: AppShape.small, style: .continuous)
                        .strokeBorder(Color.appStroke, lineWidth: 1)
                }
            }
        }
        .buttonStyle(AppInteractionStyle(stateLayer: selected ? Color.appSecondarySoftText
                                                            : Color.appSecondaryLabel,
                                       shape: RoundedRectangle(cornerRadius: AppShape.small,
                                                               style: .continuous)))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 系统原生 primary tabs：文字在左、选中项底部一条 primary 指示线，可横向滚动
struct AppTabRow<Item: Hashable>: View {
    let items: [Item]
    let title: (Item) -> String
    @Binding var selection: Item

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(items, id: \.self) { item in
                    let active = selection == item
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.easeOut(duration: 0.18)) { selection = item }
                    } label: {
                        VStack(spacing: 0) {
                            Text(title(item))
                                .font(AppType.bodyStrong)
                                .foregroundStyle(active ? Color.appAccent
                                                        : Color.appSecondaryLabel)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 48)
                            Rectangle()
                                .fill(active ? Color.appAccent : .clear)
                                .frame(height: 3)
                                .padding(.horizontal, 8)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(AppInteractionStyle(stateLayer: active ? Color.appAccent
                                                                     : Color.appSecondaryLabel,
                                                   shape: Rectangle()))
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(.horizontal, 8)
        }
        .appGlassSurface(cornerRadius: AppShape.large)
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
    }
}

/// 系统原生 switch：52×32 轨道，关闭态 16 滑块 + outline，开启态 24 滑块 + primary。
struct AppSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) { isOn.toggle() }
        } label: {
            Capsule()
                .fill(isOn ? Color.appAccent : Color.appCardTop)
                .frame(width: 52, height: 32)
                .overlay {
                    if !isOn {
                        Capsule().strokeBorder(Color.appStroke, lineWidth: 2)
                    }
                }
                .overlay(alignment: isOn ? .trailing : .leading) {
                    Circle()
                        .fill(isOn ? Color.appAccentText : Color.appStroke)
                        .frame(width: isOn ? 24 : 16, height: isOn ? 24 : 16)
                        .padding(isOn ? 4 : 8)
                }
        }
        .buttonStyle(AppInteractionStyle(stateLayer: isOn ? Color.appAccentText
                                                       : Color.appSecondaryLabel,
                                       shape: Capsule()))
        // 视觉 52×32，热区按 iOS 的 44pt 撑开
        .frame(height: 44)
        .contentShape(Rectangle())
        .accessibilityLabel("开关")
        .accessibilityValue(isOn ? "开启" : "关闭")
        .accessibilityHint("双击切换")
    }
}

/// 系统原生 不确定进度条：一条细轨上一段来回走的短条
struct AppIndeterminateBar: View {
    @State private var phase: CGFloat = -0.35
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.appCardTop)
                Capsule()
                    .fill(Color.appAccent)
                    .frame(width: w * 0.38)
                    .offset(x: w * phase)
            }
        }
        .frame(height: 4)
        .clipShape(Capsule())
        .onAppear {
            withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) {
                phase = 1.0
            }
        }
        .accessibilityLabel("处理中")
    }
}

/// 系统原生 slider：4 高轨道、20 圆点，拖动时叠 16% 状态层。
struct AppSlider: View {
    @Binding var value: Double
    var onEditingChanged: (Bool) -> Void = { _ in }
    @State private var dragging = false

    private let handle: CGFloat = 20
    private let halo: CGFloat = 40

    private var normalized: Double { min(max(value, 0), 1) }

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let clamped = CGFloat(min(max(value, 0), 1))
            let travel = max(w - handle, 1)
            let x = clamped * travel
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.appSecondarySoft)
                    .frame(height: 4)
                Capsule()
                    .fill(Color.appAccent)
                    .frame(width: max(2, x + handle / 2), height: 4)
                Circle()
                    .fill(Color.appAccent.opacity(AppInteraction.dragged))
                    .frame(width: halo, height: halo)
                    .offset(x: x - (halo - handle) / 2)
                    .opacity(dragging ? 1 : 0)
                Circle()
                    .fill(Color.appAccent)
                    .frame(width: handle, height: handle)
                    .offset(x: x)
            }
            .frame(maxHeight: .infinity)
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        if !dragging {
                            dragging = true
                            onEditingChanged(true)
                        }
                        let next = (g.location.x - handle / 2) / travel
                        value = min(max(Double(next), 0), 1)
                    }
                    .onEnded { _ in
                        dragging = false
                        onEditingChanged(false)
                    }
            )
        }
        .frame(height: 44)
        .accessibilityLabel("进度")
        .accessibilityValue(Text("\(Int((normalized * 100).rounded()))%"))
        .accessibilityAdjustableAction { direction in
            let next: Double
            switch direction {
            case .increment: next = min(normalized + 0.05, 1)
            case .decrement: next = max(normalized - 0.05, 0)
            @unknown default: return
            }
            onEditingChanged(true)
            value = next
            onEditingChanged(false)
        }
    }
}

/// 系统原生 图标按钮：tonal 是浅底圆，plain 无底
struct AppIconButton: View {
    enum Style { case plain, tonal, filled }
    var symbol: String
    var size: CGFloat = 44
    var style: Style = .tonal
    var active: Bool = false
    var tint: Color = Color.appSecondaryLabel
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: min(CGFloat(24), size * 0.55), weight: .medium))
                .foregroundStyle(iconColor)
                .frame(width: size, height: size)
                .background {
                    Circle().fill(background)
                }
        }
        .buttonStyle(AppInteractionStyle(stateLayer: stateLayer, shape: Circle()))
    }

    private var background: Color {
        switch style {
        case .plain: return .clear
        case .tonal: return active ? Color.appAccentSoft : Color.appSecondarySoft
        case .filled: return Color.appAccent
        }
    }

    private var iconColor: Color {
        switch style {
        case .plain: return active ? Color.appAccent : tint
        case .tonal: return active ? Color.appAccentSoftText : Color.appSecondarySoftText
        case .filled: return Color.appAccentText
        }
    }

    private var stateLayer: Color {
        switch style {
        case .plain: return tint
        case .tonal: return active ? Color.appAccentSoftText : Color.appSecondarySoftText
        case .filled: return Color.appAccentText
        }
    }
}

// MARK: - 输入框 / 对话框 / 底部菜单

/// 系统原生 filled 输入框：容器底 + 顶部浮动标签 + 底部指示线，聚焦时线变粗变 primary
struct AppFilledField: View {
    var label: String = ""
    var placeholder: String
    @Binding var text: String
    var secure: Bool = false
    var keyboard: UIKeyboardType = .default
    var mono: Bool = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !label.isEmpty {
                Text(label)
                    .font(AppType.labelSmall)
                    .foregroundStyle(focused ? Color.appAccent : Color.appSecondaryLabel)
                    .padding(.top, 8)
            }
            Group {
                if secure {
                    SecureField(placeholder, text: $text)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .font(mono ? AppType.mono : AppType.body)
            .keyboardType(keyboard)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .focused($focused)
            .foregroundStyle(Color.appLabel)
            .padding(.top, label.isEmpty ? 10 : 2)
            .padding(.bottom, 8)
            Spacer(minLength: 0)
            Rectangle()
                .fill(focused ? Color.appAccent : Color.appSecondaryLabel)
                .frame(height: focused ? 2 : 1)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
        .background(Color.appCardTop)
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: AppShape.extraSmall,
                                          topTrailingRadius: AppShape.extraSmall))
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
    }
}

/// 顶部 Toast 胶囊。列表页和控制页各挂一份，样式统一在这里。
struct AppToast: View {
    let text: String

    var body: some View {
        Text(text)
            .font(AppType.body)
            .multilineTextAlignment(.center)
            .foregroundStyle(Color.appLabel)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .appGlassSurface(cornerRadius: AppShape.small)
    }
}

/// dialog 里的一个动作
struct AppDialogAction: Identifiable {
    let id = UUID()
    var title: String
    var destructive: Bool = false
    var action: () -> Void
}

/// dialog 里的可选输入框
struct AppDialogField {
    var placeholder: String
    var text: Binding<String>
}

/// 系统原生 对话框：28 圆角、surface container high 底、右下角文字按钮
struct AppDialogCard: View {
    var title: String
    var message: String?
    var field: AppDialogField?
    var actions: [AppDialogAction]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(AppType.headline)
                .foregroundStyle(Color.appLabel)
                .accessibilityAddTraits(.isHeader)
            if let message, !message.isEmpty {
                Text(message)
                    .font(AppType.body)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            }
            if let field {
                AppFilledField(placeholder: field.placeholder, text: field.text)
                    .padding(.top, 18)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                ForEach(actions) { a in
                    Button(action: a.action) {
                        Text(a.title)
                            .font(AppType.bodyStrong)
                            .foregroundStyle(a.destructive ? Color.appError : Color.appAccent)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 40)
                            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                    .buttonStyle(AppInteractionStyle(
                        stateLayer: a.destructive ? Color.appError : Color.appAccent,
                        shape: RoundedRectangle(cornerRadius: 20, style: .continuous)))
                }
            }
            .padding(.top, 16)
        }
        .padding(24)
        .frame(maxWidth: 340)
        .appGlassSurface(cornerRadius: AppShape.extraLarge)
        .padding(.horizontal, 32)
    }
}

/// 底部菜单卡片：一列动作
struct AppMenuCard: View {
    var title: String?
    var items: [AppDialogAction]
    var onSelect: (AppDialogAction) -> Void = { _ in }

    var body: some View {
        VStack(spacing: 0) {
            if let title {
                Text(title)
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 6)
            }
            ForEach(items) { a in
                Button { onSelect(a) } label: {
                    HStack(spacing: 14) {
                        Text(a.title)
                            .font(AppType.body)
                            .foregroundStyle(a.destructive ? Color.appError : Color.appLabel)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 56)
                    .contentShape(Rectangle())
                }
                .buttonStyle(AppInteractionStyle(stateLayer: a.destructive ? Color.appError
                                                                         : Color.appLabel,
                                               shape: Rectangle()))
            }
        }
        .padding(.vertical, 8)
        .appGlassSurface(cornerRadius: AppShape.extraLarge, style: .interactive)
        .padding(.horizontal, 12)
    }
}

// MARK: - 对话框与菜单的呈现修饰符

private struct AppDialogModifier: ViewModifier {
    var title: String
    var message: String?
    var field: AppDialogField?
    var actions: [AppDialogAction]
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.overlay {
            if isPresented {
                ZStack {
                    Color.appScrim
                        .ignoresSafeArea()
                        .onTapGesture { isPresented = false }
                        .accessibilityHidden(true)
                    AppDialogCard(title: title, message: message, field: field,
                                 actions: dismissOnSelect(actions))
                        .accessibilityElement(children: .contain)
                        .accessibilityAddTraits(.isModal)
                }
            }
        }
    }

    /// 点任一动作都先收起对话框。菜单一直是这样；对话框之前要靠每个调用方
    /// 自己把 binding 置 false，漏一处就会停在屏幕上，还能重复触发破坏性操作。
    private func dismissOnSelect(_ actions: [AppDialogAction]) -> [AppDialogAction] {
        actions.map { action in
            AppDialogAction(title: action.title, destructive: action.destructive) {
                isPresented = false
                action.action()
            }
        }
    }
}

private struct AppMenuModifier: ViewModifier {
    var title: String?
    var items: [AppDialogAction]
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.overlay {
            if isPresented {
                ZStack(alignment: .bottom) {
                    Color.appScrim
                        .ignoresSafeArea()
                        .onTapGesture { isPresented = false }
                        .accessibilityHidden(true)
                    AppMenuCard(title: title, items: items) { a in
                        isPresented = false
                        a.action()
                    }
                        .padding(.bottom, 16)
                        .accessibilityElement(children: .contain)
                        .accessibilityAddTraits(.isModal)
                }
            }
        }
    }
}

extension View {
    /// 系统原生 对话框，替代系统 .alert
    func appDialog(title: String, message: String? = nil, field: AppDialogField? = nil,
                   isPresented: Binding<Bool>, actions: [AppDialogAction]) -> some View {
        modifier(AppDialogModifier(title: title, message: message, field: field,
                                  actions: actions, isPresented: isPresented))
    }

    /// 系统原生 底部菜单，替代系统 Menu / confirmationDialog
    func appMenu(title: String? = nil, isPresented: Binding<Bool>,
                 items: [AppDialogAction]) -> some View {
        modifier(AppMenuModifier(title: title, items: items, isPresented: isPresented))
    }
}

struct AdbLogcatView: View {
    @ObservedObject var adb: AdbModel

    @State private var followsLatest = true
    @State private var isStarting = false

    private var lines: [LogcatLine] { adb.filteredLogcat }

    var body: some View {
        VStack(spacing: 10) {
            header
            filterField
            levelPicker

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(lines) { line in
                            LogcatLineRow(line: line).equatable()
                                .id(line.id)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .scrollDismissesKeyboard(.interactively)
                .overlay {
                    if lines.isEmpty {
                        Text(adb.logcatLines.isEmpty
                             ? (adb.logcatOn ? "等待日志…" : "点开始采集")
                             : "无匹配日志")
                            .font(AppType.body)
                            .foregroundStyle(Color.appSecondaryLabel)
                            .allowsHitTesting(false)
                    }
                }
                .simultaneousGesture(DragGesture(minimumDistance: 4).onChanged { value in
                    if followsLatest, !lines.isEmpty, value.translation.height > 4 {
                        followsLatest = false
                    }
                })
                .onChange(of: lines.last?.id, initial: true) { _, lastID in
                    if followsLatest, let lastID { proxy.scrollTo(lastID, anchor: .bottom) }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    dock(proxy: proxy)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .appGlassSurface(cornerRadius: 24)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Logcat")
                    .font(AppType.title)
                    .foregroundStyle(Color.appLabel)
                HStack(spacing: 5) {
                    Circle()
                        .fill(adb.logcatOn ? Color.appTertiary : Color.appSecondaryLabel)
                        .frame(width: 6, height: 6)
                    Text(adb.logcatOn ? "采集中" : "已暂停")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                    Text("· \(lines.count) 行")
                        .font(AppType.labelSmall.monospacedDigit())
                        .foregroundStyle(Color.appSecondaryLabel)
                }
            }
            Spacer(minLength: 4)
            Menu {
                Button("导出筛选", systemImage: "line.3.horizontal.decrease.circle") {
                    adb.exportLogcat()
                }
                Button("导出全部", systemImage: "doc.on.doc") { adb.exportAllLogcat() }
                if let url = adb.logcatExportURL {
                    ShareLink(item: url) { Label("分享", systemImage: "square.and.arrow.up") }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(Color.appSecondaryLabel)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .accessibilityLabel("日志操作")
        }
        .padding(.leading, 5)
    }

    private var filterField: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color.appSecondaryLabel)
            TextField("tag:  pid:  level:  msg:", text: $adb.logcatQuery)
                .font(AppType.mono)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
            if !adb.logcatQuery.isEmpty {
                Button { adb.logcatQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color.appSecondaryLabel)
                        .frame(width: 36, height: 40)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除过滤")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .frame(minHeight: 48)
        .appGlassSurface(cornerRadius: 24, style: .interactive)
    }

    private var levelPicker: some View {
        HStack(spacing: 2) {
            ForEach(["全部", "V", "D", "I", "W", "E", "F", "A"], id: \.self) { level in
                let selected = adb.logcatLevel == level
                let tint = level == "全部" ? Color.appAccent : Self.levelColor(level.first)
                Button { adb.logcatLevel = level } label: {
                    Text(level)
                        .font(AppType.label)
                        .foregroundStyle(selected ? tint : Color.appSecondaryLabel)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background(selected ? tint.opacity(0.15) : .clear, in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(AppInteractionStyle(stateLayer: tint, shape: Capsule()))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(4)
        .appGlassSurface(cornerRadius: 24)
    }

    private func dock(proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 2) {
            Button {
                isStarting = true
                Task {
                    await adb.toggleLogcat()
                    isStarting = false
                }
            } label: {
                Label(adb.logcatOn ? "暂停" : (adb.logcatLines.isEmpty ? "开始" : "继续"),
                      systemImage: adb.logcatOn ? "pause.fill" : "play.fill")
                    .font(AppType.bodyStrong)
                    .foregroundStyle(adb.logcatOn ? Color.appError : Color.appAccent)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background((adb.logcatOn ? Color.appError : Color.appAccent).opacity(0.13),
                                in: Capsule())
            }
            .buttonStyle(AppInteractionStyle(stateLayer: adb.logcatOn ? .appError : .appAccent,
                                             shape: Capsule()))
            .disabled(isStarting)
            AppIconAction("trash", "清屏", tint: .appSecondaryLabel) {
                adb.clearLogcat()
                followsLatest = true
            }
            Spacer(minLength: 4)
            if followsLatest {
                Text("实时")
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .padding(.horizontal, 8)
            } else {
                AppTextAction("最新", action: {
                    followsLatest = true
                    if let last = lines.last { proxy.scrollTo(last.id, anchor: .bottom) }
                })
            }
            AppIconAction("square.and.arrow.down", "导出筛选日志") { adb.exportLogcat() }
            if let url = adb.logcatExportURL {
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(Color.appAccent)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .accessibilityLabel("分享日志")
            }
        }
        .padding(4)
        .appGlassSurface(cornerRadius: AppShape.extraLarge, style: .interactive)
        .padding(8)
    }

    static func levelColor(_ level: Character?) -> Color {
        guard let level else { return .appSecondaryLabel }
        switch level {
        case "E", "F", "A": return .appError
        case "W": return Color.appColor(light: 0x8A5100, dark: 0xFFB95C)
        case "I": return Color.appColor(light: 0x00766B, dark: 0x62DECD)
        case "D", "V": return Color.appColor(light: 0x265DB5, dark: 0x86B9FF)
        default: return .appSecondaryLabel
        }
    }
}

private struct LogcatLineRow: View, Equatable {
    let line: LogcatLine

    var body: some View {
        let tint = AdbLogcatView.levelColor(line.level)
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(tint)
                .frame(width: 3)
                .padding(.vertical, 2)
            Text(verbatim: line.text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(Color.appLabel)
                .lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .contextMenu {
            Button("复制整行", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = line.text
            }
        }
    }
}
