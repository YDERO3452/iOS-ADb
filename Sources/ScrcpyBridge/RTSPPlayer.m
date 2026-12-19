//
//  RTSPPlayer.m
//  Adb Toolkit
//
//  FFmpeg n8.1.1 (LGPL) 已在主工程链接，这里只写 RTSP -> 解码 -> CoreVideo 的胶水。
//

#import "RTSPPlayer.h"
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <os/lock.h>
#import <pthread.h>
#import <stdatomic.h>
#import <string.h>
#import <errno.h>

#import "libavformat/avformat.h"
#import "libavcodec/avcodec.h"
#import "libavutil/avutil.h"
#import "libavutil/error.h"
#import "libavutil/frame.h"
#import "libavutil/dict.h"
#import "libavutil/hwcontext.h"
#import "libavutil/imgutils.h"
#import "libavutil/log.h"
#import "libavutil/opt.h"
#import "libavutil/pixfmt.h"
#import "libswscale/swscale.h"

// MARK: - FFmpeg 日志捕获
//
// 401/404 这类 RTSP 状态码不会作为 AVERROR 传回来，只能从 libavformat 的错误日志里读。
// 只保留最近几条 warning/error 文本用于分类，不打印、不落盘，也不包含在正常 UI 中。

static pthread_mutex_t gRTSPLogLock = PTHREAD_MUTEX_INITIALIZER;
static char gRTSPLogBuffer[1536];

static void RTSPLogCallback(void *avcl, int level, const char *fmt, va_list vl) {
    if (level > AV_LOG_WARNING) { return; }
    char line[512];
    va_list copy;
    va_copy(copy, vl);
    vsnprintf(line, sizeof(line), fmt, copy);
    va_end(copy);
    size_t len = strlen(line);
    while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) {
        line[len - 1] = '\0';
        len--;
    }
    if (len == 0) { return; }
    pthread_mutex_lock(&gRTSPLogLock);
    size_t used = strlen(gRTSPLogBuffer);
    if (used > 0 && used + 3 < sizeof(gRTSPLogBuffer)) {
        strlcat(gRTSPLogBuffer, " | ", sizeof(gRTSPLogBuffer));
        used = strlen(gRTSPLogBuffer);
    }
    if (used < sizeof(gRTSPLogBuffer) - 1) {
        strlcat(gRTSPLogBuffer, line, sizeof(gRTSPLogBuffer));
    }
    pthread_mutex_unlock(&gRTSPLogLock);
}

static void RTSPResetLog(void) {
    pthread_mutex_lock(&gRTSPLogLock);
    gRTSPLogBuffer[0] = '\0';
    pthread_mutex_unlock(&gRTSPLogLock);
}

static NSString *RTSPTakeLog(void) {
    pthread_mutex_lock(&gRTSPLogLock);
    NSString *text = [NSString stringWithUTF8String:gRTSPLogBuffer] ?: @"";
    gRTSPLogBuffer[0] = '\0';
    pthread_mutex_unlock(&gRTSPLogLock);
    return text;
}

static void RTSPInstallLogHook(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        avformat_network_init();
        av_log_set_callback(RTSPLogCallback);
    });
}

static inline int64_t RTSPNowMillis(void) {
    return (int64_t)(CFAbsoluteTimeGetCurrent() * 1000.0);
}

static NSString *RTSPErrorString(int code) {
    char buffer[AV_ERROR_MAX_STRING_SIZE];
    av_strerror(code, buffer, sizeof(buffer));
    return [NSString stringWithUTF8String:buffer] ?: @"未知错误";
}

// MARK: - Video canvas

@implementation RTSPVideoCanvas

+ (Class)layerClass {
    return [AVSampleBufferDisplayLayer class];
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.blackColor;
        self.displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        self.opaque = YES;
    }
    return self;
}

- (AVSampleBufferDisplayLayer *)displayLayer {
    return (AVSampleBufferDisplayLayer *)self.layer;
}

@end

// MARK: - Player

