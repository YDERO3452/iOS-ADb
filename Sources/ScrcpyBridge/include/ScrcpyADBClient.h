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
