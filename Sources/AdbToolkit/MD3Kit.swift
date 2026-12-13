import SwiftUI
import UIKit

/// Material 3 的排版层级。保留调用点已经在用的名字，括号里是对应的 M3 role。
/// 用系统文字样式承载，Dynamic Type 放大时文字会跟着走，而不是钉死固定 pt。
enum MDType {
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

/// MD3 分组容器：小标题 + 一张 surface container 底、12dp 圆角的卡片，行之间用分隔线。
struct MDSection<Content: View>: View {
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
                    .font(MDType.labelSmall)
                    .tracking(0.6)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .padding(.leading, 4)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) { content }
                .background(RoundedRectangle(cornerRadius: MDShape.medium, style: .continuous)
                    .fill(Color.md3ContainerLow))
            if let footer {
                Text(footer)
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .padding(.leading, 4)
            }
        }
    }
}

/// MD3 列表行：左标签、右值。右侧可以放任意控件。
struct MDRow<Trailing: View>: View {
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
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .frame(width: 24)
                    .accessibilityHidden(true)
            }
            Text(label)
                .font(MDType.body)
                .foregroundStyle(Color.md3OnSurface)
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
    }
}

/// MD3 分隔线
struct MDDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.md3OutlineVariant)
            .frame(height: 1)
            .padding(.leading, 16)
    }
}

/// MD3 按钮：filled / tonal / text / destructive，高度 40、全圆角
struct MDButton: View {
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
                Text(title).font(MDType.bodyStrong)
            }
            .foregroundStyle(isEnabled ? foreground : Color.md3OnSurface.opacity(MDState.disabledContent))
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
        .buttonStyle(MDStateLayerStyle(stateLayer: isEnabled ? foreground : .clear,
                                       shape: Capsule()))
    }

    private var horizontalPadding: CGFloat {
        style == .text ? 12 : 24
    }

    /// M3 禁用态：标签 onSurface 38%，容器 onSurface 12%
    private var fill: Color {
        if !isEnabled {
            return style == .text ? .clear : Color.md3OnSurface.opacity(MDState.disabledContainer)
        }
        return background
    }

    private var foreground: Color {
        switch style {
        case .filled: return .md3OnPrimary
        case .tonal: return .md3OnSecondaryContainer
        case .text: return .md3Primary
        case .destructive: return .md3OnErrorContainer
        }
    }

    private var background: Color {
        switch style {
        case .filled: return .md3Primary
        case .tonal: return .md3SecondaryContainer
        case .text: return .clear
        case .destructive: return .md3ErrorContainer
        }
    }
}

/// MD3 顶栏：标题 + 副标题，右侧图标动作
struct MDTopBar<Trailing: View>: View {
    var title: String
    var subtitle: String?
    var trailing: Trailing

    init(_ title: String, subtitle: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(MDType.headline)
                    .foregroundStyle(Color.md3OnSurface)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle {
                    Text(subtitle)
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 64)
        .background(Color.md3Surface)
    }
}

/// 按下缩放，给调用点用的通用反馈；MD3Kit 内部组件改用状态层。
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
struct MDStateLayerStyle<S: Shape>: ButtonStyle {
    var stateLayer: Color
    var shape: S
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                shape
                    .fill(stateLayer.opacity(configuration.isPressed && isEnabled
                                             ? MDState.pressed : 0))
                    .allowsHitTesting(false)
            }
            .animation(reduceMotion ? nil : Animation.easeOut(duration: 0.1),
                       value: configuration.isPressed)
    }
}

/// MD3 底部导航栏：图标 + 文字，选中项背后有 active indicator
struct MDNavigationBar<Item: Hashable>: View {
    let items: [Item]
    let symbol: (Item) -> String
    let title: (Item) -> String
    @Binding var selection: Item

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items, id: \.self) { item in
                let active = selection == item
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeOut(duration: 0.18)) { selection = item }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: symbol(item))
                            .font(.system(size: 24, weight: active ? .semibold : .regular))
                            .frame(width: 64, height: 32)
                            .background(
                                Capsule().fill(active ? Color.md3SecondaryContainer : .clear)
                            )
                            .foregroundStyle(active ? Color.md3OnSecondaryContainer
                                                    : Color.md3OnSurfaceVariant)
                            .accessibilityHidden(true)
                        Text(title(item))
                            .font(MDType.label)
                            .foregroundStyle(active ? Color.md3OnSurface : Color.md3OnSurfaceVariant)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 80)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .background(Color.md3Container.ignoresSafeArea(edges: .bottom))
    }
}