@implementation RTSPPlayer {
    dispatch_queue_t _queue;
    atomic_bool _stopRequested;
    atomic_int _generationCounter;
    atomic_int _activeGeneration;
    atomic_int _runningGeneration;
    _Atomic(int64_t) _deadlineMillis;
    RTSPVideoCanvas * _Nullable _canvas;
    struct SwsContext * _Nullable _sws;
    int _swsWidth;
    int _swsHeight;
    enum AVPixelFormat _swsFormat;
    RTSPPlayerState _internalState;
    NSString * _Nullable _sanitizePassword;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("adbtoolkit.rtsp.player", DISPATCH_QUEUE_SERIAL);
        atomic_init(&_stopRequested, false);
        atomic_init(&_generationCounter, 0);
        atomic_init(&_activeGeneration, 0);
        atomic_init(&_runningGeneration, 0);
        atomic_init(&_deadlineMillis, 0);
        _swsWidth = 0;
        _swsHeight = 0;
        _swsFormat = AV_PIX_FMT_NONE;
        _internalState = RTSPPlayerStateIdle;
    }
    return self;
}

- (void)dealloc {
    atomic_store(&_stopRequested, true);
    atomic_fetch_add(&_generationCounter, 1);
    atomic_store(&_activeGeneration, 0);
    if (_sws) {
        sws_freeContext(_sws);
        _sws = NULL;
    }
}

- (RTSPPlayerState)state {
    @synchronized(self) {
        return _internalState;
    }
}

- (void)reportState:(RTSPPlayerState)state
            failure:(RTSPPlayerFailure)failure
             detail:(NSString * _Nullable)detail {
    @synchronized(self) {
        _internalState = state;
    }
    void (^block)(RTSPPlayerState, RTSPPlayerFailure, NSString * _Nullable) = self.onStateChange;
    if (!block) { return; }
    dispatch_async(dispatch_get_main_queue(), ^{
        block(state, failure, detail);
    });
}

- (BOOL)shouldInterrupt {
    if (atomic_load(&_stopRequested)) { return YES; }
    int running = atomic_load(&_runningGeneration);
    int active = atomic_load(&_activeGeneration);
    if (running != 0 && active != running) { return YES; }
    int64_t deadline = atomic_load(&_deadlineMillis);
    if (deadline > 0 && RTSPNowMillis() > deadline) { return YES; }
    return NO;
}

static int RTSPInterruptCallback(void *opaque) {
    RTSPPlayer *player = (__bridge RTSPPlayer *)opaque;
    return [player shouldInterrupt] ? 1 : 0;
}

- (void)playURL:(NSString *)urlString
       onCanvas:(RTSPVideoCanvas *)canvas
        timeout:(NSTimeInterval)timeout {
    if (urlString.length == 0) {
        [self reportState:RTSPPlayerStateFailed failure:RTSPPlayerFailureUnknown detail:@"地址为空"];
        return;
    }
    [self stop];
    RTSPInstallLogHook();
    RTSPResetLog();

    int gen = atomic_fetch_add(&_generationCounter, 1) + 1;
    atomic_store(&_activeGeneration, gen);
    atomic_store(&_stopRequested, false);
    atomic_store(&_deadlineMillis, RTSPNowMillis() + (int64_t)(MAX(timeout, 1.0) * 1000.0));
    @synchronized(self) {
        _canvas = canvas;
    }
    _sanitizePassword = [self passwordFromURLString:urlString];
    [self reportState:RTSPPlayerStateConnecting failure:RTSPPlayerFailureNone detail:nil];

    dispatch_async(_queue, ^{
        [self runSessionWithURL:urlString canvas:canvas generation:gen];
    });
}

- (void)stop {
    atomic_store(&_stopRequested, true);
    atomic_fetch_add(&_generationCounter, 1);
    atomic_store(&_activeGeneration, 0);
    atomic_store(&_deadlineMillis, 0);
    RTSPVideoCanvas *canvas = nil;
    @synchronized(self) {
        canvas = _canvas;
    }
    if (canvas) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [canvas.displayLayer flush];
        });
    }
    RTSPPlayerState state = self.state;
    if (state == RTSPPlayerStateConnecting || state == RTSPPlayerStatePlaying) {
        [self reportState:RTSPPlayerStateStopped failure:RTSPPlayerFailureNone detail:nil];
    }
}

