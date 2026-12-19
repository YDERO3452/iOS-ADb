//
//  RTSPPlayer.h
//  Adb Toolkit
//
//  FFmpeg libavformat RTSP demux + libavcodec decode -> AVSampleBufferDisplayLayer.
//  只做 RTSP 拉流解码/显示胶水层，协议与解码都在 FFmpeg 里。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, RTSPPlayerState) {
    RTSPPlayerStateIdle = 0,
    RTSPPlayerStateConnecting,
    RTSPPlayerStatePlaying,
    RTSPPlayerStateStopped,
    RTSPPlayerStateFailed,
};

typedef NS_ENUM(NSInteger, RTSPPlayerFailure) {
    RTSPPlayerFailureNone = 0,
    RTSPPlayerFailureAuth,
    RTSPPlayerFailureNotFound,
    RTSPPlayerFailureTimeout,
    RTSPPlayerFailurePort,
    RTSPPlayerFailureNetwork,
    RTSPPlayerFailureUnsupported,
    RTSPPlayerFailureUnknown,
};

/// 根 layer 就是 AVSampleBufferDisplayLayer，SwiftUI 用 UIViewRepresentable 包一层即可。
@interface RTSPVideoCanvas : UIView
@property (nonatomic, readonly) AVSampleBufferDisplayLayer *displayLayer;
@end

@interface RTSPPlayer : NSObject

/// 状态回调在主线程触发。
@property (nonatomic, copy, nullable) void (^onStateChange)(RTSPPlayerState state,
                                                            RTSPPlayerFailure failure,
                                                            NSString * _Nullable detail);

@property (nonatomic, readonly) RTSPPlayerState state;

/// 开始播放；调用前会停止上一次会话。timeout 是建连/探测超时（秒）。
- (void)playURL:(NSString *)urlString
       onCanvas:(RTSPVideoCanvas *)canvas
        timeout:(NSTimeInterval)timeout;

/// 停止并释放当前流；阻塞中的网络读取由 interrupt callback 打断。
- (void)stop;

@end

NS_ASSUME_NONNULL_END