// MARK: - 页面头部与常用控件

/// 每个分页自己的顶栏：标题 + 右侧动作
struct MDPageHeader<Actions: View>: View {
    var title: String
    var actions: Actions

    init(_ title: String, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.actions = actions()
    }

    var body: some View {
        HStack(spacing: 2) {
            Text(title)
                .font(MDType.title)
                .foregroundStyle(Color.md3OnSurface)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            actions
        }
        .padding(.leading, 4)
    }
}

/// 顶栏图标动作：44 圆形，按下反馈
struct MDIconAction: View {
    var symbol: String
    var label: String
    var tint: Color = Color.md3OnSurfaceVariant
    var action: () -> Void

    init(_ symbol: String, _ label: String,
         tint: Color = Color.md3OnSurfaceVariant,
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
        .buttonStyle(MDStateLayerStyle(stateLayer: tint, shape: Circle()))
        .accessibilityLabel(label)
    }
}

/// 顶栏文字动作
struct MDTextAction: View {
    var title: String
    var tint: Color = Color.md3Primary
    var action: () -> Void

    init(_ title: String, tint: Color = Color.md3Primary, action: @escaping () -> Void) {
        self.title = title
        self.tint = tint
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(MDType.bodyStrong)
                .foregroundStyle(tint)
                .padding(.horizontal, 12)
                .frame(minHeight: 40)
                .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(MDStateLayerStyle(stateLayer: tint,
                                       shape: RoundedRectangle(cornerRadius: 20,
                                                               style: .continuous)))
    }
}

/// MD3 搜索栏：56 高、全圆角、surface container high 底。
struct MDSearchField: View {
    @Binding var text: String
    var placeholder: String
    var mono: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(Color.md3OnSurfaceVariant)
            TextField(placeholder, text: $text)
                .font(mono ? MDType.mono : MDType.body)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(MDStateLayerStyle(stateLayer: Color.md3OnSurfaceVariant,
                                               shape: Circle()))
                .accessibilityLabel("清除")
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
        .background(Capsule().fill(Color.md3ContainerHigh))
    }
}

/// MD3 filter chip：32 高、8 圆角；选中 secondary container + 勾，未选中只描边。
struct MDChip: View {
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
                Text(title).font(MDType.bodyStrong)
            }
            .foregroundStyle(selected ? Color.md3OnSecondaryContainer
                                      : Color.md3OnSurfaceVariant)
            .padding(.horizontal, 16)
            .frame(minHeight: 32)
            .background(RoundedRectangle(cornerRadius: MDShape.small, style: .continuous)
                .fill(selected ? Color.md3SecondaryContainer : .clear))
            .overlay {
                if !selected {
                    RoundedRectangle(cornerRadius: MDShape.small, style: .continuous)
                        .strokeBorder(Color.md3Outline, lineWidth: 1)
                }
            }
        }
        .buttonStyle(MDStateLayerStyle(stateLayer: selected ? Color.md3OnSecondaryContainer
                                                            : Color.md3OnSurfaceVariant,
                                       shape: RoundedRectangle(cornerRadius: MDShape.small,
                                                               style: .continuous)))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// MD3 primary tabs：文字在左、选中项底部一条 primary 指示线，可横向滚动
struct MDTabRow<Item: Hashable>: View {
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
                                .font(MDType.bodyStrong)
                                .foregroundStyle(active ? Color.md3Primary
                                                        : Color.md3OnSurfaceVariant)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 48)
                            Rectangle()
                                .fill(active ? Color.md3Primary : .clear)
                                .frame(height: 3)
                                .padding(.horizontal, 8)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(MDStateLayerStyle(stateLayer: active ? Color.md3Primary
                                                                     : Color.md3OnSurfaceVariant,
                                                   shape: Rectangle()))
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(.horizontal, 8)
        }
        .background(Color.md3Surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.md3OutlineVariant).frame(height: 1)
        }
    }
}

