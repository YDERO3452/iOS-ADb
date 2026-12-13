import SwiftUI

@main
struct AdbToolkitApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = CastModel()
    @StateObject private var adb = AdbModel()

    var body: some Scene {
        WindowGroup {
            AdbView(model: model, adb: adb)
            .background(Color.md3Surface)
            .tint(Color.md3Primary)
        }
    }
}
