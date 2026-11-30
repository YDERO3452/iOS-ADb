import SwiftUI
import UIKit
@preconcurrency import ScrcpyBridge

/// scrcpy-mobile 的 ADB / server / 解码 / 触控实现原样复用。
/// 这里只负责把它的 SDL 画面接入 Adb Toolkit，并盖一层 MD3 退出与导航按钮。
@MainActor
final class MirrorSession: ObservableObject {
    @Published var message = "正在启动镜像…"
    @Published var failed = false
    @Published var ended = false

    private let client = ScrcpyADBClient()
    private var observer: NSObjectProtocol?
    private var overlay: MirrorOverlayController?
    private weak var adb: AdbModel?
    private weak var previousWindow: UIWindow?
    private weak var mirrorWindow: UIWindow?
    /// 控制按钮独立顶层窗口：不依赖 SDL 窗口或 SwiftUI 窗口谁在前，永远浮在最上面。
    private var overlayWindow: UIWindow?
    /// 兼容触摸：直接走 ADB input tap/swipe，不依赖 scrcpy 控制流。
    /// 任一通道生效即可用，用户不必为「哪条链路坏了」反复出包试。
    private var compatTouch = false
    private var gestureStart: CGPoint = .zero
    private var gestureStartTime: CFTimeInterval = 0
    private var arguments: [String: Any] = [:]
    private var attempt = 0
    private var retryTask: Task<Void, Never>?
    private var raiseTask: Task<Void, Never>?
    private var stopped = false
    /// 镜像停止后通知 SwiftUI 层收起镜像页
    var onExit: (() -> Void)?

    func start(adb: AdbModel) {
        guard self.adb == nil, let host = adb.connectedHost else { return }
        self.adb = adb
        previousWindow = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first

        observer = NotificationCenter.default.addObserver(
            forName: NSNotification.Name(ScrcpyStatusUpdatedNotificationName),
            object: nil, queue: .main
        ) { [weak self] notice in
            let raw = (notice.userInfo?["status"] as? NSNumber)?.intValue ?? -1
            let text = notice.userInfo?["message"] as? String
            Task { @MainActor in self?.update(status: raw, text: text) }
        }

        do {
            try adb.prepareMirrorIdentity()
        } catch {
            failed = true
            message = "镜像密钥准备失败：\(error.localizedDescription)"
            return
        }

        let arguments: [String: Any] = [
            "deviceType": "adb",
            "hostReal": host,
            "port": String(adb.connectedPort),
            "adbOptions": [
                "enableAudio": false,
                "enableHardwareDecoding": true,
                "enableClipboardSync": true,
                "maxScreenSize": "1080",
                "bitRate": "4M",
                "maxFPS": "30",
                "followRemoteOrientation": false,
            ],
        ]
        self.arguments = arguments
        launch()
        startRaisingWindow()
        Task { [weak self] in await self?.adb?.refreshScreenGeometry() }
    }