// MARK: - 建连/解码

- (nullable NSString *)passwordFromURLString:(NSString *)urlString {
    NSURLComponents *components = [NSURLComponents componentsWithString:urlString];
    NSString *password = components.password;
    if (password.length == 0) {
        // 某些 URL 的密码可能没有按 userinfo 解析成功；尝试手动截取 rtsp://user:pass@
        NSRange scheme = [urlString rangeOfString:@"://"];
        if (scheme.location != NSNotFound) {
            NSString *rest = [urlString substringFromIndex:scheme.location + scheme.length];
            NSRange at = [rest rangeOfString:@"@"];
            NSRange slash = [rest rangeOfString:@"/"];
            if (at.location != NSNotFound && (slash.location == NSNotFound || at.location < slash.location)) {
                NSString *userInfo = [rest substringToIndex:at.location];
                NSRange colon = [userInfo rangeOfString:@":"];
                if (colon.location != NSNotFound) {
                    password = [userInfo substringFromIndex:colon.location + 1];
                }
            }
        }
    }
    return password.length > 0 ? password : nil;
}

- (NSString *)sanitizeDetail:(nullable NSString *)detail password:(nullable NSString *)password {
    NSString *text = detail ?: @"";
    if (text.length == 0) { return @""; }
    if (password.length > 0) {
        text = [text stringByReplacingOccurrencesOfString:password withString:@"***"];
        NSString *encoded = [password stringByAddingPercentEncodingWithAllowedCharacters:
                             [NSCharacterSet URLUserAllowedCharacterSet]];
        if (encoded.length > 0 && ![encoded isEqualToString:password]) {
            text = [text stringByReplacingOccurrencesOfString:encoded withString:@"***"];
        }
    }
    NSRegularExpression *regex = [NSRegularExpression
        regularExpressionWithPattern:@"rtsp://[^\\s@/]+@" options:0 error:nil];
    if (regex) {
        NSRange full = NSMakeRange(0, text.length);
        text = [regex stringByReplacingMatchesInString:text options:0 range:full
                                          withTemplate:@"rtsp://***@"];
    }
    return text;
}

- (RTSPPlayerFailure)failureForError:(int)ret log:(NSString *)log {
    NSString *lower = log.lowercaseString;
    if ([lower containsString:@"401"] || [lower containsString:@"unauthorized"]
        || [lower containsString:@"403"] || [lower containsString:@"forbidden"]
        || [lower containsString:@"authorization failed"]) {
        return RTSPPlayerFailureAuth;
    }
    if ([lower containsString:@"404"] || [lower containsString:@"not found"]) {
        return RTSPPlayerFailureNotFound;
    }
    if ([lower containsString:@"connection refused"] || ret == AVERROR(ECONNREFUSED)) {
        return RTSPPlayerFailurePort;
    }
    if ([lower containsString:@"timed out"] || [lower containsString:@"timeout"]
        || ret == AVERROR(ETIMEDOUT) || ret == AVERROR_EXIT) {
        return RTSPPlayerFailureTimeout;
    }
    if ([lower containsString:@"461"] || [lower containsString:@"455"]
        || [lower containsString:@"unsupported"] || [lower containsString:@"not implemented"]
        || [lower containsString:@"could not find codec"] || [lower containsString:@"decoder not found"]
        || [lower containsString:@"option not found"] || [lower containsString:@"protocol not found"]) {
        return RTSPPlayerFailureUnsupported;
    }
    if ([lower containsString:@"unreachable"] || [lower containsString:@"no route"]
        || [lower containsString:@"network is down"] || [lower containsString:@"connection reset"]
        || [lower containsString:@"broken pipe"] || [lower containsString:@"failed to connect"]
        || ret == AVERROR(EHOSTUNREACH) || ret == AVERROR(ENETUNREACH)
        || ret == AVERROR(ECONNRESET) || ret == AVERROR(EPIPE)) {
        return RTSPPlayerFailureNetwork;
    }
    return RTSPPlayerFailureUnknown;
}