/// MD3 switch：52×32 轨道，关闭态 16 滑块 + outline，开启态 24 滑块 + primary。
struct MDSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) { isOn.toggle() }
        } label: {
            Capsule()
                .fill(isOn ? Color.md3Primary : Color.md3ContainerHighest)
                .frame(width: 52, height: 32)
                .overlay {
                    if !isOn {
                        Capsule().strokeBorder(Color.md3Outline, lineWidth: 2)
                    }
                }
                .overlay(alignment: isOn ? .trailing : .leading) {
                    Circle()
                        .fill(isOn ? Color.md3OnPrimary : Color.md3Outline)
                        .frame(width: isOn ? 24 : 16, height: isOn ? 24 : 16)
                        .padding(isOn ? 4 : 8)
                }
        }
        .buttonStyle(MDStateLayerStyle(stateLayer: isOn ? Color.md3OnPrimary
                                                       : Color.md3OnSurfaceVariant,
                                       shape: Capsule()))
        // 视觉 52×32，热区按 iOS 的 44pt 撑开
        .frame(height: 44)
        .contentShape(Rectangle())
        .accessibilityLabel("开关")
        .accessibilityValue(isOn ? "开启" : "关闭")
        .accessibilityHint("双击切换")
    }
}

/// MD3 不确定进度条：一条细轨上一段来回走的短条
struct MDIndeterminateBar: View {
    @State private var phase: CGFloat = -0.35
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.md3ContainerHighest)
                Capsule()
                    .fill(Color.md3Primary)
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

/// MD3 slider：4 高轨道、20 圆点，拖动时叠 16% 状态层。
struct MDSlider: View {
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
                    .fill(Color.md3SecondaryContainer)
                    .frame(height: 4)
                Capsule()
                    .fill(Color.md3Primary)
                    .frame(width: max(2, x + handle / 2), height: 4)
                Circle()
                    .fill(Color.md3Primary.opacity(MDState.dragged))
                    .frame(width: halo, height: halo)
                    .offset(x: x - (halo - handle) / 2)
                    .opacity(dragging ? 1 : 0)
                Circle()
                    .fill(Color.md3Primary)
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

/// MD3 图标按钮：tonal 是浅底圆，plain 无底
struct MDIconButton: View {
    enum Style { case plain, tonal, filled }
    var symbol: String
    var size: CGFloat = 44
    var style: Style = .tonal
    var active: Bool = false
    var tint: Color = Color.md3OnSurfaceVariant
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
        .buttonStyle(MDStateLayerStyle(stateLayer: stateLayer, shape: Circle()))
    }

    private var background: Color {
        switch style {
        case .plain: return .clear
        case .tonal: return active ? Color.md3PrimaryContainer : Color.md3SecondaryContainer
        case .filled: return Color.md3Primary
        }
    }

    private var iconColor: Color {
        switch style {
        case .plain: return active ? Color.md3Primary : tint
        case .tonal: return active ? Color.md3OnPrimaryContainer : Color.md3OnSecondaryContainer
        case .filled: return Color.md3OnPrimary
        }
    }

    private var stateLayer: Color {
        switch style {
        case .plain: return tint
        case .tonal: return active ? Color.md3OnPrimaryContainer : Color.md3OnSecondaryContainer
        case .filled: return Color.md3OnPrimary
        }
    }
}

// MARK: - 输入框 / 对话框 / 底部菜单

/// MD3 filled 输入框：容器底 + 顶部浮动标签 + 底部指示线，聚焦时线变粗变 primary
struct MDFilledField: View {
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
                    .font(MDType.labelSmall)
                    .foregroundStyle(focused ? Color.md3Primary : Color.md3OnSurfaceVariant)
                    .padding(.top, 8)
            }
            Group {
                if secure {
                    SecureField(placeholder, text: $text)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .font(mono ? MDType.mono : MDType.body)
            .keyboardType(keyboard)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .focused($focused)
            .foregroundStyle(Color.md3OnSurface)
            .padding(.top, label.isEmpty ? 10 : 2)
            .padding(.bottom, 8)
            Spacer(minLength: 0)
            Rectangle()
                .fill(focused ? Color.md3Primary : Color.md3OnSurfaceVariant)
                .frame(height: focused ? 2 : 1)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
        .background(Color.md3ContainerHighest)
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: MDShape.extraSmall,
                                          topTrailingRadius: MDShape.extraSmall))
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
    }
}