    /// SDL 窗口创建与状态通知不在同一时序上；用短轮询确保窗口被提到最前，
    /// 并且只挂一次控件。避免出现「已连接但黑屏」。
    private func startRaisingWindow() {
        raiseTask?.cancel()
        raiseTask = Task { [weak self] in
            for _ in 0..<80 {
                guard !Task.isCancelled else { return }
                let attached = await MainActor.run { self?.raiseMirrorWindow() ?? false }
                if attached { return }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    private var foregroundScene: UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
    }

    /// 返回 true 表示「画面与按钮都在最前面」；视频层换了宿主就把触摸目标跟着换。
    /// 上游 scrcpy-mobile 能显示、能触摸，是因为 SDL 窗口就是 App 的主窗口。
    /// 这里照同一结构：把 SDL 窗口提为唯一活动窗口，SwiftUI 窗口先藏起来，
    /// 否则画面、按钮、触摸都会被压在它后面。
    private func raiseMirrorWindow() -> Bool {
        if let window = ScrcpyADBClient.activeSDLWindow() {
            window.windowScene = foregroundScene ?? window.windowScene
            window.windowLevel = .normal
            window.isHidden = false
            window.makeKeyAndVisible()
            mirrorWindow = window
            if previousWindow !== window { previousWindow?.isHidden = true }
        }
        showOverlay()
        return overlay != nil
    }

    private func launch() {
        guard !arguments.isEmpty else { return }
        // adb-mobile 首次初始化要启动本地通道并执行 adb devices；
        // 放在主线程会卡住 UI，慢设备上会被看门狗杀掉。SDL 会自行切回主线程。
        DispatchQueue.global(qos: .userInitiated).async { [client, arguments] in
            client.start(withArguments: arguments) { _, _ in }
        }
    }

    private func update(status: Int, text: String?) {
        switch status {
        case 0: // disconnected
            message = "镜像已断开"
            ended = true
            removeOverlay()
        case 5: // connecting failed
            removeOverlay()
            // 本地 ADB server 第一次启动后偶尔赶不上首条 connect，自动补两次
            if attempt < 2, adb?.connectedHost != nil {
                attempt += 1
                failed = false
                message = "镜像通道未就绪，正在重试（\(attempt)/2）…"
                retryTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard !Task.isCancelled else { return }
                    await MainActor.run { self?.launch() }
                }
                return
            }
            failed = true
            if let text, text.localizedCaseInsensitiveContains("unauthorized") {
                message = "镜像通道未授权，请在安卓设备上允许调试"
            } else {
                let host = adb?.connectedHost ?? "设备"
                let port = adb?.connectedPort ?? 5555
                message = "镜像通道连接失败：\(host):\(port)\n主 ADB 已连接，可返回后重试"
            }
        case 3: // SDL window created：此时就切窗口，别等首帧落到 SwiftUI 上
            showOverlay()
        case 7: // SDL window appeared
            failed = false
            message = ""
            showOverlay()
        default:
            if let text, !text.isEmpty { message = text }
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        retryTask?.cancel()
        raiseTask?.cancel()
        raiseTask = nil
        retryTask = nil
        client.disconnect()
        removeOverlay()
        mirrorWindow?.isHidden = true
        previousWindow?.isHidden = false
        previousWindow?.makeKeyAndVisible()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        onExit?()
    }

    private func showOverlay() {
        if overlay != nil {
            overlayWindow?.isHidden = false
            return
        }
        let controller = MirrorOverlayController()
        controller.onClose = { [weak self] in self?.stop() }
        controller.onKey = { [weak self] code in self?.client.sendNavigationKey(code) }
        controller.onKeyboard = { ScrcpyADBClient.toggleScreenKeyboard() }

        // 照上游 ScrcpyMenuView 的 [window addSubview:self]：控件直接加在 SDL 窗口上，
        // 不做第二层窗口，避免按钮跑到看不见的那一层。
        guard let window = ScrcpyADBClient.activeSDLWindow() else { return }
        window.windowScene = foregroundScene ?? window.windowScene
        window.windowLevel = .normal
        window.isHidden = false
        window.makeKeyAndVisible()
        mirrorWindow = window
        if previousWindow !== window { previousWindow?.isHidden = true }

        controller.view.frame = window.bounds
        controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controller.loadViewIfNeeded()
        controller.onToggleCompat = { [weak self] in self?.toggleCompatTouch() }
        controller.passThrough.onGesture = { [weak self] phase, point in
            self?.handleGesture(phase: phase, point: point)
        }
        window.addSubview(controller.view)

        overlayWindow = nil
        overlay = controller
    }

    private func toggleCompatTouch() {
        compatTouch.toggle()
        overlay?.setCompat(compatTouch)
    }

    /// phase: 0=按下 1=移动 2=抬起/取消；point 为 0~1 归一化坐标
    private func handleGesture(phase: Int, point: CGPoint) {
        overlay?.collapseSideBar()
        if compatTouch {
            // 兼容通道：ADB input tap / swipe，设备端一定接受
            switch phase {
            case 0:
                gestureStart = point
                gestureStartTime = CACurrentMediaTime()
            case 1:
                break
            case 2:
                let start = gestureStart
                let duration = CACurrentMediaTime() - gestureStartTime
                let distance = hypot(point.x - start.x, point.y - start.y)
                Task { [adb] in
                    guard let adb else { return }
                    if distance < 0.015, duration < 0.6 {
                        await adb.tap(normalized: point)
                    } else {
                        await adb.swipe(normalized: start, to: point)
                    }
                }
            default: break
            }
            return
        }
        // 实时通道：合成 SDL 触摸事件交给 scrcpy，单指固定 pointerId=1
        let finger: Int64 = 1
        let pressure: Float = phase == 2 ? 0 : 1
        ScrcpyADBClient.injectTouchAction(Int(phase), fingerID: finger, x: Float(point.x), y: Float(point.y), pressure: pressure)
    }

    private func removeOverlay() {
        overlayWindow?.isHidden = true
        overlayWindow = nil
        overlay = nil
    }
}

/// 触摸不再依赖「哪个窗口在最前」：在 iOS 侧归一化成 0~1 坐标，
/// 直接合成 SDL 触摸事件交给 scrcpy（与上游推按键事件同一机制）。
/// 不能靠转发 UIEvent：SDL 内部用 touchesForView: 取触摸，跨窗口事件里是空集。
private final class MirrorPassThroughView: UIView {
    /// phase: 0=按下 1=移动 2=抬起/取消；point 为 0~1 归一化坐标
    var onGesture: ((Int, CGPoint) -> Void)?
    /// 只有兼容模式才截住空白区域；实时模式让触摸落到 SDL 视图，由 SDL 自己产生触摸事件。
    var interceptAll = false

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if hit === self { return interceptAll ? self : nil }
        return hit
    }

    private func report(_ phase: Int, _ touches: Set<UITouch>) {
        guard bounds.width > 0, bounds.height > 0, let touch = touches.first else { return }
        let p = touch.location(in: self)
        // 画面已经让出状态栏和底部导航栏并做了 aspect-fit，归一化必须按视频实际占的矩形，
        // 按整屏算会让点击整体往左上偏；落在黑边上的触摸直接丢掉，不发给设备。
        let rect = ScrcpyADBClient.videoDisplayRect()
        guard rect.width > 1, rect.height > 1 else {
            onGesture?(phase, CGPoint(x: p.x / bounds.width, y: p.y / bounds.height))
            return
        }
        let nx = (p.x - rect.minX) / rect.width
        let ny = (p.y - rect.minY) / rect.height
        guard nx >= -0.02, nx <= 1.02, ny >= -0.02, ny <= 1.02 else { return }
        onGesture?(phase, CGPoint(x: min(max(nx, 0), 1), y: min(max(ny, 0), 1)))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { report(0, touches) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { report(1, touches) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { report(2, touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { report(2, touches) }
}

/// 给 UIButton.Configuration 提供确定的固有尺寸，避免底栏只有容器高度、按钮内容为零高。
private final class MirrorCapsuleButton: UIButton {
    /// MD3 state layer：按下压暗并轻微缩放，替代系统的整体淡出
    override var isHighlighted: Bool {
        didSet {
            let on = isHighlighted
            UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState]) {
                self.alpha = on ? 0.68 : 1
                self.transform = on ? CGAffineTransform(scaleX: 0.97, y: 0.97) : .identity
            }
        }
    }

    override var intrinsicContentSize: CGSize {
        let measured = super.intrinsicContentSize
        let width = measured.width.isFinite && measured.width > 0 ? measured.width : 82
        let height = measured.height.isFinite && measured.height > 0 ? measured.height : 40
        return CGSize(width: width, height: height)
    }
}

private final class MirrorOverlayController: UIViewController {
    var onClose: (() -> Void)?
    var onKey: ((Int) -> Void)?
    var onKeyboard: (() -> Void)?
    var onToggleCompat: (() -> Void)?

    private var compatButton: MirrorCapsuleButton?
    private var sideBarView: UIStackView?
    private var handleView: MirrorCapsuleButton?
    private var barOpen = false

    private var passThroughView: MirrorPassThroughView!
    var passThrough: MirrorPassThroughView {
        loadViewIfNeeded()
        return passThroughView
    }

    override func loadView() {
        let view = MirrorPassThroughView()
        passThroughView = view
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        // 安卓原生导航键的样子：纯图标、无文字、贴右侧边缘竖排，平时淡隐
        let close = makeNavButton(symbol: "xmark")
        let back = makeNavButton(symbol: "chevron.left")
        let home = makeNavButton(symbol: "circle")
        let recent = makeNavButton(symbol: "square")

        close.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        back.addAction(UIAction { [weak self] _ in self?.onKey?(4) }, for: .touchUpInside)
        home.addAction(UIAction { [weak self] _ in self?.onKey?(3) }, for: .touchUpInside)
        recent.addAction(UIAction { [weak self] _ in self?.onKey?(187) }, for: .touchUpInside)

        let sideBar = UIStackView(arrangedSubviews: [close, back, home, recent])
        sideBar.axis = .vertical
        sideBar.distribution = .fillEqually
        sideBar.spacing = 6
        sideBarView = sideBar
        view.addSubview(sideBar)
        sideBar.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            sideBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -5),
            sideBar.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            sideBar.widthAnchor.constraint(equalToConstant: 42),
            sideBar.heightAnchor.constraint(equalToConstant: 186),
        ])

        // 收起态只留一个贴边小把手，点它才把侧栏滑出来
        let handle = makeHandle()
        handle.addAction(UIAction { [weak self] _ in self?.setBarOpen(true) }, for: .touchUpInside)
        view.addSubview(handle)
        handle.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            handle.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
            handle.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            handle.widthAnchor.constraint(equalToConstant: 30),
            handle.heightAnchor.constraint(equalToConstant: 48),
        ])
        handleView = handle

