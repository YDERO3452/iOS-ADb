import SwiftUI
import UIKit

/// Material 3 的排版层级。原生 Android 上就是这几档，不自己另编。
enum MDType {
    static let display = Font.system(size: 26, weight: .regular)
    static let headline = Font.system(size: 22, weight: .medium)
    static let title = Font.system(size: 16, weight: .medium)
    static let body = Font.system(size: 14, weight: .regular)
    static let bodyStrong = Font.system(size: 14, weight: .medium)
    static let label = Font.system(size: 12, weight: .medium)
    static let labelSmall = Font.system(size: 11, weight: .medium)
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
            }
            VStack(spacing: 0) { content }
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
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
                    .font(.system(size: 16))
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .frame(width: 24)
            }
            Text(label)
                .font(MDType.body)
                .foregroundStyle(Color.md3OnSurface)
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
    }
}

/// MD3 分隔线
struct MDDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.md3Outline.opacity(0.18))
            .frame(height: 1)
            .padding(.leading, 16)
    }
}

/// MD3 按钮：filled / tonal / text 三档，高度 40、全圆角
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

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol).font(.system(size: 14, weight: .medium)) }
                Text(title).font(MDType.bodyStrong)
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, 16)
            .frame(height: 40)
            .background {
                if style != .text {
                    RoundedRectangle(cornerRadius: 20, style: .continuous).fill(background)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(PressScaleStyle())
    }

    private var foreground: Color {
        switch style {
        case .filled: return .md3OnPrimary
        case .tonal: return .md3OnSecondaryContainer
        case .text: return .md3Primary
        case .destructive: return .md3Error
        }
    }

    private var background: Color {
        switch style {
        case .filled: return .md3Primary
        case .tonal: return .md3SecondaryContainer
        case .text: return .clear
        case .destructive: return .md3Error.opacity(0.12)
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
        .frame(height: 64)
        .background(Color.md3Surface)
    }
}

/// 按下缩放，模拟 MD3 的 m3 ripple 手感（iOS 没有 ripple）
struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.68 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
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
                    VStack(spacing: 2) {
                        Image(systemName: symbol(item))
                            .font(.system(size: 19, weight: active ? .semibold : .regular))
                            .frame(width: 56, height: 28)
                            .background(
                                Capsule().fill(active ? Color.md3PrimaryContainer : .clear)
                            )
                            .foregroundStyle(active ? Color.md3Primary : Color.md3OnSurfaceVariant)
                        Text(title(item))
                            .font(MDType.labelSmall)
                            .foregroundStyle(active ? Color.md3OnSurface : Color.md3OnSurfaceVariant)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.bottom, 2)
        .background(
            Color.md3Surface
                .overlay(alignment: .top) {
                    Rectangle().fill(Color.md3Outline.opacity(0.15)).frame(height: 1)
                }
                .ignoresSafeArea(edges: .bottom)
        )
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
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle())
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
                .frame(height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleStyle())
    }
}

/// MD3 搜索栏：圆角 28、容器色底、左侧放大镜
struct MDSearchField: View {
    @Binding var text: String
    var placeholder: String
    var mono: Bool = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(Color.md3OnSurfaceVariant)
            TextField(placeholder, text: $text)
                .font(mono ? .system(size: 13, design: .monospaced) : MDType.body)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(RoundedRectangle(cornerRadius: 24, style: .continuous)
            .fill(Color.md3ContainerHigh))
    }
}

/// MD3 filter chip：选中变 primary container
struct MDChip: View {
    var title: String
    var selected: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if selected {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold))
                }
                Text(title).font(MDType.label)
            }
            .foregroundStyle(selected ? Color.md3OnPrimaryContainer : Color.md3OnSurfaceVariant)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? Color.md3PrimaryContainer : Color.md3ContainerHigh))
            .overlay {
                if !selected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.md3Outline.opacity(0.5), lineWidth: 1)
                }
            }
        }
        .buttonStyle(PressScaleStyle())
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
                                .font(.system(size: 14, weight: active ? .semibold : .regular))
                                .foregroundStyle(active ? Color.md3OnSurface : Color.md3OnSurfaceVariant)
                                .padding(.horizontal, 14)
                                .frame(height: 46)
                            Rectangle()
                                .fill(active ? Color.md3Primary : .clear)
                                .frame(height: 2)
                                .padding(.horizontal, 8)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
        }
        .background(Color.md3Surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.md3Outline.opacity(0.15)).frame(height: 1)
        }
    }
}