static enum AVPixelFormat RTSPGetFormat(AVCodecContext *ctx,
                                        const enum AVPixelFormat *pixFmts) {
    (void)ctx;
    for (const enum AVPixelFormat *p = pixFmts; p && *p != AV_PIX_FMT_NONE; p++) {
        if (*p == AV_PIX_FMT_VIDEOTOOLBOX) {
            return *p;
        }
    }
    return pixFmts ? pixFmts[0] : AV_PIX_FMT_NONE;
}

/// 先试 VideoToolbox 硬解（native decoder + hwaccel），失败再回退 FFmpeg 软解。
- (nullable AVCodecContext *)openDecoderForStream:(AVStream *)stream hardware:(BOOL)hardware {
    AVCodecParameters *par = stream->codecpar;
    const AVCodec *codec = avcodec_find_decoder(par->codec_id);
    if (!codec) { return NULL; }
    AVCodecContext *ctx = avcodec_alloc_context3(codec);
    if (!ctx) { return NULL; }
    if (avcodec_parameters_to_context(ctx, par) < 0) {
        avcodec_free_context(&ctx);
        return NULL;
    }
    ctx->pkt_timebase = stream->time_base;
    if (hardware) {
        AVBufferRef *hwDevice = NULL;
        if (av_hwdevice_ctx_create(&hwDevice, AV_HWDEVICE_TYPE_VIDEOTOOLBOX,
                                   NULL, NULL, 0) == 0 && hwDevice) {
            ctx->hw_device_ctx = av_buffer_ref(hwDevice);
            ctx->get_format = RTSPGetFormat;
            av_buffer_unref(&hwDevice);
        }
    } else {
        ctx->thread_count = 0;
        ctx->thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE;
    }
    if (avcodec_open2(ctx, codec, NULL) < 0) {
        avcodec_free_context(&ctx);
        return NULL;
    }
    return ctx;
}

- (BOOL)enqueueFrame:(AVFrame *)frame canvas:(RTSPVideoCanvas *)canvas {
    if (!frame || frame->width <= 0 || frame->height <= 0) { return NO; }
    CVPixelBufferRef pixelBuffer = NULL;

    if (frame->format == AV_PIX_FMT_VIDEOTOOLBOX && frame->data[3] != NULL) {
        pixelBuffer = (CVPixelBufferRef)frame->data[3];
        CVPixelBufferRetain(pixelBuffer);
    } else {
        int width = frame->width;
        int height = frame->height;
        if (!_sws || _swsWidth != width || _swsHeight != height || _swsFormat != frame->format) {
            if (_sws) { sws_freeContext(_sws); _sws = NULL; }
            _sws = sws_getContext(width, height, (enum AVPixelFormat)frame->format,
                                  width, height, AV_PIX_FMT_NV12,
                                  SWS_BILINEAR, NULL, NULL, NULL);
            _swsWidth = width;
            _swsHeight = height;
            _swsFormat = (enum AVPixelFormat)frame->format;
            if (!_sws) { return NO; }
        }
        NSDictionary *attrs = @{
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        };
        CVReturn created = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                               kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                               (__bridge CFDictionaryRef)attrs, &pixelBuffer);
        if (created != kCVReturnSuccess || !pixelBuffer) { return NO; }
        CVPixelBufferLockBaseAddress(pixelBuffer, 0);
        uint8_t *dstData[4] = {
            (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
            (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1),
            NULL, NULL
        };
        int dstLines[4] = {
            (int)CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0),
            (int)CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1),
            0, 0
        };
        sws_scale(_sws, (const uint8_t *const *)frame->data, frame->linesize,
                  0, height, dstData, dstLines);
        CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
    }

    CMVideoFormatDescriptionRef formatDesc = NULL;
    OSStatus status = CMVideoFormatDescriptionCreateForImageBuffer(
        kCFAllocatorDefault, pixelBuffer, &formatDesc);
    if (status != noErr) {
        CVPixelBufferRelease(pixelBuffer);
        return NO;
    }
    CMSampleTimingInfo timing = { kCMTimeInvalid, kCMTimeInvalid, kCMTimeInvalid };
    CMSampleBufferRef sampleBuffer = NULL;
    status = CMSampleBufferCreateReadyWithImageBuffer(
        kCFAllocatorDefault, pixelBuffer, formatDesc, &timing, &sampleBuffer);
    CFRelease(formatDesc);
    CVPixelBufferRelease(pixelBuffer);
    if (status != noErr || !sampleBuffer) { return NO; }

    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, true);
    if (attachments && CFArrayGetCount(attachments) > 0) {
        CFMutableDictionaryRef dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        CFDictionarySetValue(dict, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    }

    CMSampleBufferRef retained = (CMSampleBufferRef)CFRetain(sampleBuffer);
    dispatch_async(dispatch_get_main_queue(), ^{
        AVSampleBufferDisplayLayer *layer = canvas.displayLayer;
        if (layer) {
            if (layer.status == AVQueuedSampleBufferRenderingStatusFailed) {
                [layer flush];
            }
            if (layer.readyForMoreMediaData) {
                [layer enqueueSampleBuffer:retained];
            }
        }
        CFRelease(retained);
    });
    CFRelease(sampleBuffer);
    return YES;
}

