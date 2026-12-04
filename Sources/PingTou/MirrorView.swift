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
    private var orientationObserver: NSObjectProtocol?
    private var overlay: MirrorOverlayController?
    private weak var adb: AdbModel?
    private weak var previousWindow: UIWindow?
    private weak var mirrorWindow: UIWindow?
    /// 控制按钮独立顶层窗口：不依赖 SDL 窗口或 SwiftUI 窗口谁在前，永远浮在最上面。
    private var overlayWindow: UIWindow?
    /// 兼容触摸：直接走 ADB input tap/swipe，不依赖 scrcpy 控制流。
    /// 任一通道生效即可用，用户不必为「哪条链路坏了」反复出包试。
    /// 兼容触摸选的是用户的习惯，退出镜像重进不该悄悄重置回实时模式
    private var compatTouch = UserDefaults.standard.bool(forKey: "mirror.compatTouch")
    private var screenOff = false
    /// 镜像前设备媒体音量原值，退出时写回
    private var savedDeviceVolume: String?
    private var mutedByKeyEvent = false
    private var gestureStart: CGPoint = .zero
    /// 边缘侧滑返回的追踪状态
    private var edgeStart: CGPoint?
    private var edgeBackFired = false
    /// 边缘触摸的 DOWN 是否已经注入：判定前先不发给设备，
    /// 否则 App 会先收到一次边缘按下，可能误触边缘按钮
    private var edgeDownSent = false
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
        muteDeviceAudio()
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

        ResetScrcpyOrientationTracking()

        // 远端横竖变化：底层按帧宽高判定后广播，这里把 iPhone 界面一起转过去
        orientationObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name("ScrcpyRemoteOrientationChangedNotification"),
            object: nil, queue: .main
        ) { [weak self] notice in
            let landscape = (notice.userInfo?["isLandscape"] as? NSNumber)?.boolValue ?? false
            Task { @MainActor in self?.applyOrientation(landscape: landscape) }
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
                "enableAudio": true,
                "enableHardwareDecoding": true,
                "enableClipboardSync": true,
                "followRemoteOrientation": true,
            ].merging(MirrorQualitySettings.shared.scrcpyOptions) { _, new in new },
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
                // 非默认编码器连不上时，十有八九是设备没有这个硬编，别让人去查通道
                let codec = MirrorQualitySettings.shared.codec
                let codecHint = codec == "h264" ? ""
                    : "\n当前编码器 \(MirrorQualitySettings.shared.codecLabel) 可能不被设备支持，换回 H.264 再试"
                message = "镜像通道连接失败：\(host):\(port)\n主 ADB 已连接，可返回后重试\(codecHint)"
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
        // 先把设备音量还回去：断开后设备要能正常外放
        restoreDeviceAudio()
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
        if let orientationObserver { NotificationCenter.default.removeObserver(orientationObserver) }
        orientationObserver = nil
        // 不清掉上次的宽高，下次首帧会被当成「方向没变」而不发通知
        ResetScrcpyOrientationTracking()
        restorePortrait()
        onExit?()
    }

    /// 镜像期间把设备媒体音量压到 0：scrcpy 抓的是输出混音，设备扬声器照常在放，
    /// 不压就是两边一起响。原值记下来，退出镜像时写回，所以断开后设备恢复正常。
    private func muteDeviceAudio() {
        guard let client = adb?.client else { return }
        Task { [weak self] in
            let raw = (try? await client.shell("settings get system volume_music"))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let value = Int(raw), value > 0, !Task.isCancelled else { return }
            await MainActor.run { self?.savedDeviceVolume = String(value) }
            _ = try? await client.shell("settings put system volume_music 0")
            let now = (try? await client.shell("settings get system volume_music"))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if Int(now) != 0 {
                // 少数 ROM 的 settings 不会落到 AudioService，用静音键兜底
                _ = try? await client.shell("input keyevent 164")
                await MainActor.run { self?.mutedByKeyEvent = true }
            }
        }
    }

    private func restoreDeviceAudio() {
        guard let client = adb?.client else { return }
        let saved = savedDeviceVolume
        let byKey = mutedByKeyEvent
        savedDeviceVolume = nil
        mutedByKeyEvent = false
        Task {
            if let saved {
                _ = try? await client.shell("settings put system volume_music \(saved)")
            }
            if byKey {
                // 用静音键静下去的，再按一次解除
                _ = try? await client.shell("input keyevent 164")
            }
        }
    }

    /// 远端横屏就把界面转横，竖屏转回竖屏；画面铺满后重新对齐视频层
    private func applyOrientation(landscape: Bool) {
        // 兼容触摸的点按坐标要按当前显示方向换算，镜像这里已经知道横竖，
        // 直接告诉 AdbModel，省掉点击前那次 dumpsys 查询
        let rotation = landscape ? 1 : 0
        if let adb, adb.deviceRotation != rotation { adb.deviceRotation = rotation }
        let mask: UIInterfaceOrientationMask = landscape ? .landscape : .portrait
        OrientationStore.shared.set(mask)
        guard let scene = mirrorWindow?.windowScene
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        scene.applyOrientationMask(mask)
        // 旋转动画结束后视频层 frame 才稳定，再同步一次触摸与显示
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            ScrcpyADBClient.syncVideoLayerFrame()
        }
    }

    private func restorePortrait() {
        OrientationStore.shared.set(.portrait)
        guard let scene = mirrorWindow?.windowScene
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        scene.applyOrientationMask(.portrait)
    }

    private func showOverlay() {
        if overlay != nil {
            overlayWindow?.isHidden = false
            return
        }
        let controller = MirrorOverlayController()
        controller.onClose = { [weak self] in self?.stop() }
        controller.onBack = { [weak self] in self?.sendNavKey(4) }
        controller.onKey = { [weak self] code in self?.sendNavKey(code) }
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
        // 恢复上次的兼容开关状态，图标颜色一起同步
        controller.setCompat(compatTouch)
        controller.onPower = { [weak self] in self?.toggleScreenOff() }
        controller.onClipboard = {
            // 手动兜底：iOS 从其它 App 复制时系统通知有时不触发
            ScrcpyADBClient.pushClipboardToDevice()
        }
        controller.passThrough.onGesture = { [weak self] phase, point in
            self?.handleGesture(phase: phase, point: point)
        }
        controller.passThrough.onTouchScreen = { [weak self] in
            self?.overlay?.collapseSideBar()
        }
        window.addSubview(controller.view)

        overlayWindow = nil
        overlay = controller
    }

    /// 息屏：走 scrcpy 的 SET_SCREEN_POWER_MODE —— 关的是显示电源，系统照常跑，
    /// 镜像和触摸都还在，这是 scrcpy 官方 `--turn-screen-off` 的做法。
    /// 兼容通道没有 control socket，退回按键：223=SLEEP 是真睡，224 才是 WAKEUP。
    /// 原来写 26=POWER，那只是锁屏：黑底、状态栏还在、触摸被锁屏吞掉，就是"假休眠"。
    func toggleScreenOff() {
        screenOff.toggle()
        let wantsOff = screenOff
        Task { [weak self] in
            guard let self, let adb = self.adb else { return }
            if ScrcpyControlReady() {
                ScrcpySetDeviceScreenOff(wantsOff)
            } else {
                _ = try? await adb.client?.shell("input keyevent \(wantsOff ? "223" : "224")")
                if !wantsOff {
                    // 睡下去可能带着锁屏回来，顺手解掉，否则唤醒后仍然点不动
                    _ = try? await adb.client?.shell("wm dismiss-keyguard")
                }
            }
            await MainActor.run { self.overlay?.setScreenOff(wantsOff) }
        }
    }

    private func toggleCompatTouch() {
        // 从实时切走前，把当前按在画面上的手指补一个抬起事件；
        // 否则设备端会停在按下状态，表现为拖拽残留或长按误触
        if !compatTouch {
            ScrcpyADBClient.injectTouchAction(2, fingerID: 1,
                                              x: Float(gestureStart.x), y: Float(gestureStart.y),
                                              pressure: 0)
        }
        compatTouch.toggle()
        UserDefaults.standard.set(compatTouch, forKey: "mirror.compatTouch")
        overlay?.setCompat(compatTouch)
    }

    /// phase: 0=按下 1=移动 2=抬起/取消；point 为 0~1 归一化坐标
    private func handleGesture(phase: Int, point: CGPoint) {
        if compatTouch {
            if trackEdgeBack(phase: phase, point: point) { return }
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
        // 实时通道：边缘触摸先不注入，等判定完是不是「侧滑返回」再说；
        // 非边缘触摸根本不会走到这里（hitTest 已经让给 SDL）
        if edgeStart != nil || (phase == 0 && isEdgePoint(point)) {
            handleEdgeTouch(phase: phase, point: point)
            return
        }
        // 实时通道：合成 SDL 触摸事件交给 scrcpy，单指固定 pointerId=1
        let finger: Int64 = 1
        let pressure: Float = phase == 2 ? 0 : 1
        ScrcpyADBClient.injectTouchAction(Int(phase), fingerID: finger, x: Float(point.x), y: Float(point.y), pressure: pressure)
    }

    /// SDL 的 Ctrl+B 快捷键要求窗口拿到键盘焦点，iOS 上这个焦点经常是 nil，
    /// sendNavigationKey 于是直接 return，按钮点了没有任何反应。
    /// ADB shell 这条不依赖焦点，一定能到设备；只有 ADB 掉线才退回 SDL 通道。
    private func sendNavKey(_ code: Int) {
        guard let adbClient = adb?.client else {
            client.sendNavigationKey(code)
            return
        }
        Task { [weak self] in
            do {
                _ = try await adbClient.shell("input keyevent \(code)")
            } catch {
                // 主 ADB 连接断了也要有退路，不能点了没反应
                await MainActor.run { self?.client.sendNavigationKey(code) }
            }
        }
    }

    /// 侧滑返回：Android 的手势导航（EdgeBackGestureHandler）会丢弃注入类触摸事件，
    /// scrcpy 桌面版从边缘滑同样触发不了返回。所以在 iPhone 侧把「边缘起手 + 横向内滑」
    /// 识别出来，直接发 KEYCODE_BACK，不再把这段触摸继续喂给设备。
    /// 返回 true 表示本次触摸已被消费。
    private func trackEdgeBack(phase: Int, point: CGPoint) -> Bool {
        let zone: CGFloat = 0.05
        switch phase {
        case 0:
            edgeBackFired = false
            edgeStart = (point.x <= zone || point.x >= 1 - zone) ? point : nil
            return false
        case 1:
            guard let start = edgeStart else { return false }
            if edgeBackFired { return true }
            let dx = point.x - start.x
            let dy = point.y - start.y
            guard abs(dx) >= 0.10, abs(dx) > abs(dy) * 1.8 else { return false }
            // 方向必须是「从边缘往里」，向外滑（离开画面）不算
            if start.x <= zone, dx <= 0 { return false }
            if start.x >= 1 - zone, dx >= 0 { return false }
            edgeBackFired = true
            // 实时通道已经发过 DOWN，补一个 UP 把这次触摸收干净
            if !compatTouch {
                ScrcpyADBClient.injectTouchAction(2, fingerID: 1,
                                                  x: Float(point.x), y: Float(point.y),
                                                  pressure: 0)
            }
            sendNavKey(4)
            return true
        case 2:
            edgeStart = nil
            if edgeBackFired { edgeBackFired = false; return true }
            return false
        default:
            return false
        }
    }

    private func isEdgePoint(_ point: CGPoint) -> Bool {
        point.x <= 0.05 || point.x >= 0.95
    }

    /// 实时模式下的边缘触摸：判定为侧滑返回就只发 BACK，否则按普通触摸补发 DOWN/MOVE/UP
    private func handleEdgeTouch(phase: Int, point: CGPoint) {
        switch phase {
        case 0:
            edgeStart = point
            edgeBackFired = false
            edgeDownSent = false
        case 1:
            guard let start = edgeStart else { return }
            if edgeBackFired { return }
            let dx = point.x - start.x
            let dy = point.y - start.y
            // 只有「从边缘往里」才算返回；向外滑是普通拖动，要继续按触摸转发
            let inward = (start.x <= 0.05 && dx > 0) || (start.x >= 0.95 && dx < 0)
            if inward, abs(dx) >= 0.10, abs(dx) > abs(dy) * 1.8 {
                edgeBackFired = true
                if edgeDownSent {
                    ScrcpyADBClient.injectTouchAction(2, fingerID: 1, x: Float(point.x), y: Float(point.y), pressure: 0)
                    edgeDownSent = false
                }
                sendNavKey(4)
                return
            }
            if !edgeDownSent {
                ScrcpyADBClient.injectTouchAction(0, fingerID: 1, x: Float(start.x), y: Float(start.y), pressure: 1)
                edgeDownSent = true
            }
            ScrcpyADBClient.injectTouchAction(1, fingerID: 1, x: Float(point.x), y: Float(point.y), pressure: 1)
        case 2:
            defer { edgeStart = nil; edgeBackFired = false; edgeDownSent = false }
            guard let start = edgeStart, !edgeBackFired else { return }
            if !edgeDownSent {
                // 边缘轻点：补一组完整的按下/抬起，别让这次触摸凭空消失
                ScrcpyADBClient.injectTouchAction(0, fingerID: 1, x: Float(start.x), y: Float(start.y), pressure: 1)
            }
            ScrcpyADBClient.injectTouchAction(2, fingerID: 1, x: Float(point.x), y: Float(point.y), pressure: 0)
        default:
            break
        }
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
    /// 触摸落到画面上时的回调（无论最终由谁处理），用来收起浮层
    var onTouchScreen: (() -> Void)?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        // 只要手指落在画面区域（不是落在面板或把手上），就收起浮层。
        // 放在 hitTest 里是因为实时模式下触摸会直接交给 SDL 视图，
        // touchesBegan 不会回到这里，靠它收不到。
        if hit == nil || hit === self { onTouchScreen?() }
        if hit === self {
            if interceptAll { return self }
            // 实时模式平时把触摸让给 SDL，只有贴边的一小条自己接管：
            // 这一条专门用来识别「侧滑返回」，否则安卓手势导航收不到
            if bounds.width > 1, point.x <= 18 || point.x >= bounds.width - 18 { return self }
            return nil
        }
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
        var nx = (p.x - rect.minX) / rect.width
        let ny = (p.y - rect.minY) / rect.height
        // hitTest 接管的 18pt 贴边带必须送进边缘状态机，两个口径要对齐：
        // ① 画面左右有黑边（横屏视频投竖屏）时，这条带子整个落在黑边上，
        //    原来的范围守卫会把触摸整个丢掉，侧滑返回直接失效；
        // ② 18pt 换算成归一化坐标在窄屏上可能超过 0.05（18/320≈0.056），
        //    isEdgePoint/trackEdgeBack 的 0.05 区判 false → 触摸被 hitTest
        //    吃掉又不算边缘，成死区。
        // 带内触摸夹进边缘判定区 [0, 0.05] / [0.95, 1]，尽量贴近真实位置。
        let inEdgeBand = p.x <= 18 || p.x >= bounds.width - 18
        if inEdgeBand {
            nx = p.x <= 18
                ? min(max(nx, 0), 0.05)
                : max(min(nx, 1), 0.95)
        }
        guard inEdgeBand || (nx >= -0.02 && nx <= 1.02 && ny >= -0.02 && ny <= 1.02) else { return }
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
    /// 把手上的横向滑动 = 侧滑返回
    var onBack: (() -> Void)?
    var onKey: ((Int) -> Void)?
    var onKeyboard: (() -> Void)?
    var onToggleCompat: (() -> Void)?
    var onPower: (() -> Void)?
    var onClipboard: (() -> Void)?

    private var compatButton: MirrorCapsuleButton?
    private var powerButton: MirrorCapsuleButton?
    /// 八个功能键：平时收在一个悬浮球里，点球后绕球散成一圈（iPhone 小白点那个形态）
    private var ringButtons: [MirrorCapsuleButton] = []
    private var ringCenters: [CGPoint] = []
    private var ballView: UIView?
    private var ballDot: UIView?
    private var ballGlyph: UIImageView?
    private var idleTimer: Timer?
    private var barOpen = false
    private var onRightEdge = true
    private var anchorCenter: CGPoint = .zero
    /// 展开态的环心：球贴边时环不能跟着出界，整圈连同球一起往屏内让
    private var menuCenter: CGPoint = .zero
    private var swipeBackFired = false

    private let ballSize: CGFloat = 54
    private let ringRadius: CGFloat = 92
    private let menuButtonSize: CGFloat = 46
    private let edgeInset: CGFloat = 10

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

        // 八个功能键：收起时全部藏在悬浮球里，展开后绕球一圈
        let close = makeRingButton(symbol: "xmark")
        let back = makeRingButton(symbol: "chevron.left")
        let home = makeRingButton(symbol: "circle")
        let recent = makeRingButton(symbol: "square")
        let power = makeRingButton(symbol: "moon.zzz")
        let clipboard = makeRingButton(symbol: "doc.on.clipboard")
        let keyboard = makeRingButton(symbol: "keyboard")
        let compat = makeRingButton(symbol: "hand.tap")
        compatButton = compat
        powerButton = power
        close.accessibilityLabel = "关闭镜像"
        back.accessibilityLabel = "返回键"
        keyboard.accessibilityLabel = "键盘"
        compat.accessibilityLabel = "兼容触摸"

        close.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        back.addAction(UIAction { [weak self] _ in self?.onKey?(4) }, for: .touchUpInside)
        home.addAction(UIAction { [weak self] _ in self?.onKey?(3) }, for: .touchUpInside)
        recent.addAction(UIAction { [weak self] _ in self?.onKey?(187) }, for: .touchUpInside)
        power.addAction(UIAction { [weak self] _ in self?.onPower?() }, for: .touchUpInside)
        clipboard.addAction(UIAction { [weak self] _ in self?.onClipboard?() }, for: .touchUpInside)
        keyboard.addAction(UIAction { [weak self] _ in self?.onKeyboard?() }, for: .touchUpInside)
        compat.addAction(UIAction { [weak self] _ in self?.onToggleCompat?() }, for: .touchUpInside)

        ringButtons = [close, back, home, recent, power, clipboard, keyboard, compat]
        for button in ringButtons {
            button.alpha = 0
            button.isUserInteractionEnabled = false
            button.frame = CGRect(x: 0, y: 0, width: menuButtonSize, height: menuButtonSize)
            view.addSubview(button)
        }

        // 悬浮球本体：半透明白球 + 深灰圆点，跟 iPhone 的辅助触控球同一观感
        let ball = UIView()
        ball.frame = CGRect(x: 0, y: 0, width: ballSize, height: ballSize)
        ball.backgroundColor = UIColor(white: 0.97, alpha: 0.9)
        ball.layer.cornerRadius = ballSize / 2
        ball.layer.cornerCurve = .continuous
        ball.layer.shadowColor = UIColor.black.cgColor
        ball.layer.shadowOpacity = 0.3
        ball.layer.shadowRadius = 12
        ball.layer.shadowOffset = CGSize(width: 0, height: 3)
        ball.isUserInteractionEnabled = true
        ball.accessibilityLabel = "导航球"
        ball.accessibilityTraits = .button
        ball.isAccessibilityElement = true

        let dot = UIView(frame: CGRect(x: (ballSize - 12) / 2, y: (ballSize - 12) / 2, width: 12, height: 12))
        dot.backgroundColor = UIColor(white: 0.34, alpha: 0.92)
        dot.layer.cornerRadius = 6
        dot.isUserInteractionEnabled = false
        ball.addSubview(dot)
        ballDot = dot

        // 展开时球心换成 xmark：这个球就是「收起」
        let glyph = UIImageView(image: UIImage(systemName: "xmark",
                                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)))
        glyph.tintColor = UIColor(white: 0.32, alpha: 1)
        glyph.frame = CGRect(x: (ballSize - 22) / 2, y: (ballSize - 22) / 2, width: 22, height: 22)
        glyph.contentMode = .center
        glyph.alpha = 0
        glyph.isUserInteractionEnabled = false
        ball.addSubview(glyph)
        ballGlyph = glyph

        ball.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapBall)))
        ball.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragBall(_:))))
        view.addSubview(ball)
        ballView = ball

        setBarOpen(false, animated: false)
        resetIdleTimer()
    }

    /// 展开/收起：展开时按钮从球心散到各自位置，收起时缩回球心
    func setBarOpen(_ open: Bool, animated: Bool = true) {
        barOpen = open
        if open {
            menuCenter = ringCenter(for: anchorCenter)
            layoutMenu()
            for button in ringButtons {
                button.center = menuCenter
                button.transform = CGAffineTransform(scaleX: 0.35, y: 0.35)
                button.alpha = 0
                button.isUserInteractionEnabled = true
            }
        }
        resetIdleTimer()
        let changes = {
            // 球本身就是菜单中心：展开时一起挪进屏内，收起再回贴边位置
            self.ballView?.center = open ? self.menuCenter : self.anchorCenter
            for (index, button) in self.ringButtons.enumerated() {
                button.center = open ? self.ringCenters[index] : self.menuCenter
                button.transform = open ? .identity : CGAffineTransform(scaleX: 0.35, y: 0.35)
                button.alpha = open ? 1 : 0
            }
            self.ballDot?.alpha = open ? 0 : 1
            self.ballGlyph?.alpha = open ? 1 : 0
            self.ballView?.alpha = 1
        }
        let finish: (Bool) -> Void = { _ in
            for button in self.ringButtons {
                button.isUserInteractionEnabled = open
            }
        }
        if animated {
            UIView.animate(withDuration: 0.26, delay: 0,
                           usingSpringWithDamping: 0.78, initialSpringVelocity: 0.25,
                           options: [.curveEaseOut], animations: changes, completion: finish)
        } else {
            changes()
            finish(true)
        }
    }

    /// 计算八个按钮的目标圆心：绕环心等分。
    /// 注意只能夹「环心」——之前逐个夹按钮，球贴右边时右半圈全被夹到同一条 x 上，叠成一列
    private func layoutMenu() {
        guard let host = view, !ringButtons.isEmpty else { return }
        let center = menuCenter
        var centers: [CGPoint] = []
        for index in 0..<ringButtons.count {
            let angle = -CGFloat.pi / 2 + CGFloat(index) * (2 * CGFloat.pi / CGFloat(ringButtons.count))
            let point = CGPoint(x: center.x + cos(angle) * ringRadius,
                                y: center.y + sin(angle) * ringRadius)
            centers.append(point)
        }
        ringCenters = centers
        _ = host
    }

    /// 环心：保证「半径 + 键半径 + 边距」整圈落在安全区内
    private func ringCenter(for anchor: CGPoint) -> CGPoint {
        guard let host = view, host.bounds.width > 0 else { return anchor }
        let half = ringRadius + menuButtonSize / 2 + 10
        let safe = host.safeAreaInsets
        let maxX = max(half, host.bounds.width - half)
        let minY = safe.top + half
        let maxY = max(minY, host.bounds.height - safe.bottom - half)
        return CGPoint(x: min(max(anchor.x, half), maxX),
                       y: min(max(anchor.y, minY), maxY))
    }

    @objc private func tapBall() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        setBarOpen(!barOpen)
    }

    /// 拖球：贴边吸附；横向甩出去算侧滑返回（沿用原来把手的约定）
    @objc private func dragBall(_ pan: UIPanGestureRecognizer) {
        guard let host = view, let ball = ballView else { return }
        let point = pan.location(in: host)
        let translation = pan.translation(in: host)
        switch pan.state {
        case .began:
            swipeBackFired = false
            ballView?.alpha = 1
            if barOpen { setBarOpen(false) }
        case .changed:
            // 右侧中部这块正好压在边缘返回手势区，横向为主的滑动当侧滑返回
            if abs(translation.x) > 34, abs(translation.x) > abs(translation.y) * 1.6 {
                if !swipeBackFired {
                    swipeBackFired = true
                    onBack?()
                }
                pan.setTranslation(.zero, in: host)
                return
            }
            anchorCenter = clampBall(point)
            ball.center = anchorCenter
        case .ended, .cancelled:
            swipeBackFired = false
            onRightEdge = anchorCenter.x >= host.bounds.midX
            anchorCenter.x = onRightEdge
                ? host.bounds.width - edgeInset - ballSize / 2
                : edgeInset + ballSize / 2
            anchorCenter = clampBall(anchorCenter)
            UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut]) {
                ball.center = self.anchorCenter
            }
            resetIdleTimer()
        default:
            break
        }
    }

    private func clampBall(_ center: CGPoint) -> CGPoint {
        guard let host = view else { return center }
        let half = ballSize / 2
        let safe = host.safeAreaInsets
        let x = min(max(center.x, half + 6), host.bounds.width - half - 6)
        let y = min(max(center.y, safe.top + half + 8), host.bounds.height - safe.bottom - half - 8)
        return CGPoint(x: x, y: y)
    }

    private func layoutBall() {
        guard let ball = ballView else { return }
        ball.bounds = CGRect(x: 0, y: 0, width: ballSize, height: ballSize)
        ball.center = anchorCenter
    }

    /// 四秒不动就淡下去，跟辅助触控球一样不挡画面
    private func resetIdleTimer() {
        idleTimer?.invalidate()
        let timer = Timer(timeInterval: 4.0, repeats: false) { [weak self] _ in
            guard let self, !self.barOpen else { return }
            UIView.animate(withDuration: 0.3) { self.ballView?.alpha = 0.5 }
        }
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    /// 手指落到画面上时自动收起，不再盖着内容
    func collapseSideBar() {
        guard barOpen else { return }
        setBarOpen(false)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let host = view, host.bounds.width > 0 else { return }
        if anchorCenter == .zero {
            anchorCenter = CGPoint(x: host.bounds.width - edgeInset - ballSize / 2, y: host.bounds.midY)
        }
        // 旋转/安全区变化后旧中心可能出界，夹回来
        anchorCenter = clampBall(anchorCenter)
        if barOpen {
            menuCenter = ringCenter(for: anchorCenter)
            layoutMenu()
            ballView?.center = menuCenter
            for (index, button) in ringButtons.enumerated() where index < ringCenters.count {
                button.center = ringCenters[index]
            }
            ballView?.alpha = 1
        } else {
            layoutBall()
        }
        // 布局完成后才拿得到真实安全区，这里把视频层重新对齐一次，
        // 保证画面显示的位置和触摸换算用的矩形始终是同一个
        ScrcpyADBClient.syncVideoLayerFrame()
    }

    func setScreenOff(_ on: Bool) {
        powerButton?.configuration?.baseForegroundColor = on ? .systemYellow : .white
    }

    func setCompat(_ on: Bool) {
        passThroughView?.interceptAll = on
        guard let button = compatButton else { return }
        button.configuration?.baseForegroundColor = on ? UIColor(Color.md3Primary) : .white
        button.accessibilityValue = on ? "已开启" : "已关闭"
    }

    /// 圆环上的功能键：深色玻璃圆底 + 白色图标
    private func makeRingButton(symbol: String) -> MirrorCapsuleButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol,
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
        config.baseForegroundColor = .white
        config.contentInsets = .zero
        config.background.backgroundColor = UIColor(white: 0.10, alpha: 0.92)
        config.background.cornerRadius = menuButtonSize / 2
        let button = MirrorCapsuleButton(configuration: config)
        button.layer.shadowColor = UIColor.black.cgColor
        button.layer.shadowOpacity = 0.22
        button.layer.shadowRadius = 6
        button.layer.shadowOffset = CGSize(width: 0, height: 2)
        button.frame = CGRect(x: 0, y: 0, width: menuButtonSize, height: menuButtonSize)
        return button
    }

    /// 导航键：纯图标、无文字、透明底，底色由外层面板统一承担
    private func makeNavButton(symbol: String) -> MirrorCapsuleButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol,
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular))
        config.baseForegroundColor = .white
        config.contentInsets = .zero
        let button = MirrorCapsuleButton(configuration: config)
        button.backgroundColor = .clear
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