/// dialog 里的一个动作
struct MDDialogAction: Identifiable {
    let id = UUID()
    var title: String
    var destructive: Bool = false
    var action: () -> Void
}

/// dialog 里的可选输入框
struct MDDialogField {
    var placeholder: String
    var text: Binding<String>
}

/// MD3 对话框：28 圆角、surface container high 底、右下角文字按钮
struct MDDialogCard: View {
    var title: String
    var message: String?
    var field: MDDialogField?
    var actions: [MDDialogAction]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(MDType.headline)
                .foregroundStyle(Color.md3OnSurface)
                .accessibilityAddTraits(.isHeader)
            if let message, !message.isEmpty {
                Text(message)
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            }
            if let field {
                MDFilledField(placeholder: field.placeholder, text: field.text)
                    .padding(.top, 18)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                ForEach(actions) { a in
                    Button(action: a.action) {
                        Text(a.title)
                            .font(MDType.bodyStrong)
                            .foregroundStyle(a.destructive ? Color.md3Error : Color.md3Primary)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 40)
                            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                    .buttonStyle(MDStateLayerStyle(
                        stateLayer: a.destructive ? Color.md3Error : Color.md3Primary,
                        shape: RoundedRectangle(cornerRadius: 20, style: .continuous)))
                }
            }
            .padding(.top, 16)
        }
        .padding(24)
        .frame(maxWidth: 340)
        .background(
            RoundedRectangle(cornerRadius: MDShape.extraLarge, style: .continuous)
                .fill(Color.md3ContainerHigh)
                .md3Elevation(MDElevation.level3)
        )
        .padding(.horizontal, 32)
    }
}

/// 底部菜单卡片：一列动作
struct MDMenuCard: View {
    var title: String?
    var items: [MDDialogAction]
    var onSelect: (MDDialogAction) -> Void = { _ in }

    var body: some View {
        VStack(spacing: 0) {
            if let title {
                Text(title)
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 6)
            }
            ForEach(items) { a in
                Button { onSelect(a) } label: {
                    HStack(spacing: 14) {
                        Text(a.title)
                            .font(MDType.body)
                            .foregroundStyle(a.destructive ? Color.md3Error : Color.md3OnSurface)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 56)
                    .contentShape(Rectangle())
                }
                .buttonStyle(MDStateLayerStyle(stateLayer: a.destructive ? Color.md3Error
                                                                         : Color.md3OnSurface,
                                               shape: Rectangle()))
            }
        }
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: MDShape.extraLarge, style: .continuous)
                .fill(Color.md3ContainerLow)
                .md3Elevation(MDElevation.level1)
        )
        .padding(.horizontal, 12)
    }
}

// MARK: - 对话框与菜单的呈现修饰符

private struct MDDialogModifier: ViewModifier {
    var title: String
    var message: String?
    var field: MDDialogField?
    var actions: [MDDialogAction]
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.overlay {
            if isPresented {
                ZStack {
                    Color.md3Scrim
                        .ignoresSafeArea()
                        .onTapGesture { isPresented = false }
                        .accessibilityHidden(true)
                    MDDialogCard(title: title, message: message, field: field, actions: actions)
                        .accessibilityElement(children: .contain)
                        .accessibilityAddTraits(.isModal)
                }
            }
        }
    }
}

private struct MDMenuModifier: ViewModifier {
    var title: String?
    var items: [MDDialogAction]
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.overlay {
            if isPresented {
                ZStack(alignment: .bottom) {
                    Color.md3Scrim
                        .ignoresSafeArea()
                        .onTapGesture { isPresented = false }
                        .accessibilityHidden(true)
                    MDMenuCard(title: title, items: items) { a in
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
    /// MD3 对话框，替代系统 .alert
    func md3Dialog(title: String, message: String? = nil, field: MDDialogField? = nil,
                   isPresented: Binding<Bool>, actions: [MDDialogAction]) -> some View {
        modifier(MDDialogModifier(title: title, message: message, field: field,
                                  actions: actions, isPresented: isPresented))
    }

    /// MD3 底部菜单，替代系统 Menu / confirmationDialog
    func md3Menu(title: String? = nil, isPresented: Binding<Bool>,
                 items: [MDDialogAction]) -> some View {
        modifier(MDMenuModifier(title: title, items: items, isPresented: isPresented))
    }
}