        setBarOpen(false, animated: false)
    }

    /// 侧栏展开状态：收起时整条平移出屏幕并淡掉，只露出把手
    func setBarOpen(_ open: Bool, animated: Bool = true) {
        barOpen = open
        let changes = {
            self.sideBarView?.transform = open ? .identity : CGAffineTransform(translationX: 52, y: 0)
            self.sideBarView?.alpha = open ? 1 : 0
            self.handleView?.alpha = open ? 0 : 1
        }
        if animated {
            UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut], animations: changes)
        } else {
            changes()
        }
    }

    /// 手指落到画面上时自动收起，不再盖着内容
    func collapseSideBar() {
        guard barOpen else { return }
        setBarOpen(false)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // 布局完成后才拿得到真实安全区，这里把视频层重新对齐一次，
        // 保证画面显示的位置和触摸换算用的矩形始终是同一个
        ScrcpyADBClient.syncVideoLayerFrame()
    }

    func setCompat(_ on: Bool) {
        passThroughView?.interceptAll = on
        guard let button = compatButton else { return }
        button.configuration?.baseForegroundColor = on ? UIColor(Color.md3Primary) : UIColor(Color.md3OnSurfaceVariant)
        button.accessibilityValue = on ? "已开启" : "已关闭"
    }

    /// 侧栏把手：贴右边缘的窄条，收起态唯一露出的控件
    private func makeHandle() -> MirrorCapsuleButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: "chevron.left",
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        config.baseForegroundColor = .white
        config.contentInsets = .zero
        let button = MirrorCapsuleButton(configuration: config)
        button.backgroundColor = UIColor(white: 0.08, alpha: 0.38)
        button.layer.cornerRadius = 12
        button.clipsToBounds = true
        button.accessibilityLabel = "展开导航"
        return button
    }

    /// 退出键：36pt 实色圆，不透明
    private func makeCircleButton(symbol: String) -> MirrorCapsuleButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol,
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        config.baseForegroundColor = UIColor(Color.md3OnSurface)
        config.contentInsets = .zero
        let button = MirrorCapsuleButton(configuration: config)
        button.backgroundColor = UIColor(Color.md3Surface)
        button.layer.cornerRadius = 18
        button.clipsToBounds = true
        button.accessibilityLabel = "关闭"
        return button
    }

    /// 导航键：安卓三键的样子，纯图标、无文字，半透明深底，按下走 state layer
    private func makeNavButton(symbol: String) -> MirrorCapsuleButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol,
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular))
        config.baseForegroundColor = .white
        config.contentInsets = .zero
        let button = MirrorCapsuleButton(configuration: config)
        button.backgroundColor = UIColor(white: 0.08, alpha: 0.42)
        button.layer.cornerRadius = 12
        button.clipsToBounds = true
        return button
    }
}

/// 镜像页：真实画面在 SDL 窗口里满屏显示，这一层只负责启动、失败提示和退出。
struct MirrorView: View {
    @ObservedObject var adb: AdbModel
    @StateObject private var session = MirrorSession()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if !session.message.isEmpty {
                VStack(spacing: 20) {
                    if session.failed {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(Color.md3Error)
                        Text(session.message)
                            .font(MDType.body)
                            .foregroundStyle(Color.md3OnSurface)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                        MDButton(title: "返回", symbol: "chevron.left", style: .tonal) { close() }
                    } else {
                        ProgressView()
                            .tint(Color.md3OnSurface)
                        Text(session.message)
                            .font(MDType.body)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    }
                }
            }
        }
        .statusBarHidden(true)
        .onAppear {
            session.onExit = { dismiss() }
            session.start(adb: adb)
        }
        .onDisappear { session.stop() }
    }

    private func close() {
        session.stop()
        dismiss()
    }
}
