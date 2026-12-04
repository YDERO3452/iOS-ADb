//
//  ScrcpyADBClient.h
//  Scrcpy Remote
//
//  Created by Ethan on 12/16/24.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "scrcpy-porting.h"
#import "ScrcpyCommon.h"
#import <SDL3/SDL.h>

NS_ASSUME_NONNULL_BEGIN

// Notification name for disconnect scrcpy request
#define ScrcpyRequestDisconnectNotification @"ScrcpyRequestDisconnectNotification"

// C function declaration
#ifdef __cplusplus
extern "C" {
#endif

/**
 * Send a keyboard event to the scrcpy window
 * @param scancode The SDL scancode for the key
 * @param keycode The SDL keycode for the key
 * @param keymod The SDL key modifier flags
 */
void ScrcpySendKeycodeEvent(SDL_Scancode scancode, SDL_Keycode keycode, SDL_Keymod keymod);

/// scrcpy 控制通道是否就绪（收到 Connected 才开始、断开/失败时清掉）。
BOOL ScrcpyControlReady(void);

/// 走 scrcpy 的 SET_SCREEN_POWER_MODE：屏幕物理关掉但系统不睡，
/// 镜像继续、触摸继续。不是 KEYCODE_POWER（那是锁屏，会看到黑底+状态栏且点不动）。
/// off=true 发 ALT+O，off=false 发 ALT+Shift+O。
void ScrcpySetDeviceScreenOff(bool off);

#ifdef __cplusplus
}
#endif

@interface ScrcpyADBClient : NSObject <ScrcpyClientProtocol>
/// 从 SDL 自身取真实 UIKit 窗口；不能用 SwiftUI AppDelegate 冒充 SDL delegate。
+ (nullable UIWindow *)activeSDLWindow;
+ (void)toggleScreenKeyboard;
+ (void)forceHideScreenKeyboard;
+ (void)installKeyboardGuard;
+ (nullable UIView *)mirrorHostView;
/// 合成 SDL 触摸事件交给 scrcpy（与上游推按键事件同一机制），不依赖窗口层级。
+ (void)injectTouchAction:(NSInteger)action fingerID:(int64_t)fingerID x:(float)x y:(float)y pressure:(float)pressure;
+ (CGRect)videoDisplayRect;
+ (void)syncVideoLayerFrame;

/// 把 iOS 剪贴板当前内容推给安卓设备（iPhone → 安卓方向）
+ (void)pushClipboardToDevice;
+ (void)attachVideoToSDLWindow:(nullable UIWindow *)window;
- (void)sendNavigationKey:(NSInteger)androidKeyCode;
@end

NS_ASSUME_NONNULL_END