/// MD3 switch：轨道 + 滑块，尺寸和 Material 一致
struct MDSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) { isOn.toggle() }
        } label: {
            Capsule()
                .fill(isOn ? Color.md3Primary : Color.md3Outline.opacity(0.38))
                .frame(width: 46, height: 26)
                .overlay(alignment: isOn ? .trailing : .leading) {
                    Circle()
                        .fill(isOn ? Color.md3OnPrimary : Color.md3ContainerLow)
                        .frame(width: 20, height: 20)
                        .padding(3)
                }
        }
        .buttonStyle(.plain)
        // 视觉只有 46×26，热区必须撑到 44pt，否则点开关经常点不中
        .frame(height: 44)
        .contentShape(Rectangle())
        .accessibilityLabel(isOn ? "已开启" : "已关闭")
    }
}

/// MD3 不确定进度条：一条细轨上一段来回走的短条
struct MDIndeterminateBar: View {
    @State private var phase: CGFloat = -0.35
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.md3Outline.opacity(0.24))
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

/// MD3 滑杆：细轨 + 圆点，用在进度和音量上，不用系统 Slider
struct MDSlider: View {
    @Binding var value: Double
    var onEditingChanged: (Bool) -> Void = { _ in }
    @State private var dragging = false

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let clamped = min(max(value, 0), 1)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.md3Outline.opacity(0.24))
                    .frame(height: 4)
                Capsule()
                    .fill(Color.md3Primary)
                    .frame(width: max(2, w * clamped), height: 4)
                Circle()
                    .fill(Color.md3Primary)
                    .frame(width: dragging ? 18 : 14, height: dragging ? 18 : 14)
                    .offset(x: clamped * (w - 14))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        if !dragging {
                            dragging = true
                            onEditingChanged(true)
                        }
                        value = min(max(g.location.x / w, 0), 1)
                    }
                    .onEnded { _ in
                        dragging = false
                        onEditingChanged(false)
                    }
            )
        }
        .frame(height: 28)
        .accessibilityLabel("进度")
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
                .font(.system(size: size * 0.38, weight: .medium))
                .foregroundStyle(active ? Color.md3Primary : tint)
                .frame(width: size, height: size)
                .background {
                    Circle()
                        .fill(background)
                }
        }
        .buttonStyle(PressScaleStyle())
    }

    private var background: Color {
        switch style {
        case .plain: return .clear
        case .tonal:
            if active { return Color.md3PrimaryContainer }
            return Color.md3ContainerHigh
        case .filled: return Color.md3PrimaryContainer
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
            .font(mono ? .system(size: 13, design: .monospaced) : MDType.body)
            .keyboardType(keyboard)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .focused($focused)
            .foregroundStyle(Color.md3OnSurface)
            .padding(.top, label.isEmpty ? 10 : 2)
            .padding(.bottom, 8)
            Rectangle()
                .fill(focused ? Color.md3Primary : Color.md3Outline.opacity(0.6))
                .frame(height: focused ? 2 : 1)
        }
        .padding(.horizontal, 16)
        .background(Color.md3ContainerHigh)
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 4, topTrailingRadius: 4))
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
            HStack(spacing: 2) {
                Spacer(minLength: 0)
                ForEach(actions) { a in
                    Button(action: a.action) {
                        Text(a.title)
                            .font(MDType.bodyStrong)
                            .foregroundStyle(a.destructive ? Color.md3Error : Color.md3Primary)
                            .padding(.horizontal, 14)
                            .frame(height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleStyle())
                }
            }
            .padding(.top, 16)
        }
        .padding(24)
        .frame(maxWidth: 340)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Color.md3ContainerHigh)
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
                    .padding(.horizontal, 20)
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
                    .padding(.horizontal, 20)
                    .frame(height: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
            }
        }
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Color.md3ContainerLow)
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
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                        .onTapGesture { isPresented = false }
                    MDDialogCard(title: title, message: message, field: field, actions: actions)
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
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                        .onTapGesture { isPresented = false }
                    MDMenuCard(title: title, items: items) { a in
                        isPresented = false
                        a.action()
                    }
                        .padding(.bottom, 16)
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