- (void)cleanupSws {
    if (_sws) {
        sws_freeContext(_sws);
        _sws = NULL;
    }
    _swsWidth = 0;
    _swsHeight = 0;
    _swsFormat = AV_PIX_FMT_NONE;
}

- (void)runSessionWithURL:(NSString *)urlString
                   canvas:(RTSPVideoCanvas *)canvas
               generation:(int)gen {
    atomic_store(&_runningGeneration, gen);

    AVFormatContext *format = NULL;
    AVCodecContext *decoder = NULL;
    AVPacket *packet = NULL;
    AVFrame *frame = NULL;
    AVDictionary *options = NULL;
    RTSPPlayerFailure failure = RTSPPlayerFailureNone;
    NSString *failureDetail = nil;
    int videoIndex = -1;
    BOOL firstFrame = NO;
    BOOL opened = NO;

    do {
        if (atomic_load(&_stopRequested) || atomic_load(&_activeGeneration) != gen) { break; }

        format = avformat_alloc_context();
        if (!format) {
            failure = RTSPPlayerFailureUnknown;
            failureDetail = @"无法分配解码上下文";
            break;
        }
        format->interrupt_callback.callback = RTSPInterruptCallback;
        format->interrupt_callback.opaque = (__bridge void *)self;

        av_dict_set(&options, "rtsp_transport", "tcp", 0);
        av_dict_set(&options, "max_delay", "500000", 0);
        av_dict_set(&options, "fflags", "nobuffer", 0);
        // FFmpeg 不同版本分别识别 timeout / stimeout（单位微秒），同时传，未识别的会被忽略。
        av_dict_set(&options, "timeout", "10000000", 0);
        av_dict_set(&options, "stimeout", "10000000", 0);
        av_dict_set(&options, "user_agent", "AdbToolkit/RTSP", 0);

        int ret = avformat_open_input(&format, urlString.UTF8String, NULL, &options);
        av_dict_free(&options);
        options = NULL;
        if (ret < 0) {
            if (atomic_load(&_stopRequested) || atomic_load(&_activeGeneration) != gen) { break; }
            NSString *log = RTSPTakeLog();
            failure = [self failureForError:ret log:log];
            failureDetail = log.length > 0 ? log : RTSPErrorString(ret);
            break;
        }
        opened = YES;
        if (atomic_load(&_stopRequested) || atomic_load(&_activeGeneration) != gen) { break; }

        ret = avformat_find_stream_info(format, NULL);
        if (ret < 0) {
            if (atomic_load(&_stopRequested) || atomic_load(&_activeGeneration) != gen) { break; }
            NSString *log = RTSPTakeLog();
            failure = [self failureForError:ret log:log];
            failureDetail = log.length > 0 ? log : RTSPErrorString(ret);
            break;
        }
        videoIndex = av_find_best_stream(format, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
        if (videoIndex < 0) {
            failure = RTSPPlayerFailureUnsupported;
            failureDetail = @"流里没有视频轨（可能只有音频，或路径不是视频流）";
            break;
        }

        // 建连成功，播放阶段只受 stop 打断，不再受连接超时限制。
        atomic_store(&_deadlineMillis, 0);
        RTSPResetLog();

        AVStream *stream = format->streams[videoIndex];
        decoder = [self openDecoderForStream:stream hardware:YES];
        if (!decoder) {
            decoder = [self openDecoderForStream:stream hardware:NO];
        }
        if (!decoder) {
            failure = RTSPPlayerFailureUnsupported;
            failureDetail = [NSString stringWithFormat:@"无法打开视频解码器（codec_id=%d）", stream->codecpar->codec_id];
            break;
        }

        packet = av_packet_alloc();
        frame = av_frame_alloc();
        if (!packet || !frame) {
            failure = RTSPPlayerFailureUnknown;
            failureDetail = @"无法分配解码帧缓冲";
            break;
        }

        while (!atomic_load(&_stopRequested) && atomic_load(&_activeGeneration) == gen) {
            ret = av_read_frame(format, packet);
            if (ret < 0) {
                if (ret == AVERROR(EAGAIN)) { continue; }
                if (atomic_load(&_stopRequested) || atomic_load(&_activeGeneration) != gen) { break; }
                if (ret == AVERROR_EOF || ret == AVERROR_EXIT) {
                    failure = RTSPPlayerFailureNetwork;
                    failureDetail = @"视频流已结束或被服务器断开";
                    break;
                }
                NSString *log = RTSPTakeLog();
                failure = [self failureForError:ret log:log];
                failureDetail = log.length > 0 ? log : RTSPErrorString(ret);
                break;
            }
            if (packet->stream_index != videoIndex) {
                av_packet_unref(packet);
                continue;
            }
            ret = avcodec_send_packet(decoder, packet);
            av_packet_unref(packet);
            if (ret < 0 && ret != AVERROR(EAGAIN)) {
                NSString *log = RTSPTakeLog();
                failure = [self failureForError:ret log:log];
                failureDetail = log.length > 0 ? log : RTSPErrorString(ret);
                break;
            }
            while (!atomic_load(&_stopRequested) && atomic_load(&_activeGeneration) == gen) {
                ret = avcodec_receive_frame(decoder, frame);
                if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF) { break; }
                if (ret < 0) {
                    failure = RTSPPlayerFailureUnsupported;
                    failureDetail = [NSString stringWithFormat:@"解码失败：%@", RTSPErrorString(ret)];
                    break;
                }
                [self enqueueFrame:frame canvas:canvas];
                av_frame_unref(frame);
                if (!firstFrame) {
                    firstFrame = YES;
                    [self reportState:RTSPPlayerStatePlaying
                              failure:RTSPPlayerFailureNone detail:nil];
                }
            }
            if (failure != RTSPPlayerFailureNone) { break; }
        }
    } while (0);

    if (frame) { av_frame_free(&frame); }
    if (packet) { av_packet_free(&packet); }
    if (decoder) { avcodec_free_context(&decoder); }
    if (format) { avformat_close_input(&format); }
    if (options) { av_dict_free(&options); }
    [self cleanupSws];

    BOOL stopped = atomic_load(&_stopRequested) || atomic_load(&_activeGeneration) != gen;
    if (opened && stopped) {
        // 正常停止。
    } else if (stopped) {
        // 在 open 阶段被停止。
    } else if (failure != RTSPPlayerFailureNone) {
        NSString *detail = [self sanitizeDetail:failureDetail password:_sanitizePassword];
        [self reportState:RTSPPlayerStateFailed failure:failure detail:detail];
    } else {
        [self reportState:RTSPPlayerStateStopped failure:RTSPPlayerFailureNone detail:nil];
    }
    @synchronized(self) {
        if (atomic_load(&_activeGeneration) == gen) {
            _canvas = nil;
        }
    }
}

@end
