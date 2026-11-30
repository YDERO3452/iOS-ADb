//
//  ScrcpyCommonRuntime.m
//  Scrcpy Remote
//
//  Created by Ethan on 6/28/25.
//

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>

#define CFRunLoopNormalInterval     0.5f
#define CFRunLoopHandledSourceInterval 0.0002f

CFRunLoopRunResult CFRunLoopRunInMode_fix(CFRunLoopMode mode, CFTimeInterval seconds, Boolean returnAfterSourceHandled) {
    static CFTimeInterval nextLoopInterval = CFRunLoopNormalInterval;
    CFRunLoopRunResult result = CFRunLoopRunInMode(mode, nextLoopInterval, returnAfterSourceHandled);
    if (result == kCFRunLoopRunHandledSource) {
        nextLoopInterval = CFRunLoopHandledSourceInterval;
    } else {
        nextLoopInterval = CFRunLoopNormalInterval;
    }
    return result;
}


// SDL 的 scene 启动路径可能把 SDL_main 当函数指针调用。我们不用 SDL_main
// 驱动 App，但必须给一个真实地址，避免启动时 pc=0x0 直接闪退。
int SDL_main(int argc, char *argv[]) {
    (void)argc; (void)argv;
    return 0;
}
