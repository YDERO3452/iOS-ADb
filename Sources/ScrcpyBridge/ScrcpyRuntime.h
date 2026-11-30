//
//  ScrcpyRuntime.h
//  Scrcpy Remote
//
//  Created by Ethan on 1/1/25.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "ScrcpyClientWrapper.h"

// Notification posted when remote device orientation changes
// userInfo contains: @"isLandscape": @(BOOL), @"width": @(int), @"height": @(int)
extern NSString * const ScrcpyRemoteOrientationChangedNotification;

float ScrcpyAudioVolumeScale(float update_scale);
const char *ScrcpyCoreVersion(void);
void SetScrcpyHardwareDecodingEnabled(BOOL enabled);
void SetScrcpyFollowRemoteOrientation(BOOL enabled);
void ResetScrcpyOrientationTracking(void);

// Get current remote orientation state (returns YES if landscape, NO if portrait or unknown)
// Also returns frame dimensions via out parameters (pass NULL if not needed)
BOOL GetCurrentRemoteOrientation(int *outWidth, int *outHeight);
BOOL IsRemoteOrientationKnown(void);

// Request video reset (sends Ctrl+Shift+R to scrcpy to request a new keyframe)
// Used for recovering from render failures or decoder overload
void ScrcpyTryResetVideo(void);

// Diagnostics: seconds until ScrcpyTryResetVideo() would actually reset (0 if it
// would go through now), with a short human-readable reason. Does not mutate the
// rate-limiter state.
NSTimeInterval ScrcpyResetVideoBlockedFor(const char **reason);

// Application background-state flag shared with the C porting layer.
//   - SetApplicationBackgroundState(YES/NO): called from app lifecycle.
//   - GetUpdateApplicationBackgroundState(update): reads the flag; when
//     `update` is true it also re-reads UIApplication.applicationState.
// decoder-porting.c uses this to know when iOS has likely invalidated the
// VideoToolbox decode session, so a decode error can be swallowed instead of
// tearing the whole connection down.
void SetApplicationBackgroundState(BOOL inBackground);
bool GetUpdateApplicationBackgroundState(bool update);

// 画面在宿主视图里实际占的矩形（已扣掉状态栏与镜像页底部导航栏，并做 aspect-fit）。
// App 侧触摸必须按这个矩形归一化，不能按整屏，否则画面缩小后点击会整体偏移。
CGRect ScrcpyVideoDisplayRect(void);

// 布局变化后把视频层重新对齐到可用区域，避免显示位置和触摸映射不同源。
void ScrcpySyncVideoLayerFrame(void);
