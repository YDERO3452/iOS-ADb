import SwiftUI
import UIKit

/// 全 App 的方向锁。默认竖屏，只有镜像页按远端设备横竖切换。
final class OrientationStore {
    static let shared = OrientationStore()
    private(set) var mask: UIInterfaceOrientationMask = .portrait
    private init() {}

    func set(_ mask: UIInterfaceOrientationMask) {
        self.mask = mask
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        OrientationStore.shared.mask
    }
}

extension UIWindowScene {
    /// 请求旋转到指定方向；Info.plist 必须声明对应方向，否则系统会拒绝
    func applyOrientationMask(_ mask: UIInterfaceOrientationMask, delay: TimeInterval = 0) {
        let work = {
            self.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
            (self.keyWindow?.rootViewController)?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            work()
        }
    }
}
