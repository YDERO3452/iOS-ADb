import SwiftUI
import UIKit
@preconcurrency import ScrcpyBridge

/// scrcpy-mobile 的 ADB / server / 解码 / 触控实现原样复用。
/// 这里只负责把它的 SDL 画面接入 Adb Toolkit，并盖一层 系统原生 退出与导航按钮。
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
    private var muteTask: Task<Void, Never>?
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
                // 取消即停止轮询，由镜像停止路径收尾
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
                    // 取消即放弃重试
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
        adb?.removeMirrorIdentityFiles()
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
        muteTask = Task { [weak self] in
            let raw: String
            do {
                raw = try await client.shell("settings get system volume_music")
            } catch {
                await MainActor.run { self?.adb?.append("读取设备音量失败：\(error.localizedDescription)") }
                return
            }
            guard let value = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  value > 0, !Task.isCancelled else { return }
            await MainActor.run { self?.savedDeviceVolume = String(value) }
            do {
                _ = try await client.shell("settings put system volume_music 0")
            } catch {
                await MainActor.run { self?.adb?.append("镜像静音失败：\(error.localizedDescription)") }
            }
            let now: String
            do {
                now = try await client.shell("settings get system volume_music")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                await MainActor.run { self?.adb?.append("确认设备音量失败：\(error.localizedDescription)") }
                now = ""
            }
            if Int(now) != 0 {
                // 少数 ROM 的 settings 不会落到 AudioService，用静音键兜底
                do {
                    _ = try await client.shell("input keyevent 164")
                    await MainActor.run { self?.mutedByKeyEvent = true }
                } catch {
                    await MainActor.run { self?.adb?.append("镜像静音键失败：\(error.localizedDescription)") }
                }
            }
        }
    }

    private func restoreDeviceAudio() {
        guard let client = adb?.client else { return }
        let pendingMute = muteTask
        muteTask = nil
        Task { [weak self] in
            // 快速开关时静音任务可能还没把原音量写回来，等它结束再读，
            // 否则 savedDeviceVolume 是 nil，设备音量就一直留在 0
            await pendingMute?.value
            let saved = self?.savedDeviceVolume
            let byKey = self?.mutedByKeyEvent ?? false
            self?.savedDeviceVolume = nil
            self?.mutedByKeyEvent = false
            if let saved {
                do {
                    _ = try await client.shell("settings put system volume_music \(saved)")
                } catch {
                    await MainActor.run {
                        self?.adb?.append("恢复设备音量失败：\(error.localizedDescription)")
                    }
                }
            }
            if byKey {
                // 用静音键静下去的，再按一次解除
                do {
                    _ = try await client.shell("input keyevent 164")
                } catch {
                    await MainActor.run {
                        self?.adb?.append("解除静音键失败：\(error.localizedDescription)")
                    }
                }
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
                await MainActor.run { self.overlay?.setScreenOff(wantsOff) }
            } else {
                do {
                    _ = try await adb.client?.shell("input keyevent \(wantsOff ? "223" : "224")")
                    if !wantsOff {
                        // 睡下去可能带着锁屏回来，顺手解掉，否则唤醒后仍然点不动
                        _ = try await adb.client?.shell("wm dismiss-keyguard")
                    }
                    await MainActor.run { self.overlay?.setScreenOff(wantsOff) }
                } catch {
                    let message = wantsOff ? "熄屏失败：\(error.localizedDescription)" : "唤醒失败：\(error.localizedDescription)"
                    await MainActor.run {
                        self.screenOff = !wantsOff
                        self.overlay?.setScreenOff(!wantsOff)
                        self.adb?.append(message)
                        self.adb?.notice = AppNotice(title: "屏幕", message: message)
                    }
                }
            }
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
    /// 系统原生 state layer：按下压暗并轻微缩放，替代系统的整体淡出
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
    private var sideBarView: UIView?
    private var sideBarGradient: CAGradientLayer?
    private var handleView: UIView?
    private var handleBar: UIView?
    /// 把手热区宽度：按 Human Interface Guidelines 的 44pt 最小可点尺寸
    private let handleWidth: CGFloat = 56
    private let handleHeight: CGFloat = 96
    private var barOpen = false
    private var onRightEdge = true
    private var handleCenterY: CGFloat = 0
    /// 把手上的横向滑动已经触发过返回，避免一次拖动连发多次
    private var swipeBackFired = false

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

        // 控制键收在底部悬浮条里，点画面时仍能收起。
        let close = makeNavButton(symbol: "xmark")
        let back = makeNavButton(symbol: "chevron.left")
        let home = makeNavButton(symbol: "circle")
        let recent = makeNavButton(symbol: "square")
        let power = makeNavButton(symbol: "moon.zzz")
        let clipboard = makeNavButton(symbol: "doc.on.clipboard")
        // 镜像里直接呼出系统键盘，不再依赖外接输入法入口。
        let keyboard = makeNavButton(symbol: "keyboard")
        keyboard.accessibilityLabel = "键盘"
        let compat = makeNavButton(symbol: "hand.tap")
        close.accessibilityLabel = "退出镜像"
        back.accessibilityLabel = "返回"
        home.accessibilityLabel = "主页"
        recent.accessibilityLabel = "最近任务"
        power.accessibilityLabel = "切换设备屏幕"
        clipboard.accessibilityLabel = "发送剪贴板"
        compatButton = compat

        close.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        back.addAction(UIAction { [weak self] _ in self?.onKey?(4) }, for: .touchUpInside)
        home.addAction(UIAction { [weak self] _ in self?.onKey?(3) }, for: .touchUpInside)
        recent.addAction(UIAction { [weak self] _ in self?.onKey?(187) }, for: .touchUpInside)
        power.addAction(UIAction { [weak self] _ in self?.onPower?() }, for: .touchUpInside)
        powerButton = power
        clipboard.addAction(UIAction { [weak self] _ in self?.onClipboard?() }, for: .touchUpInside)
        keyboard.addAction(UIAction { [weak self] _ in self?.onKeyboard?() }, for: .touchUpInside)
        compat.addAction(UIAction { [weak self] _ in self?.onToggleCompat?() }, for: .touchUpInside)
        compat.accessibilityLabel = "兼容触摸"

        let panel = UIView()
        panel.backgroundColor = UIColor(white: 0.08, alpha: 0.88)
        panel.layer.cornerRadius = 30
        panel.layer.cornerCurve = .continuous
        panel.clipsToBounds = true
        let glass = CAGradientLayer()
        glass.colors = [UIColor(Color.appAccent).withAlphaComponent(0.24).cgColor,
                        UIColor(white: 0.12, alpha: 0.90).cgColor,
                        UIColor(white: 0.04, alpha: 0.84).cgColor]
        glass.startPoint = CGPoint(x: 0, y: 0)
        glass.endPoint = CGPoint(x: 1, y: 1)
        panel.layer.insertSublayer(glass, at: 0)
        panel.layer.borderColor = UIColor(white: 1, alpha: 0.20).cgColor
        panel.layer.borderWidth = 0.8

        let controls = UIStackView(arrangedSubviews: [back, home, recent, power,
                                                      clipboard, keyboard, compat, close])
        controls.axis = .horizontal
        controls.distribution = .fillEqually
        controls.spacing = 0
        controls.arrangedSubviews.forEach {
            $0.widthAnchor.constraint(equalToConstant: 44).isActive = true
        }

        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = false
        panel.addSubview(scroll)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(controls)
        controls.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: panel.topAnchor, constant: 7),
            scroll.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -7),
            scroll.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -8),
            controls.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            controls.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            controls.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            controls.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])

        sideBarView = panel
        sideBarGradient = glass
        view.addSubview(panel)
        panel.translatesAutoresizingMaskIntoConstraints = true

        // 收起态只留一道贴边细条；热区 44pt，点得中
        let handle = makeHandle()
        view.addSubview(handle)
        handle.translatesAutoresizingMaskIntoConstraints = false
        handle.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapHandle)))
        handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragHandle(_:))))
        NSLayoutConstraint.activate([
            handle.widthAnchor.constraint(equalToConstant: handleWidth),
            handle.heightAnchor.constraint(equalToConstant: handleHeight),
        ])
        handleView = handle

        handleCenterY = view.bounds.height - max(view.safeAreaInsets.bottom, 8) - panelHeight / 2 - 16
        setBarOpen(true, animated: false)
    }

    /// 收起时控制条移出屏幕，只留边缘把手。
    func setBarOpen(_ open: Bool, animated: Bool = true) {
        barOpen = open
        sideBarView?.isUserInteractionEnabled = open
        layoutSideBar()
        let changes = {
            self.applyBarVisibility(open)
            self.layoutHandle()
        }
        if animated {
            UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut], animations: changes)
        } else {
            changes()
        }
    }

    /// 收起时控制条向把手所在一侧移出屏幕。
    private func applyBarVisibility(_ open: Bool) {
        let hostWidth = view?.bounds.width ?? 0
        let barWidth = sideBarView?.bounds.width ?? panelWidth
        let offset = hostWidth / 2 + barWidth / 2 + edgeInset + 4
        let translation = onRightEdge ? offset : -offset
        sideBarView?.transform = open ? .identity : CGAffineTransform(translationX: translation, y: 0)
        sideBarView?.alpha = open ? 1 : 0
        if let handle = handleView {
            handle.alpha = open ? 0 : 1
            handle.isUserInteractionEnabled = !open
        }
    }

    /// 把手仍可拖动和收起，控制条随把手上下移动。
    private let panelWidth: CGFloat = 412
    private let panelHeight: CGFloat = 68
    private let edgeInset: CGFloat = 8

    private func layoutSideBar() {
        guard let bar = sideBarView, let host = view, host.bounds.width > 0 else { return }
        let width = max(0, min(panelWidth, host.bounds.width - 24))
        let centerY = clampY(handleCenterY, panelHeight)
        bar.frame = CGRect(x: (host.bounds.width - width) / 2,
                           y: centerY - panelHeight / 2,
                           width: width,
                           height: panelHeight)
        sideBarGradient?.frame = bar.bounds
    }

    private func clampY(_ y: CGFloat, _ height: CGFloat) -> CGFloat {
        guard let host = view else { return y }
        let top = host.safeAreaInsets.top + 8 + height / 2
        let bottom = host.bounds.height - host.safeAreaInsets.bottom - 8 - height / 2
        guard bottom > top else { return host.bounds.midY }
        return min(max(y, top), bottom)
    }

    @objc private func tapHandle() {
        setBarOpen(true)
    }

    /// 拖动把手：可上下移动，越过中线自动换边；松手贴边
    @objc private func dragHandle(_ pan: UIPanGestureRecognizer) {
        guard let host = view else { return }
        let point = pan.location(in: host)
        let translation = pan.translation(in: host)
        // 右侧中部这块 48×72 的把手正好压在边缘返回手势区，
        // 横向为主的滑动要当成「侧滑返回」，不能继续拖把手把触摸吞掉
        if pan.state == .changed, abs(translation.x) > 34, abs(translation.x) > abs(translation.y) * 1.6 {
            pan.setTranslation(.zero, in: host)
            if !swipeBackFired {
                swipeBackFired = true
                onBack?()
            }
            return
        }
        switch pan.state {
        case .began:
            swipeBackFired = false
            handleCenterY = clampY(point.y, panelHeight)
            layoutHandle()
        case .changed:
            let half = host.bounds.width / 2
            onRightEdge = point.x >= half
            // 按面板高度夹，不按把手高度：否则把手能拖到贴顶，展开的面板却被夹回中间，
            // 面板和把手差出一两百点，看着像凭空挪位
            handleCenterY = clampY(point.y, panelHeight)
            layoutHandle()
        case .ended, .cancelled:
            swipeBackFired = false
            layoutHandle()
            layoutSideBar()
        default: break
        }
    }

    /// 把手贴当前边，垂直位置跟随拖动
    private func layoutHandle() {
        guard let host = view, host.bounds.width > 0, host.bounds.height > 0 else { return }
        // 旋转、分屏、安全区变化后旧的中心点可能落在屏幕外，这里夹回来并写回，
        // 不然横屏后把手整个跑出可视区，点不到也看不到
        let centerY = clampY(handleCenterY, handleHeight)
        handleCenterY = centerY
        // 44pt 热区整块留在屏内，保证点得中；细条画在靠边那一侧
        let x = onRightEdge ? host.bounds.width - handleWidth : 0
        let y = centerY - handleHeight / 2
        handleView?.frame = CGRect(x: x, y: y, width: handleWidth, height: handleHeight)

        guard let bar = handleBar else { return }
        let barW: CGFloat = 8
        let barH: CGFloat = 96
        let barX: CGFloat = onRightEdge ? handleWidth - barW : 0
        bar.frame = CGRect(x: barX, y: (handleHeight - barH) / 2, width: barW, height: barH)
    }

    /// 点画面后收起控制条，让触摸回到视频。
    func collapseSideBar() {
        guard barOpen else { return }
        setBarOpen(false)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if handleCenterY == 0, let host = view {
            handleCenterY = host.bounds.height - host.safeAreaInsets.bottom - panelHeight / 2 - 16
        }
        layoutHandle()
        layoutSideBar()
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
        button.configuration?.baseForegroundColor = on ? UIColor(Color.appAccent) : .white
        button.accessibilityValue = on ? "已开启" : "已关闭"
    }

    /// 收起态把手保持贴边，热区大于可见细条。
    /// 把手：视觉上只是一道 4pt 细条，但热区按 44pt 算。
    /// 缩放到 4pt 会让命中区同比缩小，UIKit 按逆变换命中，等于点不到；
    /// 所以视觉和热区分开：容器 44pt 全在屏内，里面画细条。
    private func makeHandle() -> UIView {
        let container = UIView()
        container.backgroundColor = .clear
        container.isUserInteractionEnabled = true
        container.accessibilityLabel = "展开导航"
        container.accessibilityTraits = .button

        let bar = UIView()
        bar.backgroundColor = UIColor(white: 1, alpha: 0.45)
        bar.layer.cornerRadius = 2.5
        bar.isUserInteractionEnabled = false
        container.addSubview(bar)
        handleBar = bar

        return container
    }

    /// 导航键：纯图标、无文字、透明底，底色由外层面板统一承担
    private func makeNavButton(symbol: String) -> MirrorCapsuleButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol,
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .regular))
        config.baseForegroundColor = .white
        config.contentInsets = .zero
        let button = MirrorCapsuleButton(configuration: config)
        button.backgroundColor = .clear
        return button
    }
}

/// 镜像画面交给 SDL 满屏绘制，SwiftUI 负责启动与失败状态。
struct MirrorView: View {
    @ObservedObject var adb: AdbModel
    @StateObject private var session = MirrorSession()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if !session.message.isEmpty {
                VStack(spacing: 14) {
                    if session.failed {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(Color.appError)
                        Text(session.message)
                            .font(AppType.body)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                        AppButton(title: "返回", symbol: "chevron.left", style: .tonal) { close() }
                    } else {
                        ProgressView()
                            .tint(Color.appAccent)
                        Text(session.message)
                            .font(AppType.body)
                            .foregroundStyle(.white.opacity(0.78))
                    }
                }
                .padding(22)
                .frame(maxWidth: 320)
                .appGlassSurface(cornerRadius: 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 24)
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .animation(.easeOut(duration: 0.22), value: session.message)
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
